package mcp

import (
	"context"
	"encoding/json"
	"errors"

	mcpprotocol "github.com/mark3labs/mcp-go/mcp"
)

type wireRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

type wireResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *wireError      `json:"error,omitempty"`
}

type wireError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type listToolsParams struct {
	Server string `json:"server"`
}

type callToolParams struct {
	Server    string         `json:"server"`
	Name      string         `json:"name"`
	Arguments map[string]any `json:"arguments"`
}

func (r *Registry) HandleJSONRPC(ctx context.Context, payload []byte) []byte {
	var request wireRequest
	if err := json.Unmarshal(payload, &request); err != nil {
		return marshalWire(wireResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &wireError{Code: -32700, Message: "Parse error"}})
	}
	if request.JSONRPC != "2.0" || !isValidID(request.ID) || request.Method == "" {
		return marshalWire(wireResponse{JSONRPC: "2.0", ID: normalizedID(request.ID), Error: &wireError{Code: -32600, Message: "Invalid Request"}})
	}

	response := wireResponse{JSONRPC: "2.0", ID: request.ID}
	switch request.Method {
	case "tools/list":
		var params listToolsParams
		if err := decodeWireParams(request.Params, &params); err != nil || params.Server == "" {
			response.Error = &wireError{Code: -32602, Message: "Invalid params"}
			break
		}
		result, err := r.ListTools(ctx, params.Server)
		response.Result, response.Error = result, wireFailure(err)
	case "tools/call":
		var params callToolParams
		if err := decodeWireParams(request.Params, &params); err != nil || params.Server == "" || params.Name == "" {
			response.Error = &wireError{Code: -32602, Message: "Invalid params"}
			break
		}
		call := mcpprotocol.CallToolRequest{}
		call.Params.Name = params.Name
		call.Params.Arguments = params.Arguments
		result, err := r.CallTool(ctx, params.Server, call)
		response.Result, response.Error = result, wireFailure(err)
	default:
		response.Error = &wireError{Code: -32601, Message: "Method not found"}
	}
	return marshalWire(response)
}

func decodeWireParams(raw json.RawMessage, target any) error {
	if len(raw) == 0 || string(raw) == "null" {
		return errors.New("params are required")
	}
	return json.Unmarshal(raw, target)
}

func wireFailure(err error) *wireError {
	if err == nil {
		return nil
	}
	return &wireError{Code: -32603, Message: "MCP operation failed"}
}

func isValidID(id json.RawMessage) bool {
	if len(id) == 0 {
		return false
	}
	var value any
	if json.Unmarshal(id, &value) != nil {
		return false
	}
	switch value.(type) {
	case nil, string, float64:
		return true
	default:
		return false
	}
}

func normalizedID(id json.RawMessage) json.RawMessage {
	if isValidID(id) {
		return id
	}
	return json.RawMessage("null")
}

func marshalWire(response wireResponse) []byte {
	data, err := json.Marshal(response)
	if err != nil {
		return []byte(`{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}`)
	}
	return data
}

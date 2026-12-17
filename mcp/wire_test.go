package mcp

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	mcpprotocol "github.com/mark3labs/mcp-go/mcp"
	"github.com/mark3labs/mcp-go/server"
)

func TestHandleJSONRPC(t *testing.T) {
	mcpServer := server.NewMCPServer("fixture", "1.0.0", server.WithToolCapabilities(true))
	mcpServer.AddTool(mcpprotocol.NewTool("echo", mcpprotocol.WithString("message", mcpprotocol.Required())), func(_ context.Context, request mcpprotocol.CallToolRequest) (*mcpprotocol.CallToolResult, error) {
		message, err := request.RequireString("message")
		if err != nil {
			return nil, err
		}
		return mcpprotocol.NewToolResultText(message), nil
	})
	httpServer := httptest.NewServer(server.NewStreamableHTTPServer(mcpServer))
	defer httpServer.Close()

	registry := NewRegistry()
	if err := registry.Register(context.Background(), Endpoint{Name: "fixture", URL: httpServer.URL}); err != nil {
		t.Fatal(err)
	}
	defer registry.Close()

	var listed struct {
		ID     int `json:"id"`
		Result struct {
			Tools []struct {
				Name string `json:"name"`
			} `json:"tools"`
		} `json:"result"`
	}
	if err := json.Unmarshal(registry.HandleJSONRPC(context.Background(), []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"server":"fixture"}}`)), &listed); err != nil {
		t.Fatal(err)
	}
	if listed.ID != 1 || len(listed.Result.Tools) != 1 || listed.Result.Tools[0].Name != "echo" {
		t.Fatalf("unexpected list response: %#v", listed)
	}

	var called struct {
		Result struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"result"`
	}
	request := []byte(`{"jsonrpc":"2.0","id":"call","method":"tools/call","params":{"server":"fixture","name":"echo","arguments":{"message":"host call"}}}`)
	if err := json.Unmarshal(registry.HandleJSONRPC(context.Background(), request), &called); err != nil {
		t.Fatal(err)
	}
	if len(called.Result.Content) != 1 || called.Result.Content[0].Text != "host call" {
		t.Fatalf("unexpected call response: %#v", called)
	}
}

func TestHTTPHandlerAcceptsSwiftJSONRPCRequest(t *testing.T) {
	mcpServer := server.NewMCPServer("fixture", "1.0.0", server.WithToolCapabilities(true))
	mcpServer.AddTool(mcpprotocol.NewTool("echo", mcpprotocol.WithString("message", mcpprotocol.Required())), func(_ context.Context, request mcpprotocol.CallToolRequest) (*mcpprotocol.CallToolResult, error) {
		message, err := request.RequireString("message")
		if err != nil {
			return nil, err
		}
		return mcpprotocol.NewToolResultText(message), nil
	})
	upstream := httptest.NewServer(server.NewStreamableHTTPServer(mcpServer))
	defer upstream.Close()
	registry := NewRegistry()
	if err := registry.Register(context.Background(), Endpoint{Name: "fixture", URL: upstream.URL}); err != nil {
		t.Fatal(err)
	}
	defer registry.Close()

	bridge := httptest.NewServer(registry.HTTPHandler("bridge-secret"))
	defer bridge.Close()
	request := `{"jsonrpc":"2.0","id":"swift-1","method":"tools/call","params":{"server":"fixture","name":"echo","arguments":{"message":"from Swift URLSession"}}}`
	req, err := http.NewRequest(http.MethodPost, bridge.URL, strings.NewReader(request))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer bridge-secret")
	response, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	var result struct {
		ID     string `json:"id"`
		Result struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"result"`
	}
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusOK || result.ID != "swift-1" || len(result.Result.Content) != 1 || result.Result.Content[0].Text != "from Swift URLSession" {
		t.Fatalf("unexpected bridge response: status=%d result=%#v", response.StatusCode, result)
	}
}

func TestHTTPHandlerRequiresBearerToken(t *testing.T) {
	registry := NewRegistry()
	handler := registry.HTTPHandler("bridge-secret")
	request := httptest.NewRequest(http.MethodPost, "/", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"server":"x"}}`))
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated request status = %d, want %d", response.Code, http.StatusUnauthorized)
	}
}

func TestHandleJSONRPCErrors(t *testing.T) {
	registry := NewRegistry()
	tests := []struct {
		request string
		code    int
	}{
		{`{`, -32700},
		{`{"jsonrpc":"1.0","id":1,"method":"tools/list"}`, -32600},
		{`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, -32602},
		{`{"jsonrpc":"2.0","id":1,"method":"unknown"}`, -32601},
		{`{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"server":"missing"}}`, -32603},
	}
	for _, test := range tests {
		var response struct {
			Error struct {
				Code int `json:"code"`
			} `json:"error"`
		}
		if err := json.Unmarshal(registry.HandleJSONRPC(context.Background(), []byte(test.request)), &response); err != nil {
			t.Fatal(err)
		}
		if response.Error.Code != test.code {
			t.Errorf("request %s: got code %d, want %d", test.request, response.Error.Code, test.code)
		}
	}
}

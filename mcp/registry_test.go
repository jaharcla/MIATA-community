package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/mark3labs/mcp-go/mcp"
	"github.com/mark3labs/mcp-go/server"
)

func TestRegistryUsesStreamableHTTPMCPProtocol(t *testing.T) {
	mcpServer := server.NewMCPServer("fixture", "1.0.0", server.WithToolCapabilities(true))
	mcpServer.AddTool(mcp.NewTool("echo", mcp.WithString("message", mcp.Required())), func(_ context.Context, request mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		message, err := request.RequireString("message")
		if err != nil {
			return nil, err
		}
		return mcp.NewToolResultText(message), nil
	})
	httpServer := httptest.NewServer(server.NewStreamableHTTPServer(mcpServer))
	defer httpServer.Close()

	registry := NewRegistry()
	ctx := context.Background()
	if err := registry.Register(ctx, Endpoint{Name: "fixture", URL: httpServer.URL}); err != nil {
		t.Fatal(err)
	}
	defer registry.Close()

	tools, err := registry.ListTools(ctx, "fixture")
	if err != nil {
		t.Fatal(err)
	}
	if len(tools.Tools) != 1 || tools.Tools[0].Name != "echo" {
		t.Fatalf("unexpected tools: %#v", tools.Tools)
	}

	request := mcp.CallToolRequest{}
	request.Params.Name = "echo"
	request.Params.Arguments = map[string]any{"message": "real MCP call"}
	result, err := registry.CallTool(ctx, "fixture", request)
	if err != nil {
		t.Fatal(err)
	}
	if len(result.Content) != 1 || result.Content[0].(mcp.TextContent).Text != "real MCP call" {
		t.Fatalf("unexpected result: %#v", result.Content)
	}
}

func TestImportConfigRegistersEnabledHTTPServerWithoutExposingHeaders(t *testing.T) {
	const secret = "test-secret-placeholder"
	var authenticated bool
	mcpServer := server.NewMCPServer("fixture", "1.0.0", server.WithToolCapabilities(true))
	httpServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer "+secret {
			authenticated = true
		}
		server.NewStreamableHTTPServer(mcpServer).ServeHTTP(w, r)
	}))
	defer httpServer.Close()

	config := map[string]any{"mcpServers": []any{
		map[string]any{"name": "fixture", "url": httpServer.URL, "enabled": true, "headers": map[string]string{"Authorization": "Bearer " + secret}},
		map[string]any{"name": "disabled", "url": "http://127.0.0.1:1", "enabled": false},
		map[string]any{"name": "stdio", "command": "not-imported", "enabled": true},
	}}
	data, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "mcp_config.json")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}

	registry := NewRegistry()
	defer registry.Close()
	if err := registry.ImportConfig(context.Background(), path); err != nil {
		t.Fatal(err)
	}
	if names := registry.Names(); len(names) != 1 || names[0] != "fixture" {
		t.Fatalf("unexpected imported servers: %v", names)
	}
	if !authenticated {
		t.Fatal("imported authorization header was not sent during initialization")
	}
	if strings.Contains(strings.Join(registry.Names(), ","), secret) {
		t.Fatal("registry names exposed a config secret")
	}
}

func TestRegistryRejectsInvalidEndpointAndDuplicate(t *testing.T) {
	registry := NewRegistry()
	if err := registry.Register(context.Background(), Endpoint{Name: "bad", URL: "file:///tmp/server"}); err == nil {
		t.Fatal("accepted a non-HTTP URL")
	}
	server := httptest.NewServer(server.NewStreamableHTTPServer(server.NewMCPServer("fixture", "1.0.0")))
	defer server.Close()
	endpoint := Endpoint{Name: "fixture", URL: server.URL}
	if err := registry.Register(context.Background(), endpoint); err != nil {
		t.Fatal(err)
	}
	if err := registry.Register(context.Background(), endpoint); !errors.Is(err, ErrDuplicate) {
		t.Fatalf("expected duplicate error, got %v", err)
	}
	if err := registry.Close(); err != nil {
		t.Fatal(err)
	}
}

package mcp

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"sort"
	"sync"

	mcpclient "github.com/mark3labs/mcp-go/client"
	mcptransport "github.com/mark3labs/mcp-go/client/transport"
	mcpprotocol "github.com/mark3labs/mcp-go/mcp"
)

var ErrDuplicate = errors.New("MCP server already registered")

type Endpoint struct {
	Name    string
	URL     string
	Headers map[string]string
}

type Registry struct {
	mu      sync.RWMutex
	clients map[string]*mcpclient.Client
}

func NewRegistry() *Registry {
	return &Registry{clients: make(map[string]*mcpclient.Client)}
}

func (r *Registry) Register(ctx context.Context, endpoint Endpoint) error {
	if endpoint.Name == "" {
		return errors.New("MCP server name is required")
	}
	u, err := url.ParseRequestURI(endpoint.URL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return errors.New("invalid MCP server URL")
	}

	r.mu.RLock()
	_, exists := r.clients[endpoint.Name]
	r.mu.RUnlock()
	if exists {
		return fmt.Errorf("%w: %s", ErrDuplicate, endpoint.Name)
	}

	client, err := mcpclient.NewStreamableHttpClient(endpoint.URL, mcptransport.WithHTTPHeaders(endpoint.Headers))
	if err != nil {
		return errors.New("create MCP HTTP client")
	}
	if err = client.Start(ctx); err == nil {
		_, err = client.Initialize(ctx, mcpprotocol.InitializeRequest{})
	}
	if err != nil {
		_ = client.Close()
		return fmt.Errorf("initialize MCP server %q", endpoint.Name)
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	if _, exists = r.clients[endpoint.Name]; exists {
		_ = client.Close()
		return fmt.Errorf("%w: %s", ErrDuplicate, endpoint.Name)
	}
	r.clients[endpoint.Name] = client
	return nil
}

func (r *Registry) ListTools(ctx context.Context, name string) (*mcpprotocol.ListToolsResult, error) {
	client, err := r.client(name)
	if err != nil {
		return nil, err
	}
	return client.ListTools(ctx, mcpprotocol.ListToolsRequest{})
}

func (r *Registry) CallTool(ctx context.Context, name string, request mcpprotocol.CallToolRequest) (*mcpprotocol.CallToolResult, error) {
	client, err := r.client(name)
	if err != nil {
		return nil, err
	}
	return client.CallTool(ctx, request)
}

func (r *Registry) Names() []string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	names := make([]string, 0, len(r.clients))
	for name := range r.clients {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

func (r *Registry) Close() error {
	r.mu.Lock()
	clients := r.clients
	r.clients = make(map[string]*mcpclient.Client)
	r.mu.Unlock()
	var errs []error
	for _, client := range clients {
		if err := client.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func (r *Registry) client(name string) (*mcpclient.Client, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	client, ok := r.clients[name]
	if !ok {
		return nil, fmt.Errorf("MCP server %q is not registered", name)
	}
	return client, nil
}

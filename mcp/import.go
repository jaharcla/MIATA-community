package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
)

type proxyConfig struct {
	Servers []proxyServer `json:"mcpServers"`
}

type proxyServer struct {
	Name    string            `json:"name"`
	URL     string            `json:"url"`
	Headers map[string]string `json:"headers"`
	Enabled *bool             `json:"enabled"`
}

func ImportConfig(path string) ([]Endpoint, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read MCP config: %w", err)
	}
	var config proxyConfig
	if err := json.Unmarshal(data, &config); err != nil {
		return nil, fmt.Errorf("parse MCP config: %w", err)
	}
	if config.Servers == nil {
		return nil, errors.New("MCP config has no mcpServers array")
	}
	var endpoints []Endpoint
	for _, server := range config.Servers {
		if server.Enabled != nil && !*server.Enabled {
			continue
		}
		if server.URL == "" {
			continue
		}
		endpoints = append(endpoints, Endpoint{Name: server.Name, URL: server.URL, Headers: server.Headers})
	}
	return endpoints, nil
}

func (r *Registry) ImportConfig(ctx context.Context, path string) error {
	endpoints, err := ImportConfig(path)
	if err != nil {
		return err
	}
	for _, endpoint := range endpoints {
		if err := r.Register(ctx, endpoint); err != nil {
			return fmt.Errorf("register imported MCP server %q: %w", endpoint.Name, err)
		}
	}
	return nil
}

package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"os/signal"
	"time"
	"syscall"

	"miata/mcp"
)

func main() {
	token := os.Getenv("MIATA_MCP_TOKEN")
	if token == "" {
		log.Fatal("MIATA_MCP_TOKEN is required")
	}
	config := os.Getenv("MIATA_MCP_CONFIG")
	if config == "" {
		log.Fatal("MIATA_MCP_CONFIG is required")
	}
	listen := os.Getenv("MIATA_MCP_LISTEN")
	if listen == "" {
		listen = "127.0.0.1:20129"
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	registry := mcp.NewRegistry()
	if err := registry.ImportConfig(ctx, config); err != nil {
		log.Fatalf("load MCP registry: %v", err)
	}
	defer registry.Close()

	server := &http.Server{Addr: listen, Handler: registry.HTTPHandler(token), ReadHeaderTimeout: 5 * time.Second}
	go func() {
		<-ctx.Done()
		_ = server.Shutdown(context.Background())
	}()
	log.Printf("MCP bridge listening on %s (%d upstream servers)", listen, len(registry.Names()))
	if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("MCP bridge: %v", err)
	}
}

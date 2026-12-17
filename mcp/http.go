package mcp

import (
	"crypto/subtle"
	"io"
	"net/http"
	"strings"
)

func (r *Registry) HTTPHandler(token string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		authorization := request.Header.Get("Authorization")
		const prefix = "Bearer "
		if token == "" || len(authorization) < len(prefix) || !strings.EqualFold(authorization[:len(prefix)], prefix) ||
			subtle.ConstantTimeCompare([]byte(authorization[len(prefix):]), []byte(token)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if request.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		payload, err := io.ReadAll(http.MaxBytesReader(w, request.Body, 1<<20))
		if err != nil {
			http.Error(w, "request body too large or unreadable", http.StatusRequestEntityTooLarge)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(r.HandleJSONRPC(request.Context(), payload))
	})
}

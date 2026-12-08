package server

import (
	"context"
	"database/sql"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/amalgamated-tools/fuente/internal/db"
)

func newTestServer(t *testing.T, token string) *Server {
	t.Helper()
	sqlDB, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatalf("open in-memory db: %v", err)
	}
	t.Cleanup(func() { sqlDB.Close() })
	sqlDB.SetMaxOpenConns(1)
	if err := db.RunMigrations(context.Background(), sqlDB, db.DialectSQLite); err != nil {
		t.Fatalf("run migrations: %v", err)
	}
	database := &db.DB{DB: sqlDB, Bun: db.NewBunDB(sqlDB, db.DialectSQLite), Dialect: db.DialectSQLite}

	s, err := NewServer(context.Background(), WithDB(database), WithAPIToken(token))
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	return s
}

func TestRoutes_RequireToken(t *testing.T) {
	const token = "0123456789abcdef-secret"
	s := newTestServer(t, token)

	tests := []struct {
		name, method, path, auth string
		want                     int
	}{
		{"health check is public", http.MethodGet, "/api/health", "", http.StatusOK},
		{"stream without token", http.MethodPost, "/api/v1/tracks/stream", "", http.StatusUnauthorized},
		{"stream with wrong token", http.MethodPost, "/api/v1/tracks/stream", "Bearer wrong", http.StatusUnauthorized},
		{"ingest without token", http.MethodPost, "/api/v1/tracks/ingest", "", http.StatusUnauthorized},
		// With the right token the request reaches the handler: an empty
		// protobuf is a valid empty payload, and an empty upload has no ZIP.
		{"stream with token", http.MethodPost, "/api/v1/tracks/stream", "Bearer " + token, http.StatusOK},
		{"ingest with token", http.MethodPost, "/api/v1/tracks/ingest", "Bearer " + token, http.StatusBadRequest},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			req := httptest.NewRequest(tt.method, tt.path, nil)
			if tt.auth != "" {
				req.Header.Set("Authorization", tt.auth)
			}
			rr := httptest.NewRecorder()
			s.mux.ServeHTTP(rr, req)
			if rr.Code != tt.want {
				t.Fatalf("status = %d, want %d (body %q)", rr.Code, tt.want, rr.Body.String())
			}
		})
	}
}

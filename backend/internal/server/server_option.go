package server

import (
	"github.com/amalgamated-tools/fuente/internal/db"
)

type ServerOption func(*Server)

func WithAddr(addr string) ServerOption {
	return func(s *Server) {
		s.addr = addr
	}
}

func WithPort(port int) ServerOption {
	return func(s *Server) {
		s.port = port
	}
}

// WithAPIToken sets the bearer token required on data routes. Empty
// disables authentication.
func WithAPIToken(token string) ServerOption {
	return func(s *Server) {
		s.apiToken = token
	}
}

func WithDB(db *db.DB) ServerOption {
	return func(s *Server) {
		s.DB = db
	}
}

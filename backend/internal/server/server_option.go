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

func WithDB(db *db.DB) ServerOption {
	return func(s *Server) {
		s.DB = db
	}
}

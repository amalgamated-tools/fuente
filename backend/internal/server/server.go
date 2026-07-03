package server

import (
	"context"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"time"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/otel"
	"github.com/amalgamated-tools/fuente/internal/server/middleware"
	"github.com/justinas/alice"
)

const (
	// UserAgentHeader is the header name for the user agent.
	UserAgentHeader = "User-Agent"
	// HTTPWriteTimeout is the maximum duration before timing out writes of the response.
	HTTPWriteTimeout = 10 * time.Second
	// HTTPReadTimeout is the maximum duration for reading the entire request, including the body.
	HTTPReadTimeout = 10 * time.Second
	// HTTPIdleTimeout is the maximum amount of time to wait for the next request when keep-alives are enabled.
	HTTPIdleTimeout = 30 * time.Second
	// HTTPRequestTimeout is the maximum duration for handling a single HTTP request.
	HTTPRequestTimeout = 10 * time.Second
	// ShutdownGracePeriod is the time we allow for graceful shutdown of the http server
	// Should be longer than HTTPWriteTimeout, but shorter than the k8s terminationGracePeriodSeconds (30 seconds)
	ShutdownGracePeriod = 15 * time.Second
)

// ShutdownFunc is a function that takes a context and returns an error
type ShutdownFunc func(context.Context) error

// Server represents the HTTP server with embedded frontend
type Server struct {
	addr string

	Address string
	port    int

	DB *db.DB

	healthHandler *HealthHandler
	mux           *http.ServeMux
	httpServer    *http.Server
	shutdownFuncs []ShutdownFunc
}

// NewServer creates a new server instance
func NewServer(ctx context.Context, opts ...ServerOption) (*Server, error) {
	s := &Server{
		mux: http.NewServeMux(),
	}
	for _, opt := range opts {
		opt(s)
	}
	if s.port == 0 {
		s.port = 8080
	}
	if s.addr == "" {
		s.addr = "0.0.0.0"
	}
	s.Address = net.JoinHostPort(s.addr, strconv.Itoa(s.port))
	if s.DB == nil {
		database, err := db.SetupDatabase()
		if err != nil {
			return nil, fmt.Errorf("failed to open database: %w", err)
		}
		s.DB = database
		s.shutdownFuncs = append(s.shutdownFuncs, func(ctx context.Context) error {
			return s.DB.Close()
		})
	}

	s.healthHandler = NewHealthHandler()

	s.setupRoutes()
	return s, nil
}

func (s *Server) Run(ctx context.Context) error {
	newctx, span := otel.StartTracer(ctx, "server.Run")
	defer span.End()
	slog.DebugContext(newctx, "Running server", slog.String("address", s.Address))
	ctx, cancel := context.WithCancel(newctx)

	chain := alice.New(
		middleware.RequestIDHandler,
		otel.TraceMiddleware,
		middleware.LoggingMiddleware,
	).Then(s.mux)

	s.httpServer = &http.Server{
		Addr:         s.Address,
		Handler:      chain,
		WriteTimeout: HTTPWriteTimeout,
		ReadTimeout:  HTTPReadTimeout,
		IdleTimeout:  HTTPIdleTimeout,
	}

	// Register HTTP server shutdown before starting the goroutine to avoid a race.
	// Prepend so that the HTTP server drains before DB/other resources are closed.
	s.shutdownFuncs = append([]ShutdownFunc{s.httpServer.Shutdown}, s.shutdownFuncs...)

	errCh := make(chan error, 1)
	go func() {
		defer close(errCh)

		if err := s.httpServer.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			slog.ErrorContext(ctx, "HTTP server error", slog.Any("error", err))
			errCh <- err
			cancel()
		}
	}()

	<-ctx.Done()

	shutdownErr := s.shutdown(ctx)
	listenErr := <-errCh
	if shutdownErr != nil {
		return shutdownErr
	}
	return listenErr
}

func (s *Server) shutdown(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(context.Background(), ShutdownGracePeriod)
	defer cancel()

	for _, fn := range s.shutdownFuncs {
		if err := fn(ctx); err != nil {
			return err
		}
	}

	return nil
}

func (s *Server) setupRoutes() {
	// Public auth routes (rate-limited)
	// Health check
	s.mux.HandleFunc("/api/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprint(w, `{"status":"ok"}`)
	})
	s.mux.HandleFunc("/api/v1/tracks/stream", s.healthHandler.StreamHealthData)
	s.mux.HandleFunc("/api/v1/tracks/ingest", s.healthHandler.HandleZipImport)
}

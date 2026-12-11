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
	"github.com/amalgamated-tools/fuente/internal/store"
	"github.com/justinas/alice"
)

const (
	// HTTPWriteTimeout is the maximum duration before timing out writes of the response.
	HTTPWriteTimeout = 10 * time.Second
	// HTTPReadTimeout is the maximum duration for reading the entire request, including the body.
	HTTPReadTimeout = 10 * time.Second
	// HTTPIdleTimeout is the maximum amount of time to wait for the next request when keep-alives are enabled.
	HTTPIdleTimeout = 30 * time.Second
	// ShutdownGracePeriod is the time we allow for graceful shutdown of the http server
	// Should be longer than HTTPWriteTimeout, but shorter than the k8s terminationGracePeriodSeconds (30 seconds)
	ShutdownGracePeriod = 15 * time.Second
)

// ShutdownFunc is a function that takes a context and returns an error
type ShutdownFunc func(context.Context) error

// Server represents the Fuente HTTP server.
type Server struct {
	addr string

	Address string
	port    int

	DB *db.DB

	apiToken string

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
		database, err := db.SetupDatabase(ctx)
		if err != nil {
			return nil, fmt.Errorf("failed to open database: %w", err)
		}
		s.DB = database
		s.shutdownFuncs = append(s.shutdownFuncs, func(ctx context.Context) error {
			return s.DB.Close()
		})
	}

	healthStore := store.NewHealthStore(s.DB)
	s.healthHandler = NewHealthHandler(healthStore)

	s.setupRoutes()
	return s, nil
}

func (s *Server) Run(ctx context.Context) error {
	newctx, span := otel.StartTracer(ctx, "server.Run")
	defer span.End()
	slog.DebugContext(newctx, "Running server", slog.String("address", s.Address))
	ctx, cancel := context.WithCancel(newctx)
	defer cancel()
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
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), ShutdownGracePeriod)
	defer cancel()

	for _, fn := range s.shutdownFuncs {
		if err := fn(ctx); err != nil {
			return err
		}
	}

	return nil
}

func (s *Server) setupRoutes() {
	// Health check, public so load balancers and the app can probe it.
	s.mux.HandleFunc("/api/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprint(w, `{"status":"ok"}`)
	})

	// Data routes write and delete health records, so they need the token.
	auth := middleware.BearerAuth(s.apiToken)
	s.mux.Handle("/api/v1/tracks/stream", auth(http.HandlerFunc(s.healthHandler.StreamHealthData)))
	s.mux.Handle("/api/v1/tracks/ingest", auth(http.HandlerFunc(s.healthHandler.HandleZipImport)))

	// Lets the app check the address and token when the user connects,
	// before the first sync. Also checks the database, so a server that's
	// up with its database down doesn't look ready.
	s.mux.Handle("/api/v1/ping", auth(http.HandlerFunc(s.ping)))
}

func (s *Server) ping(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	if err := s.DB.DB.PingContext(ctx); err != nil {
		slog.ErrorContext(ctx, "❌ Ping: database unavailable", slog.Any("error", err))
		w.Header().Set("Retry-After", "5")
		http.Error(w, "Database unavailable, try again", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = fmt.Fprint(w, `{"status":"ok"}`)
}

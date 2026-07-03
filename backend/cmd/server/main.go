package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/otel"
	"github.com/amalgamated-tools/fuente/internal/server"
)

var version = "dev"

func main() {
	otel.SetupLogger()
	slog.Info("fuente", slog.String("version", version))
	cancelCtx, cancelAll := context.WithCancel(context.Background())

	if err := realMain(cancelCtx); err != nil {
		slog.ErrorContext(cancelCtx, "error occurred", slog.Any("error", err))
		cancelAll()
		os.Exit(1)
	}
}

// This is the real main function. That's why it's called realMain.
func realMain(cancelCtx context.Context) error { //nolint:contextcheck // The newctx context comes from the StartTracer function, so it's already wrapped.
	port := flag.Int("port", 8080, "port to listen on")
	flag.Parse()

	// Allow PORT env var to override the flag default
	if p := os.Getenv("PORT"); p != "" {
		_, err := fmt.Sscanf(p, "%d", port)
		if err != nil {
			slog.ErrorContext(cancelCtx, "invalid PORT value", slog.Any("error", err))
			return fmt.Errorf("invalid PORT value: %w", err)
		}
	}

	database, err := db.SetupDatabase()
	if err != nil {
		slog.ErrorContext(cancelCtx, "failed to setup database", slog.Any("error", err))
		return fmt.Errorf("failed to setup database: %w", err)
	}
	defer func() {
		if err := database.Close(); err != nil {
			slog.Error("failed to close database", slog.Any("error", err))
		}
	}()

	http, err := server.NewServer(
		cancelCtx,
		server.WithPort(*port),
		server.WithDB(database),
	)
	if err != nil {
		slog.ErrorContext(cancelCtx, "failed to create server", slog.Any("error", err))
		return fmt.Errorf("failed to create server: %w", err)
	}
	slog.InfoContext(cancelCtx, "Starting HTTP server", slog.Int("port", *port))

	return http.Run(cancelCtx)
}

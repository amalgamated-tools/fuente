package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/otel"
	"github.com/amalgamated-tools/fuente/internal/server"
	"github.com/amalgamated-tools/fuente/internal/server/middleware"
)

var version = "dev"

func main() {
	if len(os.Args) > 1 && os.Args[1] == "setup-qr" {
		if err := runSetupQR(os.Args[2:], os.Stdout, os.Getenv); err != nil {
			fmt.Fprintln(os.Stderr, "error:", err)
			os.Exit(1)
		}
		return
	}

	otel.Version = version
	otel.SetupLogger()
	slog.Info("fuente starting")
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	if err := realMain(ctx); err != nil {
		slog.ErrorContext(ctx, "error occurred", slog.Any("error", err))
		os.Exit(1)
	}
}

// This is the real main function. That's why it's called realMain.
func realMain(ctx context.Context) error {
	port := flag.Int("port", 8080, "port to listen on")
	flag.Parse()

	// Allow PORT env var to override the flag default
	if p := os.Getenv("PORT"); p != "" {
		var parsed int
		var n int
		if _, err := fmt.Sscanf(p, "%d%n", &parsed, &n); err != nil || n != len(p) {
			slog.ErrorContext(ctx, "invalid PORT value", slog.String("port", p), slog.Any("error", err))
			return fmt.Errorf("invalid PORT value: %q", p)
		}
		if parsed < 1 || parsed > 65535 {
			return fmt.Errorf("invalid PORT value: %q (must be 1-65535)", p)
		}
		*port = parsed
	}

	apiToken, err := apiTokenFromEnv(ctx)
	if err != nil {
		return err
	}

	database, err := db.SetupDatabase(ctx)
	if err != nil {
		slog.ErrorContext(ctx, "failed to setup database", slog.Any("error", err))
		return fmt.Errorf("failed to setup database: %w", err)
	}
	defer func() {
		if err := database.Close(); err != nil {
			slog.Error("failed to close database", slog.Any("error", err))
		}
	}()

	srv, err := server.NewServer(
		ctx,
		server.WithPort(*port),
		server.WithDB(database),
		server.WithAPIToken(apiToken),
	)
	if err != nil {
		slog.ErrorContext(ctx, "failed to create server", slog.Any("error", err))
		return fmt.Errorf("failed to create server: %w", err)
	}
	slog.InfoContext(ctx, "Starting HTTP server", slog.Int("port", *port))

	return srv.Run(ctx)
}

// apiTokenFromEnv reads FUENTE_API_TOKEN. Without one the server refuses to
// start, because the data routes can delete records; FUENTE_AUTH_DISABLED=true
// opts out for local development.
func apiTokenFromEnv(ctx context.Context) (string, error) {
	token := strings.TrimSpace(os.Getenv("FUENTE_API_TOKEN"))
	if token != "" {
		if len(token) < middleware.MinTokenLength {
			return "", fmt.Errorf("FUENTE_API_TOKEN must be at least %d characters", middleware.MinTokenLength)
		}
		return token, nil
	}
	if strings.EqualFold(os.Getenv("FUENTE_AUTH_DISABLED"), "true") {
		slog.WarnContext(ctx, "⚠️ Authentication is disabled: anyone who can reach this server can write and delete health data")
		return "", nil
	}
	return "", fmt.Errorf("FUENTE_API_TOKEN is not set; generate one with `openssl rand -hex 32`, or set FUENTE_AUTH_DISABLED=true for local development")
}

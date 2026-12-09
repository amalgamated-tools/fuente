package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/otel"
	"github.com/amalgamated-tools/fuente/internal/server"
)

var version = "dev"

func main() {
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

	listen, err := listenPort(flag.CommandLine, *port, os.Getenv("PORT"))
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
		server.WithPort(listen),
		server.WithDB(database),
	)
	if err != nil {
		slog.ErrorContext(ctx, "failed to create server", slog.Any("error", err))
		return fmt.Errorf("failed to create server: %w", err)
	}
	slog.InfoContext(ctx, "Starting HTTP server", slog.Int("port", listen))

	return srv.Run(ctx)
}

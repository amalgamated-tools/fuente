package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/otel"
	"github.com/amalgamated-tools/fuente/internal/server"
)

var version = "dev"

// bufferedLogFile wraps a log file in a buffered writer so that the many
// per-record log lines emitted during ingest don't each trigger a
// synchronous write syscall. Flush on Close so buffered output isn't lost.
type bufferedLogFile struct {
	*bufio.Writer
	file *os.File
}

func (b *bufferedLogFile) Close() error {
	flushErr := b.Flush()
	closeErr := b.file.Close()
	if flushErr != nil {
		return flushErr
	}
	return closeErr
}

// setupLogging configures slog to tee output to both stdout and a log file.
// The file path can be overridden with FUENTE_LOG_FILE; it defaults to
// "fuente.log" in the working directory. Returns the file so the caller can
// close it on shutdown.
func setupLogging() (io.Closer, error) {
	path := os.Getenv("FUENTE_LOG_FILE")
	if path == "" {
		path = "fuente.log"
	}

	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return nil, err
	}

	buffered := &bufferedLogFile{Writer: bufio.NewWriter(file), file: file}
	w := io.MultiWriter(os.Stdout, buffered)
	slog.SetDefault(slog.New(slog.NewTextHandler(w, nil)))
	slog.Info("logging to stdout and file", slog.String("path", path))
	return buffered, nil
}

func main() {
	otel.SetupLogger()
	slog.Info("fuente", slog.String("version", version))
	cancelCtx, cancelAll := context.WithCancel(context.Background())

	if err := realMain(cancelCtx); err != nil {
		slog.ErrorContext(cancelCtx, "error occurred", slog.Any("error", err))
		cancelAll()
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

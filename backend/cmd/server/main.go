package main

import (
	"bufio"
	"io"
	"log/slog"
	"net/http"
	"os"

	"github.com/amalgamated-tools/fuente/internal/api"
	"github.com/amalgamated-tools/fuente/internal/db"
)

var version string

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
	logFile, err := setupLogging()
	if err != nil {
		slog.SetDefault(slog.New(slog.NewTextHandler(os.Stdout, nil)))
		slog.Warn("failed to open log file; continuing with stdout only", slog.Any("error", err))
	} else {
		defer func() {
			if err := logFile.Close(); err != nil {
				slog.Error("failed to close log file", slog.Any("error", err))
			}
		}()
	}

	database, err := db.SetupDatabase()
	if err != nil {
		slog.Error("failed to set up database", slog.Any("error", err))
		os.Exit(1)
	}
	defer func() {
		if err := database.Close(); err != nil {
			slog.Error("failed to close database", slog.Any("error", err))
		}
	}()

	healthHandler := api.NewHealthHandler()

	http.HandleFunc("/api/v1/tracks/stream", healthHandler.StreamHealthData)
	http.HandleFunc("/api/v1/tracks/ingest", healthHandler.HandleZipImport)

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	port = ":" + port
	slog.Info("server starting", slog.String("port", port))

	if err := http.ListenAndServe(port, nil); err != nil {
		slog.Error("server failed to start", slog.Any("error", err))
		os.Exit(1)
	}
}

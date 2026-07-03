package main

import (
	"bufio"
	"io"
	"log"
	"log/slog"
	"net/http"
	"os"

	"github.com/amalgamated-tools/fuente/internal/api"
	"github.com/amalgamated-tools/fuente/internal/db"
)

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

// setupLogging tees log output to both stdout and a log file. The file path can
// be overridden with FUENTE_LOG_FILE; it defaults to "fuente.log" in the
// working directory. Returns the file so the caller can close it on shutdown.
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
	log.SetOutput(io.MultiWriter(os.Stdout, buffered))
	log.Printf("📝 Logging to stdout and %s\n", path)
	return buffered, nil
}

func main() {
	logFile, err := setupLogging()
	if err != nil {
		// Keep the server running even if file logging can't be enabled (e.g. read-only FS).
		log.SetOutput(os.Stdout)
		log.Printf("⚠️ Failed to open log file; continuing with stdout only: %v\n", err)
	} else {
		defer func() {
			if err := logFile.Close(); err != nil {
				log.Printf("❌ Failed to close log file: %v\n", err)
			}
		}()
	}
	slog.SetDefault(slog.New(slog.NewTextHandler(log.Writer(), nil)))

	database, err := db.SetupDatabase()
	if err != nil {
		log.Fatalf("❌ Failed to set up database: %v", err)
	}
	defer func() {
		if err := database.Close(); err != nil {
			log.Printf("❌ Failed to close database: %v\n", err)
		}
	}()

	healthHandler := api.NewHealthHandler()

	// Bind the endpoint route
	http.HandleFunc("/api/v1/tracks/stream", healthHandler.StreamHealthData)

	http.HandleFunc("/api/v1/tracks/ingest", healthHandler.HandleZipImport)

	port := ":8080"
	log.Printf("🚀 Fuente server starting on port %s...\n", port)

	if err := http.ListenAndServe(port, nil); err != nil {
		log.Fatalf("❌ Server failed to start: %v\n", err)
	}
}

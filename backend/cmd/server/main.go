package main

import (
	"io"
	"log"
	"net/http"
	"os"

	"github.com/amalgamated-tools/fuente/internal/api"
)

// setupLogging tees log output to both stdout and a log file. The file path can
// be overridden with FUENTE_LOG_FILE; it defaults to "fuente.log" in the
// working directory. Returns the file so the caller can close it on shutdown.
func setupLogging() (*os.File, error) {
	path := os.Getenv("FUENTE_LOG_FILE")
	if path == "" {
		path = "fuente.log"
	}

	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return nil, err
	}

	log.SetOutput(io.MultiWriter(os.Stdout, file))
	log.Printf("📝 Logging to stdout and %s\n", path)
	return file, nil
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

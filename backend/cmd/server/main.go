package main

import (
	"log"
	"net/http"

	"github.com/amalgamated-tools/fuente/internal/api"
)

func main() {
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

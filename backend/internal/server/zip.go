package server

import (
	"log/slog"
	"net/http"

	"github.com/amalgamated-tools/fuente/internal/ingest"
)

// MaxMemory specifies the maximum amount of memory (32MB)
// to use when parsing the multi-part form. Any data beyond
// this is streamed to temporary files on disk.
const MaxMemory = 32 << 20

func (h *HealthHandler) HandleZipImport(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()

	// 1. Enforce POST method
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	slog.InfoContext(ctx, "📥 Received zip file import request", slog.String("remote_addr", r.RemoteAddr))

	// 2. Parse the multi-part form data with a strict memory limit
	err := r.ParseMultipartForm(MaxMemory)
	if err != nil {
		http.Error(w, "Failed to parse form: "+err.Error(), http.StatusBadRequest)
		return
	}

	// 3. Retrieve the file from the form data using the expected key name
	// This matches the key used by curl (-F "file=@export.zip") or an iOS upload
	file, header, err := r.FormFile("file")
	if err != nil {
		http.Error(w, "Missing file parameter in form-data", http.StatusBadRequest)
		return
	}
	defer func() {
		if err := file.Close(); err != nil {
			slog.ErrorContext(ctx, "❌ Failed to close uploaded file", slog.Any("error", err))
		}
	}()
	contentType := header.Header.Get("Content-Type")
	if contentType != "application/zip" &&
		contentType != "application/x-zip-compressed" &&
		contentType != "application/octet-stream" { // <-- Add this to allow iOS Shortcuts to pass
		http.Error(w, "Invalid file format. Must be a .zip archive", http.StatusBadRequest)
		return
	}
	slog.InfoContext(ctx, "✅ File format is valid", slog.String("content_type", contentType))

	// 5. Hand off the file header to your stream-processing engine
	slog.InfoContext(ctx, "📦 Processing zip file", slog.String("filename", header.Filename), slog.Int64("size_bytes", header.Size))
	err = ingest.ProcessHealthZip(ctx, header)
	if err != nil {
		http.Error(w, "Failed to process health data: "+err.Error(), http.StatusInternalServerError)
		return
	}

	// 6. Return a successful chunked/accepted status
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	if _, err := w.Write([]byte(`{"status":"success","message":"Historical health data imported successfully"}`)); err != nil {
		slog.ErrorContext(ctx, "❌ Failed to write response", slog.Any("error", err))
	}
}

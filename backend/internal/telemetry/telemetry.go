package telemetry

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/google/uuid"
)

type Payload struct {
	Application string `json:"application"`
	InstallID   string `json:"install_id"`
	Version     string `json:"version"`
	OS          string `json:"os"`
	Arch        string `json:"arch"`
	Timestamp   string `json:"timestamp"`
}

func Send(version string) {
	// Telemetry is opt-in meaning it is disabled by default unless explicitly enabled
	envTelemetryEnabled, ok := os.LookupEnv("TELEMETRY_ENABLED")
	if ok {
		slog.Debug("Telemetry environment variable found", slog.String("TELEMETRY_ENABLED", envTelemetryEnabled))

		if !strings.EqualFold(envTelemetryEnabled, "true") {
			slog.Info("Telemetry is disabled via TELEMETRY_ENABLED environment variable")
			return
		}
	} else {
		slog.Warn("TELEMETRY_ENABLED environment variable not set, telemetry is disabled by default")
		return
	}

	endpoint := os.Getenv("TELEMETRY_ENDPOINT")
	if endpoint == "" {
		slog.Debug("Telemetry endpoint not set, using default")
		endpoint = "https://telemetry-worker.amalgamated-tools.workers.dev"
	}

	slog.Warn("NOTICE: This application collects anonymous telemetry data to help improve the product. To disable telemetry, set the environment variable TELEMETRY_ENABLED=false")

	var installIDPath string
	// Determine install ID path: prefer writable mounted /data folder, fall back to ./data
	if info, err := os.Stat("/data"); err == nil && info.IsDir() {
		if f, err := os.CreateTemp("/data", ".fuente-install-id-probe-*"); err == nil {
			_ = f.Close()
			_ = os.Remove(f.Name())
			installIDPath = "/data/install_id"
		}
	}
	if installIDPath == "" {
		installIDPath = "./data/install_id"
	}
	if installIDPath == "/data/install_id" {
		slog.Debug("Using mounted /data folder for install ID", slog.String("path", installIDPath))
	} else {
		slog.Debug("Using local data folder for install ID", slog.String("path", installIDPath))
	}

	// Only send once per install
	if _, err := os.Stat(installIDPath); err == nil {
		slog.Debug("Telemetry already sent for this install, skipping")
		return
	} else if !os.IsNotExist(err) {
		slog.Error("Failed to check install ID state", slog.String("path", installIDPath), slog.Any("error", err))
		return
	}

	slog.Debug("Install ID not found, sending telemetry data")
	// Create install ID
	id := uuid.New().String()

	payload := Payload{
		Application: "fuente",
		InstallID:   id,
		Version:     version,
		OS:          runtime.GOOS,
		Arch:        runtime.GOARCH,
		Timestamp:   time.Now().UTC().Format(time.RFC3339),
	}

	body, err := json.Marshal(payload)
	if err != nil {
		slog.Error("Failed to marshal telemetry payload", slog.Any("error", err))
		return
	}

	req, err := http.NewRequest("POST", endpoint, bytes.NewBuffer(body))
	if err != nil {
		slog.Error("Failed to create telemetry request", slog.Any("error", err))
		return
	}

	req.Header.Set("Content-Type", "application/json")

	client := &http.Client{
		Timeout: 3 * time.Second,
	}
	resp, err := client.Do(req)
	if err != nil {
		slog.Error("Failed to send telemetry request", slog.Any("error", err))
		return
	}
	defer func() {
		if err := resp.Body.Close(); err != nil {
			slog.Error("Failed to close telemetry response body", slog.Any("error", err))
		}
	}()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		slog.Error("Telemetry request failed", slog.Int("status", resp.StatusCode))
		return
	}

	// Drain the response body so the connection can be reused, but don't log it.
	slog.Debug("Telemetry sent successfully")
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		slog.Error("Failed to drain telemetry response body", slog.Any("error", err))
		return
	}

	dir := strings.TrimSuffix(installIDPath, "/install_id")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		slog.Error("Failed to ensure install ID directory exists", slog.String("path", dir), slog.Any("error", err))
		return
	}

	err = os.WriteFile(installIDPath, []byte(id), 0o600)
	if err != nil {
		slog.Error("Failed to write install ID", slog.Any("error", err))
		return
	}
}

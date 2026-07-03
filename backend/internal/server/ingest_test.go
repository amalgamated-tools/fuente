package server

import (
	"bytes"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/amalgamated-tools/fuente/internal/pb"
	"google.golang.org/protobuf/proto"
	timestamppb "google.golang.org/protobuf/types/known/timestamppb"
)

func TestStreamHealthData_RejectsNonPost(t *testing.T) {
	h := NewHealthHandler()
	req := httptest.NewRequest(http.MethodGet, "/api/v1/tracks/stream", nil)
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected status %d, got %d", http.StatusMethodNotAllowed, rr.Code)
	}
}

func TestStreamHealthData_InvalidProtobuf(t *testing.T) {
	h := NewHealthHandler()
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader([]byte("not a protobuf")))
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusBadRequest {
		t.Fatalf("expected status %d, got %d", http.StatusBadRequest, rr.Code)
	}
}

func TestStreamHealthData_ValidPayload(t *testing.T) {
	payload := &pb.HealthExportPayload{
		UserId: "user-1",
		Records: []*pb.HealthRecord{
			{
				Uuid:      "uuid-1",
				Type:      "HKQuantityTypeIdentifierHeartRate",
				Value:     72,
				Unit:      "count/min",
				Timestamp: timestamppb.Now(),
			},
			// Duplicate UUID should be skipped by the dedupe logic.
			{
				Uuid:      "uuid-1",
				Type:      "HKQuantityTypeIdentifierHeartRate",
				Value:     73,
				Unit:      "count/min",
				Timestamp: timestamppb.Now(),
			},
			// Empty UUID records are always kept.
			{
				Type:      "HKQuantityTypeIdentifierStepCount",
				Value:     1500,
				Unit:      "count",
				Timestamp: timestamppb.Now(),
			},
		},
	}
	body, err := proto.Marshal(payload)
	if err != nil {
		t.Fatalf("failed to marshal payload: %v", err)
	}

	var logBuf bytes.Buffer
	oldDefault := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logBuf, nil)))
	t.Cleanup(func() { slog.SetDefault(oldDefault) })

	h := NewHealthHandler()
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader(body))
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d", http.StatusOK, rr.Code)
	}
	if got := rr.Body.String(); got != "Payload ingested successfully" {
		t.Fatalf("unexpected response body: %q", got)
	}

	logOutput := logBuf.String()
	if !strings.Contains(logOutput, "records_unique=2") {
		t.Fatalf("expected log to contain 'records_unique=2', got: %s", logOutput)
	}
	if !strings.Contains(logOutput, "duplicates_skipped=1") {
		t.Fatalf("expected log to contain 'duplicates_skipped=1', got: %s", logOutput)
	}
}

func TestStreamHealthData_EmptyPayload(t *testing.T) {
	// An empty body unmarshals into an empty payload, which is valid.
	h := NewHealthHandler()
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader([]byte{}))
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d", http.StatusOK, rr.Code)
	}
}

package api

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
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

func drainBody(t *testing.T, rr *httptest.ResponseRecorder) string {
	t.Helper()
	b, err := io.ReadAll(rr.Body)
	if err != nil {
		t.Fatalf("failed to read response body: %v", err)
	}
	return string(b)
}

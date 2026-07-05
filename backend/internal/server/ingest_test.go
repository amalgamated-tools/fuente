package server

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/pb"
	"github.com/amalgamated-tools/fuente/internal/store"
	"google.golang.org/protobuf/proto"
	timestamppb "google.golang.org/protobuf/types/known/timestamppb"
)

func setupTestHandler(t *testing.T) *HealthHandler {
	t.Helper()
	sqlDB, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatalf("open in-memory db: %v", err)
	}
	t.Cleanup(func() { sqlDB.Close() })

	sqlDB.SetMaxOpenConns(1)
	if err := db.RunMigrations(context.Background(), sqlDB, db.DialectSQLite); err != nil {
		t.Fatalf("run migrations: %v", err)
	}

	database := &db.DB{DB: sqlDB, Bun: db.NewBunDB(sqlDB, db.DialectSQLite), Dialect: db.DialectSQLite}
	s := store.NewHealthStore(database)
	return NewHealthHandler(s)
}

func TestStreamHealthData_RejectsNonPost(t *testing.T) {
	h := setupTestHandler(t)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/tracks/stream", nil)
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected status %d, got %d", http.StatusMethodNotAllowed, rr.Code)
	}
}

func TestStreamHealthData_InvalidProtobuf(t *testing.T) {
	h := setupTestHandler(t)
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
			{
				Uuid:      "uuid-1",
				Type:      "HKQuantityTypeIdentifierHeartRate",
				Value:     73,
				Unit:      "count/min",
				Timestamp: timestamppb.Now(),
			},
			{
				Uuid:      "uuid-2",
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

	h := setupTestHandler(t)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader(body))
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d", http.StatusOK, rr.Code)
	}

	var resp map[string]int
	if err := json.NewDecoder(rr.Body).Decode(&resp); err != nil {
		t.Fatalf("failed to decode response: %v", err)
	}
	if resp["inserted"] != 2 {
		t.Fatalf("expected 2 inserted, got %d", resp["inserted"])
	}
	if resp["skipped"] != 1 {
		t.Fatalf("expected 1 skipped, got %d", resp["skipped"])
	}
}

func TestStreamHealthData_CrossRequestDedup(t *testing.T) {
	h := setupTestHandler(t)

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
		},
	}
	body, err := proto.Marshal(payload)
	if err != nil {
		t.Fatalf("failed to marshal payload: %v", err)
	}

	// First request
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader(body))
	rr := httptest.NewRecorder()
	h.StreamHealthData(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("first request: expected 200, got %d", rr.Code)
	}

	// Second request with same UUID should be deduped
	req = httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader(body))
	rr = httptest.NewRecorder()
	h.StreamHealthData(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("second request: expected 200, got %d", rr.Code)
	}

	var resp map[string]int
	if err := json.NewDecoder(rr.Body).Decode(&resp); err != nil {
		t.Fatalf("failed to decode response: %v", err)
	}
	if resp["inserted"] != 0 {
		t.Fatalf("expected 0 inserted on second request, got %d", resp["inserted"])
	}
	if resp["skipped"] != 1 {
		t.Fatalf("expected 1 skipped on second request, got %d", resp["skipped"])
	}
}

func TestStreamHealthData_EmptyPayload(t *testing.T) {
	h := setupTestHandler(t)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader([]byte{}))
	rr := httptest.NewRecorder()

	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d", http.StatusOK, rr.Code)
	}
}

func TestStreamHealthData_WithSourceAndDevice(t *testing.T) {
	payload := &pb.HealthExportPayload{
		UserId: "user-1",
		Records: []*pb.HealthRecord{
			{
				Uuid:      "uuid-src-dev",
				Type:      "HKQuantityTypeIdentifierHeartRate",
				Value:     80,
				Unit:      "count/min",
				Timestamp: timestamppb.Now(),
				SourceRevision: &pb.SourceRevision{
					Name:             "Apple Watch",
					BundleIdentifier: "com.apple.health",
					Version:          "10.0",
				},
				Device: &pb.Device{
					Name:         "Apple Watch",
					Manufacturer: "Apple Inc.",
					Model:        "Watch6,1",
				},
			},
		},
	}
	body, err := proto.Marshal(payload)
	if err != nil {
		t.Fatalf("failed to marshal payload: %v", err)
	}

	h := setupTestHandler(t)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader(body))
	rr := httptest.NewRecorder()
	h.StreamHealthData(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d", http.StatusOK, rr.Code)
	}

	var resp map[string]int
	if err := json.NewDecoder(rr.Body).Decode(&resp); err != nil {
		t.Fatalf("failed to decode response: %v", err)
	}
	if resp["inserted"] != 1 {
		t.Fatalf("expected 1 inserted, got %d", resp["inserted"])
	}
}

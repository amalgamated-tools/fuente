package server

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/pb"
	"github.com/amalgamated-tools/fuente/internal/store"
	"google.golang.org/protobuf/proto"
	timestamppb "google.golang.org/protobuf/types/known/timestamppb"
)

func setupTestHandler(t *testing.T) *HealthHandler {
	t.Helper()
	h, _ := setupTestHandlerWithDB(t)
	return h
}

func setupTestHandlerWithDB(t *testing.T) (*HealthHandler, *sql.DB) {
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
	return NewHealthHandler(s), sqlDB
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

// postPayload marshals payload, sends it to the stream handler, and returns
// the decoded JSON counts.
func postPayload(t *testing.T, h *HealthHandler, payload *pb.HealthExportPayload) map[string]int {
	t.Helper()
	body, err := proto.Marshal(payload)
	if err != nil {
		t.Fatalf("failed to marshal payload: %v", err)
	}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/stream", bytes.NewReader(body))
	rr := httptest.NewRecorder()
	h.StreamHealthData(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d: %s", http.StatusOK, rr.Code, rr.Body.String())
	}
	var resp map[string]int
	if err := json.NewDecoder(rr.Body).Decode(&resp); err != nil {
		t.Fatalf("failed to decode response: %v", err)
	}
	return resp
}

func countRows(t *testing.T, sqlDB *sql.DB, table string) int {
	t.Helper()
	var n int
	if err := sqlDB.QueryRow("SELECT COUNT(*) FROM " + table).Scan(&n); err != nil {
		t.Fatalf("count %s: %v", table, err)
	}
	return n
}

func TestStreamHealthData_DeletesRecordsAndWorkouts(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)
	start := timestamppb.Now()

	postPayload(t, h, &pb.HealthExportPayload{
		Records: []*pb.HealthRecord{
			{Uuid: "keep", Type: "HKQuantityTypeIdentifierStepCount", Value: 10, Unit: "count"},
			{Uuid: "gone", Type: "HKQuantityTypeIdentifierStepCount", Value: 20, Unit: "count"},
			{
				Uuid: "run", Type: "HKWorkoutTypeIdentifier", Value: 600, Unit: "s",
				Workout: &pb.Workout{
					ActivityType: 37,
					Duration:     600,
					Events:       []*pb.WorkoutEvent{{Type: 1, StartDate: start, EndDate: start}},
				},
			},
		},
	})

	resp := postPayload(t, h, &pb.HealthExportPayload{
		DeletedUuids: []string{"gone", "run", "never-stored"},
	})

	if resp["deleted"] != 2 {
		t.Fatalf("expected 2 deleted, got %d", resp["deleted"])
	}
	if got := countRows(t, sqlDB, "health_records"); got != 1 {
		t.Fatalf("expected 1 health record left, got %d", got)
	}
	if got := countRows(t, sqlDB, "workouts"); got != 0 {
		t.Fatalf("expected workouts removed, got %d", got)
	}
	if got := countRows(t, sqlDB, "workout_events"); got != 0 {
		t.Fatalf("expected workout events removed, got %d", got)
	}
}

func TestStreamHealthData_InsertAndDeleteInSamePayload(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)

	resp := postPayload(t, h, &pb.HealthExportPayload{
		Records:      []*pb.HealthRecord{{Uuid: "a", Type: "HKQuantityTypeIdentifierStepCount", Value: 1}},
		DeletedUuids: []string{"a"},
	})

	if resp["inserted"] != 1 || resp["deleted"] != 1 {
		t.Fatalf("expected 1 inserted and 1 deleted, got %v", resp)
	}
	if got := countRows(t, sqlDB, "health_records"); got != 0 {
		t.Fatalf("expected no health records, got %d", got)
	}
}

func TestStreamHealthData_StoresDetailAsJSON(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)

	postPayload(t, h, &pb.HealthExportPayload{
		Records: []*pb.HealthRecord{
			{Uuid: "steps", Type: "HKQuantityTypeIdentifierStepCount", Value: 10, Unit: "count"},
			{
				Uuid: "bp", Type: "HKCorrelationTypeIdentifierBloodPressure",
				Detail: &pb.RecordDetail{Kind: &pb.RecordDetail_BloodPressure{BloodPressure: &pb.BloodPressure{
					SystolicMmhg: 120, DiastolicMmhg: 80, SystolicUuid: "s1", DiastolicUuid: "d1",
				}}},
			},
		},
	})

	var detail sql.NullString
	if err := sqlDB.QueryRow("SELECT detail FROM health_records WHERE uuid = 'steps'").Scan(&detail); err != nil {
		t.Fatal(err)
	}
	if detail.Valid {
		t.Fatalf("expected NULL detail for a plain sample, got %q", detail.String)
	}

	if err := sqlDB.QueryRow("SELECT detail FROM health_records WHERE uuid = 'bp'").Scan(&detail); err != nil {
		t.Fatal(err)
	}
	var got struct {
		BloodPressure struct {
			SystolicMmhg  float64 `json:"systolicMmhg"`
			DiastolicMmhg float64 `json:"diastolicMmhg"`
			SystolicUUID  string  `json:"systolicUuid"`
		} `json:"bloodPressure"`
	}
	if err := json.Unmarshal([]byte(detail.String), &got); err != nil {
		t.Fatalf("detail is not JSON: %v (%q)", err, detail.String)
	}
	if got.BloodPressure.SystolicMmhg != 120 || got.BloodPressure.DiastolicMmhg != 80 || got.BloodPressure.SystolicUUID != "s1" {
		t.Fatalf("unexpected detail: %s", detail.String)
	}
}

func TestStreamHealthData_StoresRouteAndMedicationDetail(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)

	dose := 2.0
	resp := postPayload(t, h, &pb.HealthExportPayload{Records: []*pb.HealthRecord{
		{
			Uuid: "route", Type: "HKWorkoutRouteTypeIdentifier",
			Detail: &pb.RecordDetail{Kind: &pb.RecordDetail_WorkoutRoute{WorkoutRoute: &pb.WorkoutRoute{
				WorkoutUuid: "w1",
				Points:      []*pb.RoutePoint{{Timestamp: 1, Latitude: 40.5, Longitude: -74.25}},
			}}},
		},
		{
			Uuid: "dose", Type: "HKMedicationDoseEventTypeIdentifierMedicationDoseEvent",
			Detail: &pb.RecordDetail{Kind: &pb.RecordDetail_MedicationDose{MedicationDose: &pb.MedicationDose{
				MedicationName: "Vitamin D", LogStatus: "taken", DoseQuantity: &dose,
			}}},
		},
	}})
	// The app needs version 2 before it marks routes and doses as synced.
	if resp["detail_version"] != 2 {
		t.Fatalf("expected detail_version 2, got %v", resp)
	}

	read := func(uuid string) string {
		var detail string
		if err := sqlDB.QueryRow("SELECT detail FROM health_records WHERE uuid = ?", uuid).Scan(&detail); err != nil {
			t.Fatal(err)
		}
		return detail
	}
	if got := read("route"); !strings.Contains(got, `"workoutUuid":"w1"`) || !strings.Contains(got, `"latitude":40.5`) {
		t.Fatalf("unexpected route detail: %s", got)
	}
	if got := read("dose"); !strings.Contains(got, `"medicationName":"Vitamin D"`) || !strings.Contains(got, `"doseQuantity":2`) {
		t.Fatalf("unexpected dose detail: %s", got)
	}
}

func TestStreamHealthData_ReplacesProfile(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)

	profile := func(bloodType string) *pb.HealthExportPayload {
		return &pb.HealthExportPayload{Records: []*pb.HealthRecord{{
			Uuid: "profile", Type: "FuenteProfile",
			Detail: &pb.RecordDetail{Kind: &pb.RecordDetail_Profile{Profile: &pb.Profile{BloodType: bloodType}}},
		}}}
	}
	postPayload(t, h, profile("aPositive"))
	postPayload(t, h, profile("oNegative"))

	if got := countRows(t, sqlDB, "health_records"); got != 1 {
		t.Fatalf("expected one profile row, got %d", got)
	}
	var detail string
	if err := sqlDB.QueryRow("SELECT detail FROM health_records WHERE uuid = 'profile'").Scan(&detail); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(detail, "oNegative") {
		t.Fatalf("expected the newer profile, got %s", detail)
	}
}

// A server from before detail existed stored samples without it. Once
// upgraded, the replayed sample fills the detail in, but a duplicate never
// overwrites detail that's already stored.
func TestStreamHealthData_ReplayFillsMissingDetail(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)

	bp := func(systolic float64) *pb.HealthExportPayload {
		return &pb.HealthExportPayload{Records: []*pb.HealthRecord{{
			Uuid: "bp-1", Type: "HKCorrelationTypeIdentifierBloodPressure",
			Detail: &pb.RecordDetail{Kind: &pb.RecordDetail_BloodPressure{
				BloodPressure: &pb.BloodPressure{SystolicMmhg: systolic, DiastolicMmhg: 80},
			}},
		}}}
	}
	postPayload(t, h, &pb.HealthExportPayload{Records: []*pb.HealthRecord{{
		Uuid: "bp-1", Type: "HKCorrelationTypeIdentifierBloodPressure",
	}}})

	resp := postPayload(t, h, bp(120))
	if resp["detail_version"] != DetailVersion {
		t.Fatalf("expected detail_version %d in reply, got %v", DetailVersion, resp)
	}
	resp = postPayload(t, h, bp(999))
	if resp["skipped"] != 1 || resp["inserted"] != 0 {
		t.Fatalf("expected the duplicate to be skipped, got %v", resp)
	}

	if got := countRows(t, sqlDB, "health_records"); got != 1 {
		t.Fatalf("expected one row, got %d", got)
	}
	var detail string
	if err := sqlDB.QueryRow("SELECT detail FROM health_records WHERE uuid = 'bp-1'").Scan(&detail); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(detail, "120") || strings.Contains(detail, "999") {
		t.Fatalf("expected the first detail to be kept, got %s", detail)
	}
}

// Removing every profile field deletes the stored snapshot.
func TestStreamHealthData_DeletesProfile(t *testing.T) {
	h, sqlDB := setupTestHandlerWithDB(t)
	postPayload(t, h, &pb.HealthExportPayload{Records: []*pb.HealthRecord{{
		Uuid: "profile", Type: "FuenteProfile",
		Detail: &pb.RecordDetail{Kind: &pb.RecordDetail_Profile{Profile: &pb.Profile{BloodType: "aPositive"}}},
	}}})
	postPayload(t, h, &pb.HealthExportPayload{DeletedUuids: []string{"profile"}})
	if got := countRows(t, sqlDB, "health_records"); got != 0 {
		t.Fatalf("expected the profile row to be deleted, got %d rows", got)
	}
}

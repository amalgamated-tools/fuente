package server

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"sort"

	"github.com/amalgamated-tools/fuente/internal/pb"
	"github.com/amalgamated-tools/fuente/internal/store"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// HealthHandler handles incoming HealthKit telemetry data streams
type HealthHandler struct {
	store *store.HealthStore
}

func NewHealthHandler(s *store.HealthStore) *HealthHandler {
	return &HealthHandler{store: s}
}

func (h *HealthHandler) StreamHealthData(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()

	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	slog.InfoContext(ctx, "📥 Incoming health data payload received")

	defer func() {
		if err := r.Body.Close(); err != nil {
			slog.ErrorContext(ctx, "❌ Failed to close request body", slog.Any("error", err))
		}
	}()

	const maxBodyBytes int64 = 64 << 20
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)

	body, err := io.ReadAll(r.Body)
	if err != nil {
		if _, ok := err.(*http.MaxBytesError); ok {
			http.Error(w, "Payload too large", http.StatusRequestEntityTooLarge)
			return
		}
		slog.ErrorContext(ctx, "❌ Failed to read request body", slog.Any("error", err))
		http.Error(w, "Internal server error", http.StatusInternalServerError)
		return
	}

	var payload pb.HealthExportPayload
	if err := proto.Unmarshal(body, &payload); err != nil {
		slog.ErrorContext(ctx, "❌ Failed to unmarshal protobuf payload", slog.Any("error", err))
		http.Error(w, "Bad request: invalid protobuf format", http.StatusBadRequest)
		return
	}

	records := payload.GetRecords()
	deletedUUIDs := payload.GetDeletedUuids()
	slog.InfoContext(ctx, "✅ Parsed payload",
		slog.Int("records_total", len(records)),
		slog.Int("deleted_total", len(deletedUUIDs)),
	)

	if slog.Default().Enabled(ctx, slog.LevelDebug) {
		for i, record := range records {
			logRecord(ctx, i+1, record)
		}
	}

	if h.store == nil {
		slog.ErrorContext(ctx, "❌ Health store not configured")
		http.Error(w, "Internal server error", http.StatusInternalServerError)
		return
	}

	result, err := h.store.ApplyChanges(ctx, records, deletedUUIDs)
	if err != nil {
		slog.ErrorContext(ctx, "❌ Failed to persist records", slog.Any("error", err))
		if isDatabaseUnavailable(err) {
			// Nothing was committed; the app waits and sends the batch again.
			w.Header().Set("Retry-After", "5")
			http.Error(w, "Database unavailable, try again", http.StatusServiceUnavailable)
			return
		}
		http.Error(w, "Internal server error", http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	if err := json.NewEncoder(w).Encode(map[string]int{
		"inserted": result.Inserted,
		"skipped":  result.Skipped,
		"deleted":  result.Deleted,
		// Tells the app this server stores record detail; an older server
		// would accept the upload and silently drop it.
		"detail_version": DetailVersion,
	}); err != nil {
		slog.ErrorContext(ctx, "❌ Failed to write response", slog.Any("error", err))
	}
}

// DetailVersion is reported in every upload reply. The app won't mark records
// with detail as synced unless the reply's version covers their kind.
// Bump it whenever a RecordDetail kind is added:
//
//	1: blood pressure, ECG, audiogram, State of Mind, profile
//	2: workout route, medication dose
const DetailVersion = 2

// formatTimestamp renders a protobuf timestamp for logging, or "<unset>" if absent.
func formatTimestamp(ts *timestamppb.Timestamp) string {
	if ts == nil {
		return "<unset>"
	}
	return ts.AsTime().Local().String()
}

// logRecord emits every field carried on a HealthRecord so the full wire
// payload is visible during ingest. Optional sub-messages (source, device,
// workout, metadata) are only printed when present.
func logRecord(ctx context.Context, n int, record *pb.HealthRecord) {
	const maxRecordsToLog = 50
	if n > maxRecordsToLog {
		if n == maxRecordsToLog+1 {
			slog.InfoContext(ctx, "... skipping record logs", slog.Int("max_records_to_log", maxRecordsToLog))
		}
		return
	}

	tsStr := formatTimestamp(record.GetTimestamp())
	startStr := formatTimestamp(record.GetStartDate())
	endStr := formatTimestamp(record.GetEndDate())

	slog.InfoContext(ctx,
		"Health record",
		slog.Int("index", n),
		slog.String("uuid", record.GetUuid()),
		slog.String("type", record.GetType()),
		slog.Float64("value", record.GetValue()),
		slog.String("unit", record.GetUnit()),
		slog.String("timestamp", tsStr),
		slog.String("start_date", startStr),
		slog.String("end_date", endStr),
	)
	if c := record.GetCount(); c != 0 {
		slog.InfoContext(ctx, "Health record count", slog.Int64("count", c), slog.String("uuid", record.GetUuid()))
	}
	if src := record.GetSourceRevision(); src != nil {
		slog.InfoContext(ctx,
			"📱 Source revision",
			slog.String("uuid", record.GetUuid()),
			slog.String("name", src.GetName()),
			slog.String("bundle_identifier", src.GetBundleIdentifier()),
			slog.String("version", src.GetVersion()),
			slog.String("operating_system_version", src.GetOperatingSystemVersion()),
		)
	}
	if dev := record.GetDevice(); dev != nil {
		slog.InfoContext(ctx,
			"⌚ Device",
			slog.String("uuid", record.GetUuid()),
			slog.String("name", dev.GetName()),
			slog.String("manufacturer", dev.GetManufacturer()),
			slog.String("model", dev.GetModel()),
			slog.String("hardware_version", dev.GetHardwareVersion()),
			slog.String("firmware_version", dev.GetFirmwareVersion()),
			slog.String("software_version", dev.GetSoftwareVersion()),
			slog.String("local_identifier", dev.GetLocalIdentifier()),
			slog.String("udi_device_identifier", dev.GetUdiDeviceIdentifier()),
		)
	}
	if meta := record.GetMetadata(); len(meta) > 0 {
		keys := make([]string, 0, len(meta))
		for k := range meta {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			slog.InfoContext(ctx, "🏷 Metadata", slog.String("uuid", record.GetUuid()), slog.String("key", k), slog.String("value", meta[k]))
		}
	}
	if w := record.GetWorkout(); w != nil {
		slog.InfoContext(ctx,
			"🏋 Workout",
			slog.String("uuid", record.GetUuid()),
			slog.Int("activity_type", int(w.GetActivityType())),
			slog.Float64("duration_seconds", w.GetDuration()),
			slog.Float64("total_energy_burned_kcal", w.GetTotalEnergyBurned()),
			slog.Float64("total_distance_m", w.GetTotalDistance()),
			slog.Float64("total_flights_climbed", w.GetTotalFlightsClimbed()),
			slog.Float64("total_swimming_stroke_count", w.GetTotalSwimmingStrokeCount()),
		)
		for j, ev := range w.GetEvents() {
			slog.InfoContext(ctx,
				"Workout event",
				slog.String("uuid", record.GetUuid()),
				slog.Int("event_index", j+1),
				slog.Int("event_type", int(ev.GetType())),
				slog.String("start_date", formatTimestamp(ev.GetStartDate())),
				slog.String("end_date", formatTimestamp(ev.GetEndDate())),
			)
		}
	}
}

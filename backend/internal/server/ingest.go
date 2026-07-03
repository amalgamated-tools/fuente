package server

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"sort"

	"github.com/amalgamated-tools/fuente/internal/pb"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// HealthHandler handles incoming HealthKit telemetry data streams
type HealthHandler struct{}

func NewHealthHandler() *HealthHandler {
	return &HealthHandler{}
}

func (h *HealthHandler) StreamHealthData(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()

	// 1. Only allow POST requests
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	slog.InfoContext(ctx, "📥 Incoming health data payload received from iPhone")

	defer func() {
		if err := r.Body.Close(); err != nil {
			slog.ErrorContext(ctx, "❌ Failed to close request body", slog.Any("error", err))
		}
	}()

	// 2. Read the raw binary bytes from the request body
	const maxBodyBytes int64 = 64 << 20 // 64 MiB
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

	// 3. Unmarshal the binary bytes into your generated Protobuf struct
	var payload pb.HealthExportPayload
	if err := proto.Unmarshal(body, &payload); err != nil {
		slog.ErrorContext(ctx, "❌ Failed to unmarshal protobuf payload", slog.Any("error", err))
		http.Error(w, "Bad request: invalid protobuf format", http.StatusBadRequest)
		return
	}

	// 4. Deduplicate by HealthKit UUID and log for verification.
	records := payload.GetRecords()
	slog.InfoContext(ctx, "✅ Successfully parsed payload", slog.Int("records_total", len(records)))

	seen := make(map[string]struct{}, len(records))
	var deduped []*pb.HealthRecord
	var skipped int
	for _, record := range records {
		uuid := record.GetUuid()
		// Records without a UUID can't be deduped; keep them as-is.
		if uuid != "" {
			if _, exists := seen[uuid]; exists {
				skipped++
				continue
			}
			seen[uuid] = struct{}{}
		}
		deduped = append(deduped, record)
	}
	slog.InfoContext(ctx, "🧹 Deduped payload", slog.Int("records_unique", len(deduped)), slog.Int("duplicates_skipped", skipped))

	if slog.Default().Enabled(ctx, slog.LevelDebug) {
		for i, record := range deduped {
			logRecord(ctx, i+1, record)
		}
	}

	// 5. Respond with a 200 OK status
	w.WriteHeader(http.StatusOK)
	if _, err := w.Write([]byte("Payload ingested successfully")); err != nil {
		slog.ErrorContext(ctx, "❌ Failed to write response", slog.Any("error", err))
	}
}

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

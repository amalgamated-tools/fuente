package api

import (
	"io"
	"log"
	"net/http"
	"sort"

	"github.com/amalgamated-tools/fuente/internal/pb"
	"google.golang.org/protobuf/proto"
)

// HealthHandler handles incoming HealthKit telemetry data streams
type HealthHandler struct{}

func NewHealthHandler() *HealthHandler {
	return &HealthHandler{}
}

func (h *HealthHandler) StreamHealthData(w http.ResponseWriter, r *http.Request) {
	// 1. Only allow POST requests
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	log.Println("📥 Incoming health data payload received from iPhone...")

	defer func() {
		if err := r.Body.Close(); err != nil {
			log.Printf("❌ Failed to close request body: %v\n", err)
		}
	}()

	// 2. Read the raw binary bytes from the request body
	body, err := io.ReadAll(r.Body)
	if err != nil {
		log.Printf("❌ Failed to read request body: %v\n", err)
		http.Error(w, "Internal server error", http.StatusInternalServerError)
		return
	}

	// 3. Unmarshal the binary bytes into your generated Protobuf struct
	var payload pb.HealthExportPayload
	if err := proto.Unmarshal(body, &payload); err != nil {
		log.Printf("❌ Failed to unmarshal protobuf payload: %v\n", err)
		http.Error(w, "Bad request: invalid protobuf format", http.StatusBadRequest)
		return
	}

	// 4. Deduplicate by HealthKit UUID and log for verification.
	records := payload.GetRecords()
	log.Printf("✅ Successfully parsed payload! Total records received: %d\n", len(records))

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
	log.Printf("🧹 Deduped payload: %d unique, %d duplicates skipped\n", len(deduped), skipped)

	for i, record := range deduped {
		logRecord(i+1, record)
	}

	// 5. Respond with a 200 OK status
	w.WriteHeader(http.StatusOK)
	if _, err := w.Write([]byte("Payload ingested successfully")); err != nil {
		log.Printf("❌ Failed to write response: %v\n", err)
	}
}

// logRecord emits every field carried on a HealthRecord so the full wire
// payload is visible during ingest. Optional sub-messages (source, device,
// workout, metadata) are only printed when present.
func logRecord(n int, record *pb.HealthRecord) {
	const maxRecordsToLog = 50
	if n > maxRecordsToLog {
		if n == maxRecordsToLog+1 {
			log.Printf("   ... skipping record logs after %d records\n", maxRecordsToLog)
		}
		return
	}

	tsStr := "<unset>"
	if ts := record.GetTimestamp(); ts != nil {
		tsStr = ts.AsTime().Local().String()
	}
	startStr := tsStr
	if ts := record.GetStartDate(); ts != nil {
		startStr = ts.AsTime().Local().String()
	}
	endStr := tsStr
	if ts := record.GetEndDate(); ts != nil {
		endStr = ts.AsTime().Local().String()
	}

	log.Printf("   [%d] %s | Type: %s | Value: %.2f %s | Time: %s\n",
		n,
		record.GetUuid(),
		record.GetType(),
		record.GetValue(),
		record.GetUnit(),
		tsStr,
	)
	log.Printf("       ⏱  Interval: %s → %s\n", startStr, endStr)
	if c := record.GetCount(); c != 0 {
		log.Printf("       #  Count: %d\n", c)
	}
	if src := record.GetSourceRevision(); src != nil {
		log.Printf("       📱 Source: %s (%s) version=%s os=%s\n",
			src.GetName(),
			src.GetBundleIdentifier(),
			src.GetVersion(),
			src.GetOperatingSystemVersion(),
		)
	}
	if dev := record.GetDevice(); dev != nil {
		log.Printf("       ⌚️ Device: %s | manufacturer=%s model=%s hw=%s fw=%s sw=%s localID=%s udi=%s\n",
			dev.GetName(),
			dev.GetManufacturer(),
			dev.GetModel(),
			dev.GetHardwareVersion(),
			dev.GetFirmwareVersion(),
			dev.GetSoftwareVersion(),
			dev.GetLocalIdentifier(),
			dev.GetUdiDeviceIdentifier(),
		)
	}
	if meta := record.GetMetadata(); len(meta) > 0 {
		keys := make([]string, 0, len(meta))
		for k := range meta {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			log.Printf("       🏷  Metadata: %s = %s\n", k, meta[k])
		}
	}
	if w := record.GetWorkout(); w != nil {
		log.Printf("       🏋️ Workout: activityType=%d duration=%.2fs energy=%.2fkcal distance=%.2fm flights=%.2f strokes=%.2f\n",
			w.GetActivityType(),
			w.GetDuration(),
			w.GetTotalEnergyBurned(),
			w.GetTotalDistance(),
			w.GetTotalFlightsClimbed(),
			w.GetTotalSwimmingStrokeCount(),
		)
		for j, ev := range w.GetEvents() {
			startStr, endStr := "<unset>", "<unset>"
			if ts := ev.GetStartDate(); ts != nil {
				startStr = ts.AsTime().Local().String()
			}
			if ts := ev.GetEndDate(); ts != nil {
				endStr = ts.AsTime().Local().String()
			}
			log.Printf("          ↳ event[%d] type=%d %s → %s\n",
				j+1,
				ev.GetType(),
				startStr,
				endStr,
			)
		}
	}
}

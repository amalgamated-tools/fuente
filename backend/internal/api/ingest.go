package api

import (
	"io"
	"log"
	"net/http"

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
		log.Printf("   [%d] %s | Type: %s | Value: %.2f %s | Time: %s\n",
			i+1,
			record.GetUuid(),
			record.GetType(),
			record.GetValue(),
			record.GetUnit(),
			record.GetTimestamp().AsTime().Local().String(),
		)
	}

	// 5. Respond with a 200 OK status
	w.WriteHeader(http.StatusOK)
	if _, err := w.Write([]byte("Payload ingested successfully")); err != nil {
		log.Printf("❌ Failed to write response: %v\n", err)
	}
}

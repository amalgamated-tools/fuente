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

	// 2. Read the raw binary bytes from the request body
	body, err := io.ReadAll(r.Body)
	if err != nil {
		log.Printf("❌ Failed to read request body: %v\n", err)
		http.Error(w, "Internal server error", http.StatusInternalServerError)
		return
	}
	defer r.Body.Close()

	// 3. Unmarshal the binary bytes into your generated Protobuf struct
	var payload pb.HealthExportPayload
	if err := proto.Unmarshal(body, &payload); err != nil {
		log.Printf("❌ Failed to unmarshal protobuf payload: %v\n", err)
		http.Error(w, "Bad request: invalid protobuf format", http.StatusBadRequest)
		return
	}

	// 4. Print out metrics to the console for testing verification
	records := payload.GetRecords()
	log.Printf("✅ Successfully parsed payload! Total records received: %d\n", len(records))

	for i, record := range records {
		// Just log the first few or all since we limited it to 10 per type
		log.Printf("   [%d] Type: %s | Value: %.2f %s | Time: %s\n",
			i+1,
			record.GetType(),
			record.GetValue(),
			record.GetUnit(),
			record.GetTimestamp().AsTime().Local().String(),
		)
	}

	// 5. Respond with a 200 OK status
	w.WriteHeader(http.StatusOK)
	w.Write([]byte("Payload ingested successfully"))
}

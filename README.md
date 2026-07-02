# Fuente

Fuente is a prototype health-data pipeline with two parts:

- an iOS app that reads Apple Health / HealthKit data and serializes it with Protocol Buffers
- a Go backend that accepts either streamed protobuf payloads or uploaded Apple Health export ZIP files

## Repository layout

```text
.
├── backend/                  Go HTTP server and ingestion code
│   ├── cmd/server/           Server entrypoint
│   └── internal/
│       ├── api/              HTTP handlers
│       ├── ingest/           Apple Health ZIP/XML parsing
│       ├── pb/               Generated Go protobuf types
│       └── storage/          Storage-facing domain models
├── ios/Fuente/               SwiftUI iOS app
│   └── Fuente/Models/proto/  Generated Swift protobuf types
├── proto/                    Shared protobuf schema
├── testfile/                 Sample export fixtures
└── compile_protos.sh         Regenerates Go and Swift protobuf code
```

## How it works

### iOS app

The SwiftUI app requests HealthKit access, reads a broad set of quantity and category types, converts samples into the shared `HealthRecord` protobuf message, and serializes them into a `HealthExportPayload`.

Key files:

- `/home/runner/work/fuente/fuente/ios/Fuente/Fuente/ContentView.swift`
- `/home/runner/work/fuente/fuente/ios/Fuente/Fuente/Models/HealthKitManager.swift`

### Backend

The Go server starts on port `8080` and exposes two routes:

- `POST /api/v1/tracks/stream` — accepts a raw protobuf payload
- `POST /api/v1/tracks/ingest` — accepts a multipart form upload containing an Apple Health export ZIP

For ZIP imports, the backend opens the archive, finds `export.xml`, and streams XML records out of the file instead of loading the whole export into memory.

Key files:

- `/home/runner/work/fuente/fuente/backend/cmd/server/main.go`
- `/home/runner/work/fuente/fuente/backend/internal/api/ingest.go`
- `/home/runner/work/fuente/fuente/backend/internal/api/zip.go`
- `/home/runner/work/fuente/fuente/backend/internal/ingest/zip_parser.go`

## Shared schema

The protobuf contract lives in `/home/runner/work/fuente/fuente/proto/health.proto` and currently defines:

- `HealthRecord`
- `HealthExportPayload`

Generated code is checked in for both platforms:

- Go: `/home/runner/work/fuente/fuente/backend/internal/pb/health.pb.go`
- Swift: `/home/runner/work/fuente/fuente/ios/Fuente/Fuente/Models/proto/health.pb.swift`

## Local development

### Prerequisites

- Go `1.26.4`
- `protoc`
- `protoc-gen-go`
- Swift/Xcode with HealthKit support for the iOS app

### Run the backend

```bash
cd /home/runner/work/fuente/fuente/backend
go run ./cmd/server
```

### Test and build the backend

```bash
cd /home/runner/work/fuente/fuente/backend
go test ./...
go build ./cmd/server
```

### Regenerate protobufs

```bash
cd /home/runner/work/fuente/fuente
./compile_protos.sh
```

## Sample data

Sample Apple Health export fixtures live under `/home/runner/work/fuente/fuente/testfile/`, including:

- `mock_export.zip`
- `apple_health_export/export.xml`

You can use them to exercise the ZIP import endpoint during local development.

## Current state

This repository is an early-stage prototype. The backend currently logs parsed data and defines a normalized metric model, but persistence and production deployment concerns are not implemented yet.

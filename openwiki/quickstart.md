# Fuente Project Quickstart Guide

## Overview
Fuente is a health data pipeline connecting iOS HealthKit data with a Go backend. It accepts:
- **Streaming**: Protobuf payloads via HTTP
- **Batch**: ZIP file exports from Apple Health

## Repository Structure
```
.
├── backend/                  Go HTTP server and ingestion code
│   ├── cmd/server/           Server entrypoint
│   ├── db/migrations/        SQL migrations (postgres/ and sqlite/)
│   └── internal/
│       ├── db/               Database setup and migration runner
│       ├── ingest/           Apple Health ZIP/XML parsing
│       ├── otel/             Logging and OpenTelemetry setup
│       ├── pb/               Generated Go protobuf types
│       ├── server/           HTTP handlers and routing
│       └── telemetry/        Anonymous telemetry (opt-in)
├── ios/Fuente/               SwiftUI iOS app
│   └── Fuente/Models/proto/  Generated Swift protobuf types
├── proto/                    Shared protobuf schema
├── docker-compose.yml        Run the backend in Docker (SQLite)
└── docker-compose.postgres.yml  Override to add a PostgreSQL service
```

## Getting Started

### Prerequisites
- Go 1.26.4
- `protoc`, `protoc-gen-go`, `protoc-gen-swift` (only for schema regeneration)
- Swift/Xcode with HealthKit support

[mise](https://mise.jdx.dev/) can pin the Go version automatically; a `mise.toml` is included.

### Run the Backend
```bash
# Start once (no reload)
make run

# Start with live reload via air
make dev
```

### API Endpoints
- `GET  /api/health` — health check, returns `{"status":"ok"}`
- `POST /api/v1/tracks/stream` — accepts a raw binary protobuf payload
- `POST /api/v1/tracks/ingest` — accepts a multipart ZIP file upload

## Key Documentation Sections
- [Architecture Overview](architecture/overview.md) — System design and components
- [Database Schema](architecture/database.md) — Data model and migrations
- [Backend Ingestion](backend/ingestion.md) — ZIP file processing workflow

## Key Files
- `backend/cmd/server/main.go` — Server entrypoint
- `backend/internal/server/ingest.go` — Protobuf stream ingestion handler
- `backend/internal/server/zip.go` — ZIP upload ingestion handler
- `backend/internal/ingest/zip_parser.go` — ZIP/XML parsing
- `ios/Fuente/Fuente/Services/HealthKitService.swift` — iOS HealthKit integration
- `proto/health.proto` — Shared protobuf schema

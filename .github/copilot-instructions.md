# Fuente

Fuente exports Apple HealthKit data from an iOS app to a self-hosted ("home lab") Go backend. A shared Protobuf schema keeps the two sides in sync.

## Repository layout

- `proto/` — `health.proto`, the **single source of truth** for the wire format shared by both apps.
- `backend/` — Go HTTP server that ingests health payloads. The Go module root is here, not the repo root.
- `ios/Fuente/` — SwiftUI app that reads HealthKit samples, serializes them to Protobuf, and streams them to the backend.
- `testfile/` — sample Apple Health data (`apple_health_export/export.xml`, `mock_export.zip`) for exercising the ingest path.

## Protobuf is generated, not hand-edited

`health.pb.go` and `health.pb.swift` are generated from `proto/health.proto`. Never edit the generated files directly. After changing the `.proto`, regenerate both from the repo root:

```bash
./compile_protos.sh   # requires protoc + protoc-gen-go + protoc-gen-swift
```

This writes the Go model into `backend/internal/pb/` and the Swift model into `ios/Fuente/Models/proto/`. Keep both sides regenerated together so the wire format stays consistent.

## Backend (Go)

Run all commands from `backend/`:

```bash
go build ./cmd/server   # build the server binary
go test ./...           # run the full test suite
go test ./internal/ingest -run TestName   # run a single test
go run ./cmd/server     # start on :8080
```

From the repo root, a `Makefile` wraps the common tasks: `make dev` runs the
server with live reload via [air](https://github.com/air-verse/air)
(auto-installing it if missing, config in `backend/.air.toml`), and
`make run` / `make build` / `make test` / `make protos` mirror the commands above.

- Module path is `github.com/amalgamated-tools/fuente`, so internal imports are `.../internal/api`, `.../internal/pb`, etc. — there is **no** `backend/` segment in import paths even though the code lives under `backend/`.
- Uses only the Go standard library `net/http` (no web framework). Routes are registered in `cmd/server/main.go`.
- `internal/api` holds HTTP handlers on `HealthHandler`; `internal/ingest` stream-parses the Apple Health `export.xml` out of an uploaded zip; `internal/storage` defines the target row shape (`NormalizedMetric`) — persistence is not yet wired up.
- Two ingest paths exist: a raw binary Protobuf stream and a multipart zip upload (Apple's full export). The zip handler accepts `application/octet-stream` specifically so iOS Shortcuts uploads pass.

## iOS (Swift / SwiftUI)

- `HealthKitManager` (an `@MainActor ObservableObject`) requests HealthKit authorization, queries samples for a large fixed list of quantity/category types, builds `Health_HealthExportPayload`, and POSTs the serialized bytes to the backend.
- The backend host is currently a **hardcoded LAN IP** in `HealthKitManager.exportAllData()` — expect to change it for local testing.
- Uses the SwiftProtobuf runtime (`Health_*` generated types) and the modern `HKSampleQueryDescriptor` async API.
- Build/test via Xcode or `xcodebuild` against `ios/Fuente/Fuente.xcodeproj` (scheme `Fuente`); tests use the Swift Testing framework (`import Testing`, `@Test`, `#expect`), not XCTest.

## Conventions

- Log lines throughout the backend use emoji prefixes (📥 📦 ✅ ❌) to mark stages — match that style when adding logs.
- HealthKit sample types are normalized by stripping the `HKQuantityTypeIdentifier` / `HKCategoryTypeIdentifier` prefix for display; the raw identifier is what gets sent over the wire as `type`.

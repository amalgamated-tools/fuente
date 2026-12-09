# Fuente

Fuente is a self-hosted health-data pipeline with two parts:

- an iOS app that reads Apple Health / HealthKit data and serializes it with Protocol Buffers
- a Go backend that accepts either streamed protobuf payloads or uploaded Apple Health export ZIP files, and persists them to a database

## Repository layout

```text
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
├── testfile/                 Sample export fixtures
├── compile_protos.sh         Regenerates Go and Swift protobuf code
├── docker-compose.yml        Run the backend in Docker (SQLite)
└── docker-compose.postgres.yml  Override to add a PostgreSQL service
```

## How it works

### iOS app

The SwiftUI app requests HealthKit access and syncs a broad set of quantity, category, and workout types incrementally. For each type it runs an anchored HealthKit query, converts new samples into the shared `HealthRecord` protobuf message, and sends them with any deleted sample UUIDs in batches of `HealthExportPayload`. The anchor for each type is saved only after the server accepts a batch. The first sync sends the full history; later syncs send only changes. "Re-export Everything on Next Sync" clears the saved anchors.

Key files:

- `ios/Fuente/Fuente/Services/SyncEngine.swift` — incremental sync loop
- `ios/Fuente/Fuente/Services/AnchorStore.swift` — saved query anchors
- `ios/Fuente/Fuente/Services/SyncDestination.swift` — where batches go
- `ios/Fuente/Fuente/Services/HealthKitService.swift` — HealthKit access
- `ios/Fuente/Fuente/Services/HealthRecordMapper.swift` — HealthKit → protobuf
- `ios/Fuente/Fuente/Services/SetupLink.swift` — `fuente://setup` links from the setup QR code
- `ios/Fuente/Fuente/ViewModels/ExportViewModel.swift`

### Backend

The Go server starts on port `8080` and exposes three routes. The two data routes require `Authorization: Bearer <FUENTE_API_TOKEN>`; the health check is public.

- `GET  /api/health` — health check, returns `{"status":"ok"}`
- `POST /api/v1/tracks/stream` — accepts a raw binary protobuf payload; inserts new records (deduped on UUID) and deletes any listed in `deleted_uuids`, in one transaction
- `POST /api/v1/tracks/ingest` — accepts a `multipart/form-data` upload with the Apple Health export ZIP in a `file` part (the file part may be `application/zip` or `application/octet-stream` for iOS Shortcuts)

For ZIP imports, the backend opens the archive, finds `export.xml`, and streams XML records out of the file instead of loading the whole export into memory.

Key files:

- `backend/cmd/server/main.go`
- `backend/internal/server/ingest.go`
- `backend/internal/server/zip.go`
- `backend/internal/ingest/zip_parser.go`

### Persistence

The backend stores ingested records in a SQL database. By default it uses an embedded SQLite file; set `DATABASE_URL` to a `postgres://` URL to switch to PostgreSQL.

Migrations are embedded in the binary and applied automatically on startup. The schema covers source revisions, devices, workouts, workout events, and health records.

## Shared schema

The protobuf contract lives in `proto/health.proto` and defines:

- `HealthRecord` — a single HealthKit sample with timestamps, value, unit, UUID, source, device, metadata, and optional workout details
- `HealthExportPayload` — a batch of `HealthRecord` messages for a user, plus `deleted_uuids` for samples removed from HealthKit (the server deletes matching records)
- `SourceRevision` — originating app/source and its versions (mirrors `HKSourceRevision`)
- `Device` — hardware that generated the sample (mirrors `HKDevice`)
- `Workout` — workout aggregate statistics (mirrors `HKWorkout`)
- `WorkoutEvent` — individual workout events such as pauses and laps

Generated code is checked in for both platforms:

- Go: `backend/internal/pb/health.pb.go`
- Swift: `ios/Fuente/Fuente/Models/proto/health.pb.swift`

## Local development

### Prerequisites

- Go `1.26.4`
- `protoc`, `protoc-gen-go`, `protoc-gen-swift` (only needed to regenerate protobufs)
- Swift/Xcode with HealthKit support for the iOS app

[mise](https://mise.jdx.dev/) can pin the Go version automatically; a `mise.toml` is included.

### Run the backend

```bash
# Start once (no reload)
make run

# Start with live reload via air
make dev
```

Or directly from the `backend/` directory:

```bash
cd backend
export FUENTE_API_TOKEN=$(openssl rand -hex 32)
echo "$FUENTE_API_TOKEN"   # copy this into the iOS app's Settings
go run ./cmd/server
```

The server won't start without `FUENTE_API_TOKEN`. For local development you can set `FUENTE_AUTH_DISABLED=true` instead.

#### Connect the iOS app

The quickest way is a QR code. In another terminal with the same `FUENTE_API_TOKEN`, run:

```bash
go run ./cmd/server setup-qr --url http://192.168.1.10:8080
```

Use the address your iPhone uses to reach the server; without `--url` (or `FUENTE_PUBLIC_URL`) the command lists this machine's local addresses. Scan the code with the iPhone Camera app, tap the Fuente banner, check the server address, and tap Connect. The code contains the token, so don't share it or keep screenshots of it. The server never prints it on its own, so the token stays out of logs.

You can also tap the gear icon and enter the server address and the same token by hand. Either way, the token is stored in the device's Keychain.

The app sends the token with every request, so it only allows plain `http://` for addresses on your local network or Tailscale: private IPs, `localhost`, `.local` names, single-word hostnames, and Tailscale's `100.64.0.0/10` range. Anything else needs `https://`, for example behind a reverse proxy or `tailscale serve`.

The app sends the token with every request, so it only allows plain `http://` for addresses on your local network or Tailscale: private IPs, `localhost`, `.local` names, single-word hostnames, and Tailscale's `100.64.0.0/10` range. Anything else needs `https://`, for example behind a reverse proxy or `tailscale serve`.

### Test and build the backend

```bash
make test
make build

# Or directly:
cd backend
go test -race ./...
go build ./cmd/server
```

### Regenerate protobufs

```bash
make protos
# equivalent to:
./compile_protos.sh
```

### Configuration

Copy `.env.sample` to `.env` and adjust as needed.

| Variable | Default | Description |
|---|---|---|
| `PORT` | `8080` | HTTP listen port |
| `FUENTE_API_TOKEN` | — | **Required.** Bearer token for the data routes, at least 16 characters. Generate with `openssl rand -hex 32`. |
| `FUENTE_PUBLIC_URL` | — | Server address the iPhone uses, for `fuente setup-qr` when `--url` isn't given |
| `FUENTE_AUTH_DISABLED` | `false` | Set to `true` to run without a token (local development only) |
| `DATABASE_URL` | — | PostgreSQL connection string (e.g. `postgres://user:password@host:5432/fuente?sslmode=disable`). Omit to use SQLite. |
| `DATABASE_PATH` | auto | SQLite file path (default: `/data/fuente.db` if `/data` is writable; otherwise the OS cache dir or `$TMPDIR/fuente/fuente.db`; ignored when `DATABASE_URL` is set) |
| `LOG_FORMAT` | `json` | `json` or `text` |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, or `error` |
| `TELEMETRY_ENABLED` | `false` | Opt in to anonymous telemetry |
| `TELEMETRY_ENDPOINT` | `https://telemetry-worker.amalgamated-tools.workers.dev` | Override the telemetry collection endpoint (only used when `TELEMETRY_ENABLED=true`) |

## Docker deployment

```bash
# Both setups require a token (the Postgres file is an overlay on docker-compose.yml, which passes it through)
export FUENTE_API_TOKEN=$(openssl rand -hex 32)
echo "$FUENTE_API_TOKEN"   # copy this into the iOS app's Settings, and keep it (for example in .env)

# SQLite (data stored in the fuente-data Docker volume)
docker compose up -d

# PostgreSQL (add the postgres service overlay)
POSTGRES_PASSWORD=secret docker compose -f docker-compose.yml -f docker-compose.postgres.yml up -d

# Show a QR code that sets up the iOS app. Use the host machine's address,
# not the container's. --url can be left out if FUENTE_PUBLIC_URL is set.
docker compose exec fuente ./fuente setup-qr --url http://192.168.1.10:8080
```

## Sample data

Sample Apple Health export fixtures live under `testfile/`, including:

- `mock_export.zip`
- `apple_health_export/export.xml`

You can use them to exercise the ZIP import endpoint during local development.

# Fuente Architecture

## System Overview
The Fuente system is a health data pipeline that connects an iOS client with a Go backend service. The architecture consists of:

1. **iOS Client** - SwiftUI application that reads HealthKit data and serializes it to Protobuf
2. **Go Backend** - HTTP server that accepts protobuf streams or ZIP file uploads and stores data in a database
3. **Shared Schema** - Protocol buffers defining the health data format across platforms

## Component Breakdown

### Backend Server (Go)
- **Entry Point**: `backend/cmd/server/main.go`
- **Core Components**:
  - Server routing and middleware
  - API handlers for health data ingestion
  - Database connection and migration management
  - OpenTelemetry logging and tracing
- **Key Endpoints**:
  - `/api/health` - Health check endpoint
  - `/api/v1/tracks/stream` - Accepts raw protobuf payloads
  - `/api/v1/tracks/ingest` - Accepts ZIP file uploads containing health data

### iOS Client (Swift)
- **Entry Point**: `ios/Fuente/Fuente/FuenteApp.swift`
- **Key Components**:
  - `Views/ContentView.swift` - Main UI interface
  - `Services/HealthKitService.swift` - Handles HealthKit authorization and data fetching
  - Protobuf integration for data serialization

### Data Schema
- Defined in `proto/health.proto`
- Contains:
  - `HealthRecord` - Individual health data sample
  - `HealthExportPayload` - Batch of health records
  - `SourceRevision` - App source and version information
  - `Device` - Hardware metadata
  - `Workout` - Workout aggregate statistics
  - `WorkoutEvent` - Workout event details

## Technology Stack
- **Backend**: Go 1.26+, HTTP server, SQL database (SQLite/PostgreSQL)
- **Frontend**: Swift 5+, SwiftUI, HealthKit framework
- **Serialization**: Protocol Buffers (cross-platform)
- **Observability**: OpenTelemetry for logging and tracing
- **Testing**: Automated unit and integration tests

## Data Flow
1. iOS app reads HealthKit samples
2. Data is serialized into Protobuf `HealthRecord` messages
3. App sends data via HTTP POST to `/api/v1/tracks/stream` or `/api/v1/tracks/ingest`
4. Backend validates and stores data in database
5. Database schema ensures consistency and enables analytics
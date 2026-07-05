# Fuente Architecture

## System Components
The Fuente system comprises three main components:

1. **iOS Application**
- SwiftUI-based app that interfaces with Apple HealthKit
- Reads health data samples and serializes them into Protocol Buffers
- Located in `ios/Fuente/`

2. **Go Backend API**
- HTTP server handling health data ingestion
- Accepts streamed protobuf payloads or Apple Health ZIP exports
- Persists data to SQL databases (SQLite or PostgreSQL)
- Contains API endpoints `/api/health`, `/api/v1/tracks/stream`, and `/api/v1/tracks/ingest`

3. **Shared Infrastructure**
- Protocol buffer definitions in `proto/health.proto`
- Cross-platform schema management
- OpenTelemetry for distributed tracing and logging

## Data Flow
```mermaid
graph TD
A[HealthKit data] --> B{Processing}
B --> C[Protobuf serialization]
C --> D{iOS app to backend route}
D --> E[Go backend ingestion]
E --> F[Database storage]
```
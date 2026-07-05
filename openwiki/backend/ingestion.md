# Fuente Ingestion System

## Overview
The ingestion system handles health data from iOS HealthKit via two primary methods:

1. **Streaming Protobuf payloads** (`POST /api/v1/tracks/stream`)
2. **ZIP file uploads** (`POST /api/v1/tracks/ingest`)

This documentation covers the ZIP file processing workflow, which is designed for bulk imports from Apple Health exports.

## ZIP File Processing Workflow

1. **Upload Reception**:
   - User selects "Export to Apple Health" in the iOS app
   - The app packages HealthKit data into a ZIP file with `export.xml` manifest
   - File is sent via `multipart/form-data` to `/api/v1/tracks/ingest`

2. **Binary Parsing**:
   - The backend streams the ZIP archive without full memory loading
   - Uses `archive/zip` package to process the stream

3. **XML Manifest Extraction**:
   - Locates `export.xml` inside the ZIP archive
   - Parses XML records directly from disk

4. **Record Streaming**:
   - Converts XML records to Protobuf `HealthRecord` messages
   - Streams records to database storage

## Key Components

### `backend/internal/ingest/zip_parser.go`
- Handles multipart file streaming
- Implements memory-efficient XML parsing
- Validates file structure and content
- Maintains file size awareness for proper streaming

### XML Schema
- Matches Apple's `export.xml` structure
- Defines `XMLRecord` type with:
  - Health data type (`Steps`, `HeartRate`, etc.)
  - Numerical value
  - Unit of measurement
  - Timestamps

### Memory Efficiency
- Uses streaming rather than in-memory loading
- Parses one record at a time
- Ensures clean file closure after processing

## Error Handling
- Validates ZIP structure on receipt
- Checks for required `export.xml` manifest
- Gracefully handles malformed XML records
- Logs detailed errors for auditing
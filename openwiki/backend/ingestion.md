# Fuente Ingestion System

## Overview
The ingestion system handles health data from iOS HealthKit via two primary methods:

1. **Streaming Protobuf payloads** (`POST /api/v1/tracks/stream`)
2. **ZIP file uploads** (`POST /api/v1/tracks/ingest`)

This documentation covers the ZIP file processing workflow, which is designed for bulk imports from Apple Health exports.

## ZIP File Processing Workflow

1. **Upload Reception**:
   - User exports data from Apple Health as a ZIP archive containing `export.xml`
   - An external client uploads that ZIP via `multipart/form-data` to `/api/v1/tracks/ingest`
   - The iOS app's in-app export path sends protobuf payloads to `/api/v1/tracks/stream` instead

2. **Binary Parsing**:
   - The backend parses the uploaded ZIP using a seekable multipart file handle
   - Uses Go's `archive/zip` package, which requires random access to the archive

3. **XML Manifest Extraction**:
   - Locates `export.xml` inside the ZIP archive
   - Parses XML records directly from disk

4. **Record Parsing**:
   - Stream-decodes `<Record>` XML elements into `XMLRecord` structs
   - Logs parsed records for debugging
   - Does not currently convert to Protobuf or persist to database (storage call is commented out)

## Key Components

### `backend/internal/ingest/zip_parser.go`
- Opens the multipart file and creates a `zip.NewReader` for random-access parsing
- Implements memory-efficient XML stream decoding via `xml.NewDecoder`
- Validates ZIP structure and locates `export.xml`

### `backend/internal/server/zip.go`
- HTTP handler for `/api/v1/tracks/ingest`
- Handles multipart form parsing and extracts the uploaded file
- Delegates ZIP processing to `ingest.ProcessHealthZip`

### XML Schema
- Matches Apple's `export.xml` structure
- Defines `XMLRecord` type with:
  - Health data type (`Steps`, `HeartRate`, etc.)
  - Numerical value
  - Unit of measurement
  - Timestamps

### Current ZIP Processing Behavior
- Parses records from the uploaded ZIP's `export.xml`
- Validates ZIP/XML structure and reports parsing errors
- Does not currently persist parsed XML records to database storage

## Error Handling
- Validates ZIP structure on receipt
- Checks for required `export.xml` manifest
- Gracefully handles malformed XML records
- Logs detailed errors for auditing
package server

import (
	"archive/zip"
	"bytes"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/textproto"
	"testing"
)

func drainBody(t *testing.T, rr *httptest.ResponseRecorder) string {
	t.Helper()
	b, err := io.ReadAll(rr.Body)
	if err != nil {
		t.Fatalf("failed to read response body: %v", err)
	}
	return string(b)
}

const sampleExportXML = `<?xml version="1.0" encoding="UTF-8"?>
<HealthData>
  <Record type="HKQuantityTypeIdentifierHeartRate" value="72" unit="count/min" startDate="2024-01-01 10:00:00 -0800"/>
</HealthData>`

// buildZipUpload returns a multipart request body (and its content type)
// containing a zip archive with export.xml, using the supplied part
// Content-Type header for the file field.
func buildZipUpload(t *testing.T, fileContentType string) (*bytes.Buffer, string) {
	t.Helper()

	var zipBuf bytes.Buffer
	zw := zip.NewWriter(&zipBuf)
	f, err := zw.Create("apple_health_export/export.xml")
	if err != nil {
		t.Fatalf("failed to create zip entry: %v", err)
	}
	if _, err := f.Write([]byte(sampleExportXML)); err != nil {
		t.Fatalf("failed to write zip entry: %v", err)
	}
	if err := zw.Close(); err != nil {
		t.Fatalf("failed to close zip writer: %v", err)
	}

	var formBuf bytes.Buffer
	mw := multipart.NewWriter(&formBuf)
	part := make(textproto.MIMEHeader)
	part.Set("Content-Disposition", `form-data; name="file"; filename="export.zip"`)
	part.Set("Content-Type", fileContentType)
	fw, err := mw.CreatePart(part)
	if err != nil {
		t.Fatalf("failed to create multipart part: %v", err)
	}
	if _, err := fw.Write(zipBuf.Bytes()); err != nil {
		t.Fatalf("failed to write multipart body: %v", err)
	}
	if err := mw.Close(); err != nil {
		t.Fatalf("failed to close multipart writer: %v", err)
	}

	return &formBuf, mw.FormDataContentType()
}

func TestHandleZipImport_RejectsNonPost(t *testing.T) {
	h := NewHealthHandler(nil)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/tracks/ingest", nil)
	rr := httptest.NewRecorder()

	h.HandleZipImport(rr, req)

	if rr.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected status %d, got %d", http.StatusMethodNotAllowed, rr.Code)
	}
}

func TestHandleZipImport_MissingFile(t *testing.T) {
	var formBuf bytes.Buffer
	mw := multipart.NewWriter(&formBuf)
	if err := mw.WriteField("notfile", "value"); err != nil {
		t.Fatalf("failed to write field: %v", err)
	}
	if err := mw.Close(); err != nil {
		t.Fatalf("failed to close writer: %v", err)
	}

	h := NewHealthHandler(nil)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/ingest", &formBuf)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	rr := httptest.NewRecorder()

	h.HandleZipImport(rr, req)

	if rr.Code != http.StatusBadRequest {
		t.Fatalf("expected status %d, got %d", http.StatusBadRequest, rr.Code)
	}
}

func TestHandleZipImport_InvalidContentType(t *testing.T) {
	body, contentType := buildZipUpload(t, "text/plain")

	h := NewHealthHandler(nil)
	req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/ingest", body)
	req.Header.Set("Content-Type", contentType)
	rr := httptest.NewRecorder()

	h.HandleZipImport(rr, req)

	if rr.Code != http.StatusBadRequest {
		t.Fatalf("expected status %d, got %d", http.StatusBadRequest, rr.Code)
	}
}

func TestHandleZipImport_ValidZip(t *testing.T) {
	// "application/octet-stream" is explicitly allowed so iOS Shortcuts pass.
	for _, ct := range []string{"application/zip", "application/x-zip-compressed", "application/octet-stream"} {
		t.Run(ct, func(t *testing.T) {
			body, contentType := buildZipUpload(t, ct)

			h := NewHealthHandler(nil)
			req := httptest.NewRequest(http.MethodPost, "/api/v1/tracks/ingest", body)
			req.Header.Set("Content-Type", contentType)
			rr := httptest.NewRecorder()

			h.HandleZipImport(rr, req)

			if rr.Code != http.StatusOK {
				t.Fatalf("expected status %d, got %d (body: %s)", http.StatusOK, rr.Code, drainBody(t, rr))
			}
		})
	}
}

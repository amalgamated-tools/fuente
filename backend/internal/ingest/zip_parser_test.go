package ingest

import (
	"archive/zip"
	"bytes"
	"context"
	"mime/multipart"
	"net/textproto"
	"testing"
)

// zipFileHeader builds an in-memory zip archive containing the provided
// entries and returns a *multipart.FileHeader pointing at it, mirroring what
// the HTTP layer hands to ProcessHealthZip.
func zipFileHeader(t *testing.T, entries map[string]string) *multipart.FileHeader {
	t.Helper()

	// Build the zip archive bytes.
	var zipBuf bytes.Buffer
	zw := zip.NewWriter(&zipBuf)
	for name, content := range entries {
		f, err := zw.Create(name)
		if err != nil {
			t.Fatalf("failed to create zip entry %q: %v", name, err)
		}
		if _, err := f.Write([]byte(content)); err != nil {
			t.Fatalf("failed to write zip entry %q: %v", name, err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatalf("failed to close zip writer: %v", err)
	}

	// Wrap the zip bytes in a multipart form so we can obtain a real
	// *multipart.FileHeader (which is what ProcessHealthZip consumes).
	var formBuf bytes.Buffer
	mw := multipart.NewWriter(&formBuf)
	part := make(textproto.MIMEHeader)
	part.Set("Content-Disposition", `form-data; name="file"; filename="export.zip"`)
	part.Set("Content-Type", "application/zip")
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

	reader := multipart.NewReader(&formBuf, mw.Boundary())
	form, err := reader.ReadForm(int64(1) << 20)
	if err != nil {
		t.Fatalf("failed to read multipart form: %v", err)
	}
	t.Cleanup(func() { _ = form.RemoveAll() })

	files := form.File["file"]
	if len(files) == 0 {
		t.Fatal("no file found in multipart form")
	}
	return files[0]
}

const sampleExportXML = `<?xml version="1.0" encoding="UTF-8"?>
<HealthData>
  <Record type="HKQuantityTypeIdentifierHeartRate" value="72" unit="count/min" startDate="2024-01-01 10:00:00 -0800"/>
  <Record type="HKQuantityTypeIdentifierStepCount" value="1500" unit="count" startDate="2024-01-01 11:00:00 -0800"/>
</HealthData>`

func TestProcessHealthZip_ExportAtRoot(t *testing.T) {
	fh := zipFileHeader(t, map[string]string{"export.xml": sampleExportXML})
	if err := ProcessHealthZip(context.Background(), fh); err != nil {
		t.Fatalf("ProcessHealthZip returned error: %v", err)
	}
}

func TestProcessHealthZip_ExportInAppleDir(t *testing.T) {
	fh := zipFileHeader(t, map[string]string{
		"apple_health_export/export.xml": sampleExportXML,
		"apple_health_export/other.txt":  "ignore me",
	})
	if err := ProcessHealthZip(context.Background(), fh); err != nil {
		t.Fatalf("ProcessHealthZip returned error: %v", err)
	}
}

func TestProcessHealthZip_MissingExport(t *testing.T) {
	fh := zipFileHeader(t, map[string]string{"readme.txt": "no export here"})
	err := ProcessHealthZip(context.Background(), fh)
	if err == nil {
		t.Fatal("expected an error when export.xml is missing, got nil")
	}
}

func TestProcessHealthZip_InvalidZip(t *testing.T) {
	// Build a multipart file header whose contents are not a valid zip.
	var formBuf bytes.Buffer
	mw := multipart.NewWriter(&formBuf)
	fw, err := mw.CreateFormFile("file", "export.zip")
	if err != nil {
		t.Fatalf("failed to create form file: %v", err)
	}
	if _, err := fw.Write([]byte("this is not a zip archive")); err != nil {
		t.Fatalf("failed to write body: %v", err)
	}
	if err := mw.Close(); err != nil {
		t.Fatalf("failed to close writer: %v", err)
	}

	reader := multipart.NewReader(&formBuf, mw.Boundary())
	form, err := reader.ReadForm(int64(1) << 20)
	if err != nil {
		t.Fatalf("failed to read form: %v", err)
	}
	t.Cleanup(func() { _ = form.RemoveAll() })

	files := form.File["file"]
	if len(files) == 0 {
		t.Fatal("expected multipart form to contain a 'file' field")
	}
	if err := ProcessHealthZip(context.Background(), files[0]); err == nil {
		t.Fatal("expected an error for an invalid zip archive, got nil")
	}
}

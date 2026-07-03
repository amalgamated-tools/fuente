package ingest

import (
	"archive/zip"
	"context"
	"encoding/xml"
	"fmt"
	"io"
	"log/slog"
	"mime/multipart"
)

// XMLRecord matches Apple's native export.xml element structure
type XMLRecord struct {
	Type      string `xml:"type,attr"`
	Value     string `xml:"value,attr"`
	Unit      string `xml:"unit,attr"`
	StartDate string `xml:"startDate,attr"`
}

func ProcessHealthZip(ctx context.Context, fileHeader *multipart.FileHeader) error {
	// 1. Open the uploaded multipart file
	slog.InfoContext(ctx, "📦 Opening zip file", slog.String("filename", fileHeader.Filename), slog.Int64("size_bytes", fileHeader.Size))
	file, err := fileHeader.Open()
	if err != nil {
		return err
	}
	defer func() {
		if err := file.Close(); err != nil {
			slog.ErrorContext(ctx, "❌ Failed to close zip file", slog.Any("error", err))
		}
	}()

	// 2. Read the zip archive directly from the stream using the file size
	slog.DebugContext(ctx, "📦 Reading zip file", slog.String("filename", fileHeader.Filename))
	zipReader, err := zip.NewReader(file, fileHeader.Size)
	if err != nil {
		return err
	}

	// 3. Find the export.xml file inside the zip archive
	slog.DebugContext(ctx, "📦 Searching for export.xml in zip file", slog.String("filename", fileHeader.Filename))
	var xmlFile io.ReadCloser
	for _, f := range zipReader.File {
		if f.Name == "apple_health_export/export.xml" || f.Name == "export.xml" {
			xmlFile, err = f.Open()
			if err != nil {
				return err
			}
			defer func() {
				if err := xmlFile.Close(); err != nil {
					slog.ErrorContext(ctx, "❌ Failed to close xml file", slog.Any("error", err))
				}
			}()
			break
		}
	}

	if xmlFile == nil {
		return fmt.Errorf("export.xml not found inside the zip archive")
	}

	// 4. Stream-parse the XML elements to keep memory allocation near zero
	decoder := xml.NewDecoder(xmlFile)
	for {
		token, err := decoder.Token()
		if err == io.EOF {
			slog.InfoContext(ctx, "✅ Finished parsing export.xml", slog.String("filename", fileHeader.Filename))
			break
		}
		if err != nil {
			slog.ErrorContext(ctx, "❌ Error while parsing export.xml", slog.String("filename", fileHeader.Filename), slog.Any("error", err))
			return err
		}
		slog.DebugContext(ctx, "🔄 Processing token in export.xml", slog.String("filename", fileHeader.Filename))

		switch se := token.(type) {
		case xml.StartElement:
			slog.DebugContext(ctx, "🔄 Processing start element in export.xml", slog.String("filename", fileHeader.Filename), slog.String("element", se.Name.Local))
			if se.Name.Local == "Record" {
				var record XMLRecord
				if err := decoder.DecodeElement(&record, &se); err != nil {
					continue
				}

				slog.DebugContext(ctx,
					"✅ Found record",
					slog.String("type", record.Type),
					slog.String("value", record.Value),
					slog.String("unit", record.Unit),
					slog.String("start_date", record.StartDate),
				)
				// 5. Send this directly to your database interface
				// storage.SaveXMLRecord(record)
			}
		}
	}

	return nil
}

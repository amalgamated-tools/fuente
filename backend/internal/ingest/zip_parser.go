package ingest

import (
	"archive/zip"
	"encoding/xml"
	"fmt"
	"io"
	"log"
	"mime/multipart"
)

// XMLRecord matches Apple's native export.xml element structure
type XMLRecord struct {
	Type      string `xml:"type,attr"`
	Value     string `xml:"value,attr"`
	Unit      string `xml:"unit,attr"`
	StartDate string `xml:"startDate,attr"`
}

func ProcessHealthZip(fileHeader *multipart.FileHeader) error {
	// 1. Open the uploaded multipart file
	log.Printf("📦 Opening zip file: %s\n", fileHeader.Filename)
	file, err := fileHeader.Open()
	if err != nil {
		return err
	}
	defer func() {
		if err := file.Close(); err != nil {
			log.Printf("❌ Failed to close file: %v\n", err)
		}
	}()

	// 2. Read the zip archive directly from the stream using the file size
	log.Printf("📦 Reading zip file: %s\n", fileHeader.Filename)
	zipReader, err := zip.NewReader(file, fileHeader.Size)
	if err != nil {
		return err
	}

	// 3. Find the export.xml file inside the zip archive
	log.Printf("📦 Searching for export.xml in zip file: %s\n", fileHeader.Filename)
	var xmlFile io.ReadCloser
	for _, f := range zipReader.File {
		if f.Name == "apple_health_export/export.xml" || f.Name == "export.xml" {
			xmlFile, err = f.Open()
			if err != nil {
				return err
			}
			defer func() {
				if err := xmlFile.Close(); err != nil {
					log.Printf("❌ Failed to close xml file: %v\n", err)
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
			log.Printf("✅ Finished parsing export.xml: %s\n", fileHeader.Filename)
			break
		}
		if err != nil {
			log.Printf("❌ Error while parsing export.xml: %s\n", fileHeader.Filename)
			return err
		}
		log.Printf("🔄 Processing token in export.xml: %s\n", fileHeader.Filename)

		switch se := token.(type) {
		case xml.StartElement:
			log.Printf("🔄 Processing start element in export.xml: %s\n", fileHeader.Filename)
			if se.Name.Local == "Record" {
				var record XMLRecord
				if err := decoder.DecodeElement(&record, &se); err != nil {
					continue
				}

				log.Printf("✅ Found record: %s\n", record.Type)
				log.Printf("✅ Record details: %s, %s, %s\n", record.Value, record.Unit, record.StartDate)
				// 5. Send this directly to your database interface
				// storage.SaveXMLRecord(record)
			}
		}
	}

	return nil
}

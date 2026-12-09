package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"log/slog"

	"github.com/uptrace/bun"
	"google.golang.org/protobuf/encoding/protojson"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/pb"
)

// ProfileType is the record type of the app's profile snapshot (birth date,
// blood type and other HealthKit characteristics).
const ProfileType = "FuenteProfile"

type HealthRecord struct {
	bun.BaseModel `bun:"table:health_records"`

	ID               int64   `bun:"id,pk,autoincrement"`
	Type             string  `bun:"type,notnull"`
	Value            float64 `bun:"value"`
	Unit             *string `bun:"unit"`
	Timestamp        *string `bun:"timestamp"`
	UUID             string  `bun:"uuid,notnull,unique"`
	StartDate        *string `bun:"start_date"`
	EndDate          *string `bun:"end_date"`
	SourceRevisionID *int64  `bun:"source_revision_id"`
	DeviceID         *int64  `bun:"device_id"`
	Metadata         string  `bun:"metadata,notnull,default:'{}'"`
	Count            *int64  `bun:"count"`
	WorkoutID        *int64  `bun:"workout_id"`
	// RecordDetail as JSON (protojson field names), for blood pressure,
	// ECGs, audiograms, State of Mind, workout routes, medication doses and
	// the profile. NULL otherwise.
	Detail *string `bun:"detail"`
}

type SourceRevision struct {
	bun.BaseModel `bun:"table:source_revisions"`

	ID                     int64  `bun:"id,pk,autoincrement"`
	Name                   string `bun:"name,notnull,default:''"`
	BundleIdentifier       string `bun:"bundle_identifier,notnull,default:''"`
	Version                string `bun:"version,notnull,default:''"`
	OperatingSystemVersion string `bun:"operating_system_version,notnull,default:''"`
}

type Device struct {
	bun.BaseModel `bun:"table:devices"`

	ID                  int64   `bun:"id,pk,autoincrement"`
	Name                *string `bun:"name"`
	Manufacturer        *string `bun:"manufacturer"`
	Model               *string `bun:"model"`
	HardwareVersion     *string `bun:"hardware_version"`
	FirmwareVersion     *string `bun:"firmware_version"`
	SoftwareVersion     *string `bun:"software_version"`
	LocalIdentifier     *string `bun:"local_identifier"`
	UDIDeviceIdentifier *string `bun:"udi_device_identifier"`
}

type Workout struct {
	bun.BaseModel `bun:"table:workouts"`

	ID                       int64   `bun:"id,pk,autoincrement"`
	ActivityType             uint64  `bun:"activity_type,notnull"`
	Duration                 float64 `bun:"duration"`
	TotalEnergyBurned        float64 `bun:"total_energy_burned"`
	TotalDistance            float64 `bun:"total_distance"`
	TotalFlightsClimbed      float64 `bun:"total_flights_climbed"`
	TotalSwimmingStrokeCount float64 `bun:"total_swimming_stroke_count"`
}

type WorkoutEvent struct {
	bun.BaseModel `bun:"table:workout_events"`

	ID        int64   `bun:"id,pk,autoincrement"`
	WorkoutID int64   `bun:"workout_id,notnull"`
	Type      int64   `bun:"type,notnull"`
	StartDate *string `bun:"start_date"`
	EndDate   *string `bun:"end_date"`
}

type InsertResult struct {
	Inserted int
	Skipped  int
	Deleted  int
}

// deleteChunkSize bounds the number of bind parameters in a single
// DELETE ... WHERE uuid IN (...) statement.
const deleteChunkSize = 500

type HealthStore struct {
	bunDB *bun.DB
}

func NewHealthStore(database *db.DB) *HealthStore {
	return &HealthStore{bunDB: database.Bun}
}

// InsertRecords persists records, skipping any whose uuid is already stored.
func (s *HealthStore) InsertRecords(ctx context.Context, records []*pb.HealthRecord) (*InsertResult, error) {
	return s.ApplyChanges(ctx, records, nil)
}

// ApplyChanges inserts records and removes records whose uuid appears in
// deletedUUIDs, all in a single transaction. Inserts run first, so a uuid
// present in both lists ends up deleted.
func (s *HealthStore) ApplyChanges(ctx context.Context, records []*pb.HealthRecord, deletedUUIDs []string) (*InsertResult, error) {
	if len(records) == 0 && len(deletedUUIDs) == 0 {
		return &InsertResult{}, nil
	}

	result := &InsertResult{}

	err := s.bunDB.RunInTx(ctx, &sql.TxOptions{}, func(ctx context.Context, tx bun.Tx) error {
		for _, rec := range records {
			uuid := rec.GetUuid()
			if uuid == "" {
				slog.WarnContext(ctx, "⚠️ Record missing UUID, skipping", slog.String("type", rec.GetType()))
				result.Skipped++
				continue
			}

			if err := s.insertRecord(ctx, tx, rec, result); err != nil {
				return fmt.Errorf("record %s: %w", uuid, err)
			}
		}

		for start := 0; start < len(deletedUUIDs); start += deleteChunkSize {
			end := min(start+deleteChunkSize, len(deletedUUIDs))
			n, err := s.deleteRecords(ctx, tx, deletedUUIDs[start:end])
			if err != nil {
				return fmt.Errorf("delete records: %w", err)
			}
			result.Deleted += n
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	slog.InfoContext(ctx, "✅ Records persisted",
		slog.Int("inserted", result.Inserted),
		slog.Int("skipped", result.Skipped),
		slog.Int("deleted", result.Deleted),
	)

	return result, nil
}

// deleteRecords removes health records by uuid, along with any workouts they
// own, and those workouts' events.
func (s *HealthStore) deleteRecords(ctx context.Context, tx bun.Tx, uuids []string) (int, error) {
	var workoutIDs []int64
	err := tx.NewSelect().
		TableExpr("health_records").
		Column("workout_id").
		Where("uuid IN (?)", bun.In(uuids)).
		Where("workout_id IS NOT NULL").
		Scan(ctx, &workoutIDs)
	if err != nil {
		return 0, fmt.Errorf("find workouts: %w", err)
	}

	res, err := tx.NewDelete().
		TableExpr("health_records").
		Where("uuid IN (?)", bun.In(uuids)).
		Exec(ctx)
	if err != nil {
		return 0, fmt.Errorf("delete health records: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return 0, fmt.Errorf("check rows affected: %w", err)
	}

	if len(workoutIDs) > 0 {
		// SQLite only enforces ON DELETE CASCADE when foreign_keys is on, so
		// remove events explicitly rather than relying on it.
		if _, err := tx.NewDelete().
			TableExpr("workout_events").
			Where("workout_id IN (?)", bun.In(workoutIDs)).
			Exec(ctx); err != nil {
			return 0, fmt.Errorf("delete workout events: %w", err)
		}
		if _, err := tx.NewDelete().
			TableExpr("workouts").
			Where("id IN (?)", bun.In(workoutIDs)).
			Exec(ctx); err != nil {
			return 0, fmt.Errorf("delete workouts: %w", err)
		}
	}

	return int(n), nil
}

func (s *HealthStore) insertRecord(ctx context.Context, tx bun.Tx, rec *pb.HealthRecord, result *InsertResult) error {
	sourceRevisionID, err := s.upsertSourceRevision(ctx, tx, rec.GetSourceRevision())
	if err != nil {
		return fmt.Errorf("upsert source revision: %w", err)
	}

	deviceID, err := s.upsertDevice(ctx, tx, rec.GetDevice())
	if err != nil {
		return fmt.Errorf("upsert device: %w", err)
	}

	row := s.buildHealthRecord(rec, sourceRevisionID, deviceID, nil)

	// Dedupe strictly on uuid; other constraint violations must still error
	// and roll back rather than being silently skipped. A duplicate is
	// updated in one atomic statement in two cases: the profile, a snapshot
	// under a fixed uuid that each newer upload replaces; and a row stored
	// without detail, by a server from before detail existed, so a replayed
	// sample fills it in.
	res, err := tx.NewInsert().
		Model(&row).
		On("CONFLICT (uuid) DO UPDATE").
		Set("detail = EXCLUDED.detail").
		Set("timestamp = EXCLUDED.timestamp").
		Set("start_date = EXCLUDED.start_date").
		Set("end_date = EXCLUDED.end_date").
		Where("EXCLUDED.type = ? OR (?TableAlias.detail IS NULL AND EXCLUDED.detail IS NOT NULL)", ProfileType).
		Exec(ctx)
	if err != nil {
		return fmt.Errorf("insert health record: %w", err)
	}

	rows, err := res.RowsAffected()
	if err != nil {
		return fmt.Errorf("check rows affected: %w", err)
	}
	if rows == 0 {
		result.Skipped++
		return nil
	}

	if rec.GetWorkout() != nil {
		workoutID, err := s.insertWorkout(ctx, tx, rec.GetWorkout())
		if err != nil {
			return fmt.Errorf("insert workout: %w", err)
		}
		if workoutID != nil {
			_, err = tx.NewUpdate().
				TableExpr("health_records").
				Where("uuid = ?", rec.GetUuid()).
				Set("workout_id = ?", *workoutID).
				Exec(ctx)
			if err != nil {
				return fmt.Errorf("update workout FK: %w", err)
			}
		}
	}

	result.Inserted++
	return nil
}

func (s *HealthStore) buildHealthRecord(rec *pb.HealthRecord, sourceRevisionID, deviceID, workoutID *int64) HealthRecord {
	row := HealthRecord{
		Type:             rec.GetType(),
		Value:            rec.GetValue(),
		UUID:             rec.GetUuid(),
		SourceRevisionID: sourceRevisionID,
		DeviceID:         deviceID,
		WorkoutID:        workoutID,
		Metadata:         "{}",
	}

	if u := rec.GetUnit(); u != "" {
		row.Unit = &u
	}
	if ts := rec.GetTimestamp(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05.999999999Z")
		row.Timestamp = &v
	}
	if ts := rec.GetStartDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05.999999999Z")
		row.StartDate = &v
	}
	if ts := rec.GetEndDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05.999999999Z")
		row.EndDate = &v
	}
	if m := rec.GetMetadata(); len(m) > 0 {
		b, err := json.Marshal(m)
		if err == nil {
			row.Metadata = string(b)
		}
	}
	if c := rec.GetCount(); c != 0 {
		row.Count = &c
	}
	if d := rec.GetDetail(); d.GetKind() != nil {
		b, err := protojson.Marshal(d)
		if err == nil {
			v := string(b)
			row.Detail = &v
		}
	}

	return row
}

func (s *HealthStore) upsertSourceRevision(ctx context.Context, tx bun.Tx, src *pb.SourceRevision) (*int64, error) {
	if src == nil {
		return nil, nil
	}

	row := SourceRevision{
		Name:                   src.GetName(),
		BundleIdentifier:       src.GetBundleIdentifier(),
		Version:                src.GetVersion(),
		OperatingSystemVersion: src.GetOperatingSystemVersion(),
	}

	_, err := tx.NewInsert().
		Model(&row).
		On("CONFLICT (name, bundle_identifier, version, operating_system_version) DO UPDATE").
		Set("name = EXCLUDED.name").
		Returning("id").
		Exec(ctx)
	if err != nil {
		return nil, err
	}

	return &row.ID, nil
}

func (s *HealthStore) upsertDevice(ctx context.Context, tx bun.Tx, dev *pb.Device) (*int64, error) {
	if dev == nil {
		return nil, nil
	}

	name := dev.GetName()
	manufacturer := dev.GetManufacturer()
	model := dev.GetModel()
	hwVer := dev.GetHardwareVersion()
	fwVer := dev.GetFirmwareVersion()
	swVer := dev.GetSoftwareVersion()
	localID := dev.GetLocalIdentifier()
	udiID := dev.GetUdiDeviceIdentifier()

	row := Device{
		Name:                strPtr(name),
		Manufacturer:        strPtr(manufacturer),
		Model:               strPtr(model),
		HardwareVersion:     strPtr(hwVer),
		FirmwareVersion:     strPtr(fwVer),
		SoftwareVersion:     strPtr(swVer),
		LocalIdentifier:     strPtr(localID),
		UDIDeviceIdentifier: strPtr(udiID),
	}

	_, err := tx.NewInsert().
		Model(&row).
		On("CONFLICT (name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier) DO UPDATE").
		Set("name = EXCLUDED.name").
		Returning("id").
		Exec(ctx)
	if err != nil {
		return nil, err
	}

	return &row.ID, nil
}

func (s *HealthStore) insertWorkout(ctx context.Context, tx bun.Tx, w *pb.Workout) (*int64, error) {
	if w == nil {
		return nil, nil
	}

	row := Workout{
		ActivityType:             w.GetActivityType(),
		Duration:                 w.GetDuration(),
		TotalEnergyBurned:        w.GetTotalEnergyBurned(),
		TotalDistance:            w.GetTotalDistance(),
		TotalFlightsClimbed:      w.GetTotalFlightsClimbed(),
		TotalSwimmingStrokeCount: w.GetTotalSwimmingStrokeCount(),
	}

	_, err := tx.NewInsert().
		Model(&row).
		Returning("id").
		Exec(ctx)
	if err != nil {
		return nil, err
	}

	for _, ev := range w.GetEvents() {
		if err := s.insertWorkoutEvent(ctx, tx, row.ID, ev); err != nil {
			return nil, err
		}
	}

	return &row.ID, nil
}

func (s *HealthStore) insertWorkoutEvent(ctx context.Context, tx bun.Tx, workoutID int64, ev *pb.WorkoutEvent) error {
	row := WorkoutEvent{
		WorkoutID: workoutID,
		Type:      ev.GetType(),
	}
	if ts := ev.GetStartDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05.999999999Z")
		row.StartDate = &v
	}
	if ts := ev.GetEndDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05.999999999Z")
		row.EndDate = &v
	}

	_, err := tx.NewInsert().Model(&row).Exec(ctx)
	return err
}

func strPtr(s string) *string {
	return &s
}

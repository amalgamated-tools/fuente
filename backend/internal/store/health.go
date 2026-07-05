package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"log/slog"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/pb"
)

type InsertResult struct {
	Inserted int
	Skipped  int
}

type HealthStore struct {
	db *db.DB
}

func NewHealthStore(database *db.DB) *HealthStore {
	return &HealthStore{db: database}
}

func (s *HealthStore) InsertRecords(ctx context.Context, records []*pb.HealthRecord) (*InsertResult, error) {
	if len(records) == 0 {
		return &InsertResult{}, nil
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, fmt.Errorf("begin transaction: %w", err)
	}
	defer tx.Rollback()

	result := &InsertResult{}

	existsQuery := "SELECT 1 FROM health_records WHERE uuid = ? LIMIT 1"
	if s.db.Dialect == db.DialectPostgres {
		existsQuery = "SELECT 1 FROM health_records WHERE uuid = $1 LIMIT 1"
	}

	for _, rec := range records {
		uuid := rec.GetUuid()
		if uuid == "" {
			continue
		}

		var exists int
		err := tx.QueryRowContext(ctx, existsQuery, uuid).Scan(&exists)
		if err == nil {
			result.Skipped++
			continue
		}
		if err != sql.ErrNoRows {
			return nil, fmt.Errorf("check existing health record: %w", err)
		}

		sourceRevisionID, err := s.upsertSourceRevision(ctx, tx, rec.GetSourceRevision())
		if err != nil {
			return nil, fmt.Errorf("upsert source revision: %w", err)
		}

		deviceID, err := s.insertDevice(ctx, tx, rec.GetDevice())
		if err != nil {
			return nil, fmt.Errorf("insert device: %w", err)
		}

		workoutID, err := s.insertWorkout(ctx, tx, rec.GetWorkout())
		if err != nil {
			return nil, fmt.Errorf("insert workout: %w", err)
		}

		inserted, err := s.insertHealthRecord(ctx, tx, rec, sourceRevisionID, deviceID, workoutID)
		if err != nil {
			return nil, fmt.Errorf("insert health record: %w", err)
		}

		if inserted {
			result.Inserted++
		} else {
			result.Skipped++
		}
	}

	if err := tx.Commit(); err != nil {
		return nil, fmt.Errorf("commit transaction: %w", err)
	}

	slog.InfoContext(ctx, "Records persisted",
		slog.Int("inserted", result.Inserted),
		slog.Int("skipped_duplicates", result.Skipped),
	)

	return result, nil
}

func (s *HealthStore) insertHealthRecord(ctx context.Context, tx *sql.Tx, rec *pb.HealthRecord, sourceRevisionID, deviceID, workoutID *int64) (bool, error) {
	var timestamp, startDate, endDate *string
	if ts := rec.GetTimestamp(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05Z")
		timestamp = &v
	}
	if ts := rec.GetStartDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05Z")
		startDate = &v
	}
	if ts := rec.GetEndDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05Z")
		endDate = &v
	}

	metadata := "{}"
	if m := rec.GetMetadata(); len(m) > 0 {
		b, err := json.Marshal(m)
		if err != nil {
			return false, fmt.Errorf("marshal metadata: %w", err)
		}
		metadata = string(b)
	}

	var count *int64
	if c := rec.GetCount(); c != 0 {
		count = &c
	}

	var query string
	switch s.db.Dialect {
	case db.DialectSQLite:
		query = `INSERT OR IGNORE INTO health_records
			(type, value, unit, timestamp, uuid, start_date, end_date, source_revision_id, device_id, metadata, count, workout_id)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
	case db.DialectPostgres:
		query = `INSERT INTO health_records
			(type, value, unit, timestamp, uuid, start_date, end_date, source_revision_id, device_id, metadata, count, workout_id)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)
			ON CONFLICT (uuid) DO NOTHING`
	}

	res, err := tx.ExecContext(ctx, query,
		rec.GetType(), rec.GetValue(), rec.GetUnit(),
		timestamp, rec.GetUuid(), startDate, endDate,
		sourceRevisionID, deviceID, metadata, count, workoutID,
	)
	if err != nil {
		return false, err
	}

	rows, _ := res.RowsAffected()
	return rows > 0, nil
}

func (s *HealthStore) upsertSourceRevision(ctx context.Context, tx *sql.Tx, src *pb.SourceRevision) (*int64, error) {
	if src == nil {
		return nil, nil
	}

	var id int64
	var query string

	switch s.db.Dialect {
	case db.DialectSQLite:
		query = `INSERT INTO source_revisions (name, bundle_identifier, version, operating_system_version)
			VALUES (?, ?, ?, ?)
			ON CONFLICT (name, bundle_identifier, version, operating_system_version) DO UPDATE SET name = name
			RETURNING id`
		err := tx.QueryRowContext(ctx, query,
			src.GetName(), src.GetBundleIdentifier(), src.GetVersion(), src.GetOperatingSystemVersion(),
		).Scan(&id)
		if err != nil {
			return nil, err
		}
	case db.DialectPostgres:
		query = `INSERT INTO source_revisions (name, bundle_identifier, version, operating_system_version)
			VALUES ($1, $2, $3, $4)
			ON CONFLICT (name, bundle_identifier, version, operating_system_version) DO UPDATE SET name = source_revisions.name
			RETURNING id`
		err := tx.QueryRowContext(ctx, query,
			src.GetName(), src.GetBundleIdentifier(), src.GetVersion(), src.GetOperatingSystemVersion(),
		).Scan(&id)
		if err != nil {
			return nil, err
		}
	}

	return &id, nil
}

func (s *HealthStore) insertDevice(ctx context.Context, tx *sql.Tx, dev *pb.Device) (*int64, error) {
	if dev == nil {
		return nil, nil
	}

	var id int64
	var query string

	switch s.db.Dialect {
	case db.DialectSQLite:
		query = `INSERT INTO devices (name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?)
			RETURNING id`
	case db.DialectPostgres:
		query = `INSERT INTO devices (name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
			RETURNING id`
	}

	err := tx.QueryRowContext(ctx, query,
		dev.GetName(), dev.GetManufacturer(), dev.GetModel(),
		dev.GetHardwareVersion(), dev.GetFirmwareVersion(), dev.GetSoftwareVersion(),
		dev.GetLocalIdentifier(), dev.GetUdiDeviceIdentifier(),
	).Scan(&id)
	if err != nil {
		return nil, err
	}

	return &id, nil
}

func (s *HealthStore) insertWorkout(ctx context.Context, tx *sql.Tx, w *pb.Workout) (*int64, error) {
	if w == nil {
		return nil, nil
	}

	var id int64
	var query string

	switch s.db.Dialect {
	case db.DialectSQLite:
		query = `INSERT INTO workouts (activity_type, duration, total_energy_burned, total_distance, total_flights_climbed, total_swimming_stroke_count)
			VALUES (?, ?, ?, ?, ?, ?)
			RETURNING id`
	case db.DialectPostgres:
		query = `INSERT INTO workouts (activity_type, duration, total_energy_burned, total_distance, total_flights_climbed, total_swimming_stroke_count)
			VALUES ($1, $2, $3, $4, $5, $6)
			RETURNING id`
	}

	err := tx.QueryRowContext(ctx, query,
		w.GetActivityType(), w.GetDuration(), w.GetTotalEnergyBurned(),
		w.GetTotalDistance(), w.GetTotalFlightsClimbed(), w.GetTotalSwimmingStrokeCount(),
	).Scan(&id)
	if err != nil {
		return nil, err
	}

	for _, ev := range w.GetEvents() {
		if err := s.insertWorkoutEvent(ctx, tx, id, ev); err != nil {
			return nil, err
		}
	}

	return &id, nil
}

func (s *HealthStore) insertWorkoutEvent(ctx context.Context, tx *sql.Tx, workoutID int64, ev *pb.WorkoutEvent) error {
	var startDate, endDate *string
	if ts := ev.GetStartDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05Z")
		startDate = &v
	}
	if ts := ev.GetEndDate(); ts != nil {
		v := ts.AsTime().UTC().Format("2006-01-02T15:04:05Z")
		endDate = &v
	}

	var query string
	switch s.db.Dialect {
	case db.DialectSQLite:
		query = `INSERT INTO workout_events (workout_id, type, start_date, end_date) VALUES (?, ?, ?, ?)`
	case db.DialectPostgres:
		query = `INSERT INTO workout_events (workout_id, type, start_date, end_date) VALUES ($1, $2, $3, $4)`
	}

	_, err := tx.ExecContext(ctx, query, workoutID, ev.GetType(), startDate, endDate)
	return err
}

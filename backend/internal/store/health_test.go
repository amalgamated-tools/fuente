package store

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"testing"

	_ "github.com/jackc/pgx/v5/stdlib"
	_ "modernc.org/sqlite"

	"github.com/amalgamated-tools/fuente/internal/db"
	"github.com/amalgamated-tools/fuente/internal/pb"
	timestamppb "google.golang.org/protobuf/types/known/timestamppb"
)

// testStores returns a store on in-memory SQLite and, when
// FUENTE_TEST_POSTGRES_URL is set, one on that PostgreSQL database. The
// PostgreSQL tables are emptied first, so point it at a throwaway database.
func testStores(t *testing.T) map[string]*HealthStore {
	t.Helper()
	ctx := context.Background()
	stores := map[string]*HealthStore{}

	sqlDB, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sqlDB.Close() })
	sqlDB.SetMaxOpenConns(1)
	if err := db.RunMigrations(ctx, sqlDB, db.DialectSQLite); err != nil {
		t.Fatal(err)
	}
	stores["sqlite"] = NewHealthStore(&db.DB{DB: sqlDB, Bun: db.NewBunDB(sqlDB, db.DialectSQLite), Dialect: db.DialectSQLite})

	if url := os.Getenv("FUENTE_TEST_POSTGRES_URL"); url != "" {
		pgDB, err := sql.Open("pgx", url)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { pgDB.Close() })
		if err := db.RunMigrations(ctx, pgDB, db.DialectPostgres); err != nil {
			t.Fatal(err)
		}
		if _, err := pgDB.Exec("TRUNCATE health_records, workout_events, workouts, source_revisions, devices RESTART IDENTITY CASCADE"); err != nil {
			t.Fatal(err)
		}
		stores["postgres"] = NewHealthStore(&db.DB{DB: pgDB, Bun: db.NewBunDB(pgDB, db.DialectPostgres), Dialect: db.DialectPostgres})
	}
	return stores
}

func count(t *testing.T, s *HealthStore, table string) int {
	t.Helper()
	n, err := s.bunDB.NewSelect().TableExpr(table).Count(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	return n
}

func heartRate(uuid string) *pb.HealthRecord {
	return &pb.HealthRecord{
		Uuid: uuid, Type: "HKQuantityTypeIdentifierHeartRate", Value: 60, Unit: "count/min",
		StartDate:      timestamppb.Now(),
		SourceRevision: &pb.SourceRevision{Name: "Watch", BundleIdentifier: "com.apple.health", Version: "26.0"},
		Device:         &pb.Device{Name: "Apple Watch", Model: "Watch"},
	}
}

func workout(uuid string) *pb.HealthRecord {
	return &pb.HealthRecord{
		Uuid: uuid, Type: "HKWorkoutTypeIdentifier",
		Workout: &pb.Workout{ActivityType: 37, Duration: 1800, Events: []*pb.WorkoutEvent{{Type: 1}}},
	}
}

// A batch larger than one chunk is written in full, and records that share a
// source and device reuse one row of each.
func TestApplyChanges_SpansChunks(t *testing.T) {
	for name, s := range testStores(t) {
		t.Run(name, func(t *testing.T) {
			n := 2*recordChunkSize + 37
			recs := make([]*pb.HealthRecord, 0, n)
			for i := range n {
				recs = append(recs, heartRate(fmt.Sprintf("hr-%d", i)))
			}
			res, err := s.ApplyChanges(context.Background(), recs, nil)
			if err != nil {
				t.Fatal(err)
			}
			if res.Inserted != n || res.Skipped != 0 {
				t.Fatalf("got %+v, want %d inserted", res, n)
			}
			if got := count(t, s, "health_records"); got != n {
				t.Fatalf("health_records = %d, want %d", got, n)
			}
			if got := count(t, s, "source_revisions"); got != 1 {
				t.Fatalf("source_revisions = %d, want 1", got)
			}
			if got := count(t, s, "devices"); got != 1 {
				t.Fatalf("devices = %d, want 1", got)
			}
		})
	}
}

// A uuid repeated within one batch is stored once and counted as skipped,
// as it was when records were inserted one at a time. PostgreSQL would
// reject it if both copies landed in the same INSERT.
func TestApplyChanges_DuplicateInBatch(t *testing.T) {
	for name, s := range testStores(t) {
		t.Run(name, func(t *testing.T) {
			recs := []*pb.HealthRecord{heartRate("a"), heartRate("b"), heartRate("a"), heartRate("c")}
			res, err := s.ApplyChanges(context.Background(), recs, nil)
			if err != nil {
				t.Fatal(err)
			}
			if res.Inserted != 3 || res.Skipped != 1 {
				t.Fatalf("got %+v, want 3 inserted and 1 skipped", res)
			}
			if got := count(t, s, "health_records"); got != 3 {
				t.Fatalf("health_records = %d, want 3", got)
			}
		})
	}
}

// In a chunk mixing stored and new records, only the new ones are counted,
// and only new workouts are added.
func TestApplyChanges_MixedNewAndStored(t *testing.T) {
	for name, s := range testStores(t) {
		t.Run(name, func(t *testing.T) {
			ctx := context.Background()
			if _, err := s.ApplyChanges(ctx, []*pb.HealthRecord{heartRate("a"), workout("w1")}, nil); err != nil {
				t.Fatal(err)
			}
			res, err := s.ApplyChanges(ctx, []*pb.HealthRecord{heartRate("a"), workout("w1"), heartRate("b"), workout("w2")}, nil)
			if err != nil {
				t.Fatal(err)
			}
			if res.Inserted != 2 || res.Skipped != 2 {
				t.Fatalf("got %+v, want 2 inserted and 2 skipped", res)
			}
			if got := count(t, s, "workouts"); got != 2 {
				t.Fatalf("workouts = %d, want 2", got)
			}
			if got := count(t, s, "workout_events"); got != 2 {
				t.Fatalf("workout_events = %d, want 2", got)
			}
			var linked int
			if err := s.bunDB.NewSelect().TableExpr("health_records").ColumnExpr("count(*)").
				Where("workout_id IS NOT NULL").Scan(ctx, &linked); err != nil {
				t.Fatal(err)
			}
			if linked != 2 {
				t.Fatalf("records linked to a workout = %d, want 2", linked)
			}
		})
	}
}

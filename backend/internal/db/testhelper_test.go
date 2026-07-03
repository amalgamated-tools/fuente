package db

import (
	"context"
	"database/sql"
	"testing"
)

// newTestDB creates an in-memory SQLite database with all migrations applied.
// It registers a cleanup function so the database is closed when the test ends.
func newTestDB(t *testing.T) *DB {
	t.Helper()

	sqlDB, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatalf("newTestDB: open: %v", err)
	}
	// SQLite in-memory DBs are per-connection; force a single connection so migrations persist.
	sqlDB.SetMaxOpenConns(1)
	sqlDB.SetMaxIdleConns(1)
	if err := sqlDB.Ping(); err != nil {
		_ = sqlDB.Close()
		t.Fatalf("newTestDB: ping: %v", err)
	}

	if _, err := sqlDB.Exec(`
		PRAGMA journal_mode = WAL;
		PRAGMA synchronous = NORMAL;
		PRAGMA foreign_keys = ON;
	`); err != nil {
		_ = sqlDB.Close()
		t.Fatalf("newTestDB: pragmas: %v", err)
	}

	d := &DB{DB: sqlDB, Dialect: DialectSQLite}

	if err := runMigrations(context.Background(), d); err != nil {
		_ = sqlDB.Close()
		t.Fatalf("newTestDB: migrations: %v", err)
	}

	t.Cleanup(func() { _ = sqlDB.Close() })
	return d
}

func TestNewTestDB(t *testing.T) {
	db := newTestDB(t)
	var count int
	err := db.QueryRow("SELECT COUNT(*) FROM schema_migrations").Scan(&count)
	if err != nil {
		t.Fatalf("query failed: %v", err)
	}
	if count == 0 {
		t.Error("expected migrations to be applied")
	}
}

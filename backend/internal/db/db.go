package db

import (
	"database/sql"
	"fmt"
	"time"

	"github.com/uptrace/bun"
	"github.com/uptrace/bun/dialect/pgdialect"
	"github.com/uptrace/bun/dialect/sqlitedialect"

	_ "github.com/jackc/pgx/v5/stdlib"
	_ "modernc.org/sqlite"
)

// Timestamp is a custom type that scans both string (SQLite) and time.Time
// (PostgreSQL) values and marshals to a consistent JSON string.
// Strings without timezone info are assumed to be UTC, which matches
// SQLite's datetime('now') and PostgreSQL's NOW() AT TIME ZONE 'UTC'.
type Timestamp struct {
	time.Time
}

// Layouts with explicit timezone info — parsed with time.Parse.
var tzLayouts = []string{
	time.RFC3339Nano,
	time.RFC3339,
	"2006-01-02 15:04:05.999999999-07:00",
}

// Layouts without timezone info — parsed with time.ParseInLocation as UTC.
var utcLayouts = []string{
	"2006-01-02 15:04:05.999999999",
	"2006-01-02 15:04:05",
	"2006-01-02T15:04:05",
}

// Scan implements sql.Scanner, accepting string, []byte, or time.Time.
func (t *Timestamp) Scan(value any) error {
	switch v := value.(type) {
	case time.Time:
		t.Time = v
		return nil
	case []byte:
		return t.scanString(string(v))
	case string:
		return t.scanString(v)
	case nil:
		t.Time = time.Time{}
		return nil
	default:
		return fmt.Errorf("Timestamp.Scan: unsupported type %T", value)
	}
}

func (t *Timestamp) scanString(v string) error {
	for _, layout := range tzLayouts {
		if parsed, err := time.Parse(layout, v); err == nil {
			t.Time = parsed
			return nil
		}
	}
	for _, layout := range utcLayouts {
		if parsed, err := time.ParseInLocation(layout, v, time.UTC); err == nil {
			t.Time = parsed
			return nil
		}
	}
	return fmt.Errorf("Timestamp.Scan: unable to parse %q", v)
}

// MarshalJSON outputs the timestamp as a JSON string in RFC3339 format.
func (t Timestamp) MarshalJSON() ([]byte, error) {
	if t.IsZero() {
		return []byte(`""`), nil
	}
	return []byte(`"` + t.Format(time.RFC3339Nano) + `"`), nil
}

// UnmarshalJSON parses a JSON string in RFC3339 format into a Timestamp.
func (t *Timestamp) UnmarshalJSON(data []byte) error {
	s := string(data)
	if s == `""` || s == "null" {
		t.Time = time.Time{}
		return nil
	}
	// Strip quotes
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		s = s[1 : len(s)-1]
	}
	parsed, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		parsed, err = time.Parse(time.RFC3339, s)
	}
	if err != nil {
		return fmt.Errorf("Timestamp.UnmarshalJSON: %w", err)
	}
	t.Time = parsed
	return nil
}

// Dialect identifies which database backend is in use.
type Dialect string

const (
	DialectSQLite   Dialect = "sqlite"
	DialectPostgres Dialect = "postgres"
)

// DB wraps the sql.DB connection pool with dialect awareness and a Bun instance.
type DB struct {
	*sql.DB
	Bun     *bun.DB
	Dialect Dialect
}

// NewBunDB creates a Bun wrapper around the given sql.DB for the specified dialect.
func NewBunDB(sqlDB *sql.DB, dialect Dialect) *bun.DB {
	switch dialect {
	case DialectPostgres:
		return bun.NewDB(sqlDB, pgdialect.New())
	default:
		return bun.NewDB(sqlDB, sqlitedialect.New())
	}
}

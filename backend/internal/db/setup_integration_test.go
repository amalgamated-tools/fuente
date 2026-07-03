package db

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestIsPostgresURL(t *testing.T) {
	tests := []struct {
		url  string
		want bool
	}{
		{"postgres://localhost/db", true},
		{"postgresql://localhost/db", true},
		{"sqlite:///path/to/db", false},
		{"", false},
		{"http://example.com", false},
	}

	for _, tt := range tests {
		t.Run(tt.url, func(t *testing.T) {
			if got := isPostgresURL(tt.url); got != tt.want {
				t.Errorf("isPostgresURL(%q) = %v, want %v", tt.url, got, tt.want)
			}
		})
	}
}

func TestResolveSQLitePath(t *testing.T) {
	tests := []struct {
		name        string
		envVars     map[string]string
		wantContain string
	}{
		{
			name:        "DATABASE_PATH env var takes priority",
			envVars:     map[string]string{"DATABASE_PATH": "/custom/path/my.db"},
			wantContain: "/custom/path/my.db",
		},
		{
			name:        "falls back to default path when DATABASE_PATH is unset",
			envVars:     map[string]string{"DATABASE_PATH": ""},
			wantContain: "fuente.db",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			for k, v := range tt.envVars {
				t.Setenv(k, v)
			}

			got := resolveSQLitePath()
			if tt.wantContain != "" && !contains(got, tt.wantContain) {
				t.Errorf("resolveSQLitePath() = %q, want it to contain %q", got, tt.wantContain)
			}
		})
	}
}

func TestSetupDatabase_SelectsSQLiteByDefault(t *testing.T) {
	t.Setenv("DATABASE_URL", "")

	tmpDir := t.TempDir()
	dbPath := filepath.Join(tmpDir, "test.db")
	t.Setenv("DATABASE_PATH", dbPath)

	db, err := SetupDatabase(context.Background())
	if err != nil {
		t.Fatalf("SetupDatabase(context.Background()) error: %v", err)
	}
	defer db.Close()

	if db.Dialect != DialectSQLite {
		t.Errorf("expected SQLite dialect, got %v", db.Dialect)
	}

	if _, err := os.Stat(dbPath); err != nil {
		t.Errorf("expected database file at %s, got error: %v", dbPath, err)
	}
}

func TestSetupDatabase_RunsMigrations(t *testing.T) {
	tmpDir := t.TempDir()
	dbPath := filepath.Join(tmpDir, "test.db")
	t.Setenv("DATABASE_URL", "")
	t.Setenv("DATABASE_PATH", dbPath)

	db, err := SetupDatabase(context.Background())
	if err != nil {
		t.Fatalf("SetupDatabase(context.Background()) error: %v", err)
	}
	defer db.Close()

	// Verify schema_migrations table exists and has entries
	var count int
	err = db.QueryRow("SELECT COUNT(*) FROM schema_migrations").Scan(&count)
	if err != nil {
		t.Fatalf("failed to query schema_migrations: %v", err)
	}

	if count == 0 {
		t.Error("expected migrations to be recorded in schema_migrations, got 0")
	}
}

func TestSetupDatabase_IdempotentMigrations(t *testing.T) {
	tmpDir := t.TempDir()
	dbPath := filepath.Join(tmpDir, "test.db")
	t.Setenv("DATABASE_URL", "")
	t.Setenv("DATABASE_PATH", dbPath)

	db1, err := SetupDatabase(context.Background())
	if err != nil {
		t.Fatalf("first SetupDatabase(context.Background()) error: %v", err)
	}

	var count1 int
	if err := db1.QueryRow("SELECT COUNT(*) FROM schema_migrations").Scan(&count1); err != nil {
		t.Fatalf("failed to query schema_migrations after first run: %v", err)
	}
	db1.Close()

	// Run setup again on the same database file
	db2, err := SetupDatabase(context.Background())
	if err != nil {
		t.Fatalf("second SetupDatabase(context.Background()) error: %v", err)
	}
	defer db2.Close()

	var count2 int
	if err := db2.QueryRow("SELECT COUNT(*) FROM schema_migrations").Scan(&count2); err != nil {
		t.Fatalf("failed to query schema_migrations after second run: %v", err)
	}

	if count1 != count2 {
		t.Errorf("migration count changed on re-run: %d -> %d", count1, count2)
	}
}

func contains(s, substr string) bool {
	return strings.Contains(s, substr)
}

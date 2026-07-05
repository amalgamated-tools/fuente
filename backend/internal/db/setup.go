package db

import (
	"context"
	"database/sql"
	"fmt"
	"io/fs"
	"log/slog"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"

	dbmigrations "github.com/amalgamated-tools/fuente/db"
)

func SetupDatabase(ctx context.Context) (*DB, error) {
	slog.Debug("Setting up database")

	databaseURL := os.Getenv("DATABASE_URL")
	if isPostgresURL(databaseURL) {
		return setupPostgres(ctx, databaseURL)
	}
	if databaseURL != "" {
		return nil, fmt.Errorf("unsupported DATABASE_URL scheme; expected postgres:// or postgresql://")
	}
	return setupSQLite(ctx)
}

func isPostgresURL(url string) bool {
	return strings.HasPrefix(url, "postgres://") || strings.HasPrefix(url, "postgresql://")
}

func redactDatabaseURL(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return "<unparseable>"
	}
	if u.User != nil {
		u.User = url.UserPassword("REDACTED", "REDACTED")
	}
	return u.Redacted()
}

func setupPostgres(ctx context.Context, databaseURL string) (*DB, error) {
	slog.Debug("Opening PostgreSQL database")
	sqlDB, err := sql.Open("pgx", databaseURL)
	if err != nil {
		return nil, fmt.Errorf("failed to open postgres database (%s): %w", redactDatabaseURL(databaseURL), err)
	}

	if err := sqlDB.Ping(); err != nil {
		_ = sqlDB.Close()
		return nil, fmt.Errorf("failed to ping postgres database (%s): %w", redactDatabaseURL(databaseURL), err)
	}

	slog.Debug("PostgreSQL connection established")

	d := &DB{DB: sqlDB, Dialect: DialectPostgres}
	d.Bun = NewBunDB(sqlDB, DialectPostgres)

	if err := runMigrations(ctx, d); err != nil {
		_ = sqlDB.Close()
		return nil, fmt.Errorf("failed to run migrations on postgres: %w", err)
	}

	slog.Info("PostgreSQL database setup complete")
	return d, nil
}

func setupSQLite(ctx context.Context) (*DB, error) {
	dbFilePath := resolveSQLitePath()
	tempFallback := filepath.Join(os.TempDir(), "fuente", "fuente.db")
	if dbFilePath == tempFallback {
		fuenteDir := filepath.Dir(tempFallback)
		if err := os.MkdirAll(fuenteDir, 0o755); err != nil {
			return nil, fmt.Errorf("no writable SQLite database location found (cannot create %q): %w; set DATABASE_PATH or configure DATABASE_URL for Postgres", fuenteDir, err)
		}
		if !isWritableDir(fuenteDir) {
			return nil, fmt.Errorf("no writable SQLite database location found (%q is not writable); set DATABASE_PATH or configure DATABASE_URL for Postgres", fuenteDir)
		}
	}
	slog.Debug("Using SQLite database", slog.String("path", dbFilePath))
	// Ensure parent directory exists
	dbDir := filepath.Dir(dbFilePath)
	if err := os.MkdirAll(dbDir, 0o755); err != nil {
		slog.Error("Failed to create database directory", slog.String("path", dbDir), slog.Any("error", err))
		return nil, fmt.Errorf("failed to create database directory %s: %w", dbDir, err)
	}

	// Open database with modernc.org/sqlite pure Go driver
	slog.Debug("Opening database", slog.String("path", dbFilePath))
	u := url.URL{Scheme: "file", Path: dbFilePath, RawQuery: "_busy_timeout=5000"}
	dsn := u.String()
	sqlDB, err := sql.Open("sqlite", dsn)
	if err != nil {
		slog.Error("Failed to open database", slog.String("path", dbFilePath), slog.Any("error", err))
		return nil, fmt.Errorf("failed to open database at %s: %w", dbFilePath, err)
	}

	// SQLite does not support concurrent writers; cap the pool to one connection
	// so all PRAGMAs (especially foreign_keys) apply to every query.
	sqlDB.SetMaxOpenConns(1)

	// Verify connection
	if err := sqlDB.Ping(); err != nil {
		slog.Error("Failed to ping database", slog.String("path", dbFilePath), slog.Any("error", err))
		_ = sqlDB.Close()
		return nil, fmt.Errorf("failed to ping database at %s: %w", dbFilePath, err)
	}

	slog.Debug("Database connection established", slog.String("path", dbFilePath))

	// Set PRAGMAs for better performance and integrity
	if _, err := sqlDB.Exec(`
		PRAGMA journal_mode = WAL;
		PRAGMA synchronous = NORMAL;
		PRAGMA foreign_keys = ON;
	`); err != nil {
		slog.Error("Failed to set PRAGMAs", slog.String("path", dbFilePath), slog.Any("error", err))
		_ = sqlDB.Close()
		return nil, fmt.Errorf("failed to set PRAGMAs on database at %s: %w", dbFilePath, err)
	}

	slog.Debug("PRAGMAs set successfully", slog.String("path", dbFilePath))

	d := &DB{DB: sqlDB, Dialect: DialectSQLite}
	d.Bun = NewBunDB(sqlDB, DialectSQLite)

	// Run migrations
	if err := runMigrations(ctx, d); err != nil {
		slog.Error("Failed to run migrations", slog.String("path", dbFilePath), slog.Any("error", err))
		_ = sqlDB.Close()
		return nil, fmt.Errorf("failed to run migrations on database at %s: %w", dbFilePath, err)
	}

	slog.Info("Database setup complete", slog.String("path", dbFilePath))
	return d, nil
}

// RunMigrations runs all pending database migrations on the given connection.
// It is exported so that packages outside db (e.g. handler tests) can set up
// a fully-migrated in-memory database without duplicating the schema inline.
func RunMigrations(ctx context.Context, sqlDB *sql.DB, dialect Dialect) error {
	d := &DB{DB: sqlDB, Dialect: dialect}
	return runMigrations(ctx, d)
}

// runMigrations reads and executes all SQL migration files
// Supports dbmate format with '-- migrate:up' and '-- migrate:down' markers
func runMigrations(ctx context.Context, d *DB) error {

	// Create migrations table if it doesn't exist
	if _, err := d.ExecContext(ctx, `
		CREATE TABLE IF NOT EXISTS schema_migrations (
			version TEXT PRIMARY KEY,
			applied_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
		)
	`); err != nil {
		return fmt.Errorf("failed to create schema_migrations table: %w", err)
	}

	// Select embedded migration filesystem based on dialect
	var migrationsFS fs.FS
	subdir := "migrations/sqlite"
	if d.Dialect == DialectPostgres {
		subdir = "migrations/postgres"
		migrationsFS = dbmigrations.PostgresMigrations
	} else {
		migrationsFS = dbmigrations.SQLiteMigrations
	}

	entries, err := fs.ReadDir(migrationsFS, subdir)
	if err != nil {
		return fmt.Errorf("failed to read embedded migrations for %s: %w", subdir, err)
	}

	var migrations []fs.DirEntry
	for _, entry := range entries {
		if !entry.IsDir() && strings.HasSuffix(entry.Name(), ".sql") {
			migrations = append(migrations, entry)
		}
	}

	// Sort migrations by filename (timestamp-based)
	sort.Slice(migrations, func(i, j int) bool {
		return migrations[i].Name() < migrations[j].Name()
	})

	// Determine placeholder syntax based on dialect
	placeholder := "?"
	if d.Dialect == DialectPostgres {
		placeholder = "$1"
	}

	// Execute each migration
	for _, migration := range migrations {
		filename := migration.Name()
		version := strings.TrimSuffix(filename, ".sql")

		// Check if migration has already been applied
		var applied int
		err := d.QueryRowContext(ctx, "SELECT COUNT(*) FROM schema_migrations WHERE version = "+placeholder, version).Scan(&applied)
		if err != nil {
			return fmt.Errorf("failed to check migration status: %w", err)
		}

		if applied > 0 {
			slog.Debug("Migration already applied", slog.String("version", version))
			continue
		}

		// Read migration file from embedded FS
		content, err := fs.ReadFile(migrationsFS, subdir+"/"+filename)
		if err != nil {
			return fmt.Errorf("failed to read migration file %s: %w", filename, err)
		}

		// Extract the "up" SQL from the migration file (dbmate format)
		upSQL := extractUpSQL(string(content))
		if upSQL == "" {
			return fmt.Errorf("migration %s has no '-- migrate:up' section", filename)
		}

		// Run this migration in a transaction to ensure all-or-nothing execution.
		// Re-check inside the transaction to prevent races with concurrent startup.
		tx, err := d.BeginTx(ctx, nil)
		if err != nil {
			return fmt.Errorf("failed to begin transaction for migration %s: %w", filename, err)
		}

		var alreadyApplied int
		err = tx.QueryRowContext(ctx, "SELECT COUNT(*) FROM schema_migrations WHERE version = "+placeholder, version).Scan(&alreadyApplied)
		if err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("failed to re-check migration status for %s: %w", filename, err)
		}
		if alreadyApplied > 0 {
			_ = tx.Rollback()
			slog.Debug("Migration already applied (concurrent)", slog.String("version", version))
			continue
		}

		// Execute migration - split by semicolon to handle multiple statements
		statements := splitStatements(upSQL)
		for _, stmt := range statements {
			if strings.TrimSpace(stmt) == "" {
				continue
			}

			if _, err := tx.ExecContext(ctx, stmt); err != nil {
				// Any error means the migration did not fully apply; roll back.
				if rbErr := tx.Rollback(); rbErr != nil {
					return fmt.Errorf("failed to execute migration %s: %v (rollback error: %w)", filename, err, rbErr)
				}
				return fmt.Errorf("failed to execute migration %s: %w", filename, err)
			}
		}

		// Record migration within the same transaction
		if _, err := tx.ExecContext(ctx, "INSERT INTO schema_migrations (version) VALUES ("+placeholder+")", version); err != nil {
			if rbErr := tx.Rollback(); rbErr != nil {
				return fmt.Errorf("failed to record migration %s: %v (rollback error: %w)", filename, err, rbErr)
			}
			return fmt.Errorf("failed to record migration %s: %w", filename, err)
		}

		if err := tx.Commit(); err != nil {
			return fmt.Errorf("failed to commit migration %s: %w", filename, err)
		}
		slog.Info("Migration applied", slog.String("version", version))
	}

	return nil
}

// extractUpSQL extracts the SQL between '-- migrate:up' and '-- migrate:down' markers
func extractUpSQL(content string) string {
	lines := strings.Split(content, "\n")
	var upLines []string
	inUpBlock := false

	for _, line := range lines {
		trimmed := strings.TrimSpace(line)

		if trimmed == "-- migrate:up" {
			inUpBlock = true
			continue
		}

		if trimmed == "-- migrate:down" {
			break
		}

		if inUpBlock && trimmed != "" && !strings.HasPrefix(trimmed, "--") {
			upLines = append(upLines, line)
		}
	}

	return strings.TrimSpace(strings.Join(upLines, "\n"))
}

// splitStatements splits SQL by semicolon, handling strings and inline comments properly
func splitStatements(sql string) []string {
	sql = removeInlineComments(sql)

	var statements []string
	var current strings.Builder
	inString := false
	var stringChar rune
	inTriggerBody := false
	triggerBodyDepth := 0
	sawCreateTrigger := false
	var prevWords []string
	var i int
	runes := []rune(sql)

	for i < len(runes) {
		char := runes[i]

		if !inString && (char == '\'' || char == '"') {
			inString = true
			stringChar = char
			current.WriteRune(char)
		} else if !inString && isSQLIdentifierRune(char) {
			start := i
			for i < len(runes) && isSQLIdentifierRune(runes[i]) {
				i++
			}

			word := strings.ToUpper(string(runes[start:i]))
			current.WriteString(string(runes[start:i]))

			if !inTriggerBody && word == "BEGIN" && sawCreateTrigger {
				inTriggerBody = true
				triggerBodyDepth = 1
			} else if inTriggerBody {
				switch word {
				case "BEGIN":
					triggerBodyDepth++
				case "END":
					triggerBodyDepth--
					if triggerBodyDepth == 0 {
						inTriggerBody = false
						sawCreateTrigger = false
					}
				}
			}

			prevWords = append(prevWords, word)
			if len(prevWords) >= 2 {
				last2 := prevWords[len(prevWords)-2] + " " + prevWords[len(prevWords)-1]
				if last2 == "CREATE TRIGGER" {
					sawCreateTrigger = true
				}
			}

			continue
		} else if inString && char == stringChar {
			if i+1 < len(runes) && runes[i+1] == stringChar {
				current.WriteRune(char)
				current.WriteRune(char)
				i++
			} else {
				inString = false
				current.WriteRune(char)
			}
		} else if !inString && char == ';' {
			if inTriggerBody {
				current.WriteRune(char)
			} else {
				statements = append(statements, current.String())
				current.Reset()
				prevWords = nil
				sawCreateTrigger = false
			}
		} else {
			current.WriteRune(char)
		}

		i++
	}

	if current.Len() > 0 {
		statements = append(statements, current.String())
	}

	return statements
}

func isSQLIdentifierRune(char rune) bool {
	return (char >= 'a' && char <= 'z') ||
		(char >= 'A' && char <= 'Z') ||
		(char >= '0' && char <= '9') ||
		char == '_'
}

// removeInlineComments removes SQL inline comments (-- to end of line) while preserving strings
func removeInlineComments(sql string) string {
	var result strings.Builder
	runes := []rune(sql)
	inString := false
	var stringChar rune

	for i := 0; i < len(runes); i++ {
		char := runes[i]

		// Handle string delimiters
		if !inString && (char == '\'' || char == '"') {
			inString = true
			stringChar = char
			result.WriteRune(char)
		} else if inString && char == stringChar {
			if i+1 < len(runes) && runes[i+1] == stringChar {
				// Escaped quote
				result.WriteRune(char)
				result.WriteRune(runes[i+1])
				i++
			} else {
				inString = false
				result.WriteRune(char)
			}
		} else if !inString && char == '-' && i+1 < len(runes) && runes[i+1] == '-' {
			// Found inline comment, skip until end of line (but don't skip the newline itself)
			i += 2
			for i < len(runes) && runes[i] != '\n' {
				i++
			}
			// Don't increment i here, so the newline will be written in the next iteration
			i--
		} else {
			result.WriteRune(char)
		}
	}

	return result.String()
}

// resolveSQLitePath determines the SQLite database file path.
// Priority: DATABASE_PATH env var > /data directory > user cache directory > temp dir.
func resolveSQLitePath() string {
	if p := os.Getenv("DATABASE_PATH"); p != "" {
		return p
	}

	if isWritableDir("/data") {
		return "/data/fuente.db"
	}

	cacheDir, err := os.UserCacheDir()
	if err == nil {
		cachePath := filepath.Join(cacheDir, "fuente")
		if err := os.MkdirAll(cachePath, 0o755); err == nil && isWritableDir(cachePath) {
			return filepath.Join(cachePath, "fuente.db")
		}
	}

	return filepath.Join(os.TempDir(), "fuente", "fuente.db")
}

func isWritableDir(path string) bool {
	info, err := os.Stat(path)
	if err != nil || !info.IsDir() {
		return false
	}
	f, err := os.CreateTemp(path, ".fuente-probe-*")
	if err != nil {
		return false
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return true
}

package storage

import "time"

type NormalizedMetric struct {
	UserID    string    `db:"user_id"`
	Type      string    `db:"metric_type"` // e.g., "HKQuantityTypeIdentifierHeartRate"
	Value     float64   `db:"value"`
	Unit      string    `db:"unit"`
	Timestamp time.Time `db:"timestamp"`
}

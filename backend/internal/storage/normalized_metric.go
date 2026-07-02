package storage

import "time"

type NormalizedMetric struct {
	UserID    string    `db:"user_id"`
	UUID      string    `db:"uuid"`        // HealthKit sample UUID; unique dedupe key
	Type      string    `db:"metric_type"` // e.g., "HKQuantityTypeIdentifierHeartRate"
	Value     float64   `db:"value"`
	Unit      string    `db:"unit"`
	Timestamp time.Time `db:"timestamp"`
}

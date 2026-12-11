package server

import (
	"testing"

	"github.com/amalgamated-tools/fuente/internal/pb"
)

func recs(uuids ...string) []*pb.HealthRecord {
	out := make([]*pb.HealthRecord, len(uuids))
	for i, u := range uuids {
		out[i] = &pb.HealthRecord{Uuid: u, Type: "HKQuantityTypeIdentifierHeartRate"}
	}
	return out
}

func TestBatchID(t *testing.T) {
	a := BatchID(recs("u1", "u2"), []string{"d1"})
	if len(a) != 12 {
		t.Fatalf("len = %d, want 12", len(a))
	}
	// A resend of the same batch gets the same ID, even with other fields changed.
	resend := recs("u1", "u2")
	resend[0].Value = 99
	if got := BatchID(resend, []string{"d1"}); got != a {
		t.Fatalf("resend ID %s != %s", got, a)
	}
	different := map[string]string{
		"other record":          BatchID(recs("u1", "u3"), []string{"d1"}),
		"other order":           BatchID(recs("u2", "u1"), []string{"d1"}),
		"no deletions":          BatchID(recs("u1", "u2"), nil),
		"uuid moved to deleted": BatchID(recs("u1"), []string{"u2", "d1"}),
		"joined uuids":          BatchID(recs("u1u2"), []string{"d1"}),
	}
	for name, id := range different {
		if id == a {
			t.Errorf("%s: got the same ID %s", name, id)
		}
	}
}

func TestTypeCounts(t *testing.T) {
	records := []*pb.HealthRecord{
		{Type: "HKQuantityTypeIdentifierHeartRate"},
		{Type: "HKDataTypeIdentifierElectrocardiogram"},
		{Type: "HKQuantityTypeIdentifierHeartRate"},
		{Type: "HKWorkoutTypeIdentifier"},
	}
	want := "HeartRate=2,Electrocardiogram=1,HKWorkoutTypeIdentifier=1"
	if got := typeCounts(records); got != want {
		t.Fatalf("typeCounts = %q, want %q", got, want)
	}
	if got := typeCounts(nil); got != "" {
		t.Fatalf("empty batch = %q, want empty", got)
	}
}

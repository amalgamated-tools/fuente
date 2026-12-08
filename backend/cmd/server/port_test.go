package main

import "testing"

func TestParsePort(t *testing.T) {
	valid := map[string]int{"8080": 8080, "1": 1, "65535": 65535, " 8080\n": 8080}
	for in, want := range valid {
		got, err := parsePort(in)
		if err != nil || got != want {
			t.Errorf("parsePort(%q) = %d, %v; want %d", in, got, err, want)
		}
	}
	for _, in := range []string{"", "abc", "80a", "8080 9090", "0", "-1", "65536", "1e3"} {
		if _, err := parsePort(in); err == nil {
			t.Errorf("parsePort(%q) succeeded, want error", in)
		}
	}
}

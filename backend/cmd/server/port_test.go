package main

import (
	"flag"
	"testing"
)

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

func TestListenPort(t *testing.T) {
	tests := []struct {
		name string
		args []string
		env  string
		want int
	}{
		{"default", nil, "", 8080},
		{"PORT replaces the default", nil, "9090", 9090},
		{"explicit flag", []string{"-port", "18081"}, "", 18081},
		{"explicit flag beats PORT", []string{"-port", "18081"}, "8080", 18081},
		{"explicit flag equal to default beats PORT", []string{"-port", "8080"}, "9090", 8080},
		{"explicit flag ignores a bad PORT", []string{"-port", "18081"}, "junk", 18081},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			fs := flag.NewFlagSet("test", flag.ContinueOnError)
			port := fs.Int("port", 8080, "")
			if err := fs.Parse(tt.args); err != nil {
				t.Fatal(err)
			}
			got, err := listenPort(fs, *port, tt.env)
			if err != nil || got != tt.want {
				t.Fatalf("listenPort = %d, %v; want %d", got, err, tt.want)
			}
		})
	}

	t.Run("bad PORT without flag is an error", func(t *testing.T) {
		fs := flag.NewFlagSet("test", flag.ContinueOnError)
		port := fs.Int("port", 8080, "")
		_ = fs.Parse(nil)
		if _, err := listenPort(fs, *port, "junk"); err == nil {
			t.Fatal("want error")
		}
	})
}

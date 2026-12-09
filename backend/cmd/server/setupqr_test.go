package main

import (
	"bytes"
	"net/url"
	"strings"
	"testing"
)

const testToken = "0123456789abcdef0123456789abcdef"

func envMap(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func TestSetupLinkRoundTrips(t *testing.T) {
	link := setupLink("http://192.168.1.10:8080", "tok+/= &x")
	u, err := url.Parse(link)
	if err != nil {
		t.Fatal(err)
	}
	if u.Scheme != "fuente" || u.Host != "setup" {
		t.Fatalf("link = %q, want fuente://setup?...", link)
	}
	if got := u.Query().Get("server"); got != "http://192.168.1.10:8080" {
		t.Errorf("server = %q", got)
	}
	if got := u.Query().Get("token"); got != "tok+/= &x" {
		t.Errorf("token = %q", got)
	}
}

func TestNormalizeServerURL(t *testing.T) {
	good := map[string]string{
		"http://192.168.1.10:8080":    "http://192.168.1.10:8080",
		"http://192.168.1.10:8080/":   "http://192.168.1.10:8080",
		"https://fuente.example.com":  "https://fuente.example.com",
		"https://example.com/fuente/": "https://example.com/fuente",
	}
	for in, want := range good {
		got, err := normalizeServerURL(in)
		if err != nil || got != want {
			t.Errorf("normalizeServerURL(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, in := range []string{"192.168.1.10:8080", "ftp://x", "http://", "https://x?y=1", "https://u:p@x", "https://x#f"} {
		if _, err := normalizeServerURL(in); err == nil {
			t.Errorf("normalizeServerURL(%q) accepted, want error", in)
		}
	}
}

func TestRunSetupQR(t *testing.T) {
	t.Run("prints a code from --url", func(t *testing.T) {
		var out bytes.Buffer
		err := runSetupQR([]string{"--url", "http://192.168.1.10:8080/"}, &out,
			envMap(map[string]string{"FUENTE_API_TOKEN": testToken}))
		if err != nil {
			t.Fatal(err)
		}
		s := out.String()
		if !strings.Contains(s, "Server: http://192.168.1.10:8080\n") {
			t.Errorf("missing server line:\n%s", s)
		}
		if !strings.Contains(s, "▀") && !strings.Contains(s, "█") {
			t.Errorf("no QR blocks in output:\n%s", s)
		}
		if strings.Contains(s, testToken) {
			t.Error("token printed in plain text")
		}
	})

	t.Run("falls back to FUENTE_PUBLIC_URL", func(t *testing.T) {
		var out bytes.Buffer
		err := runSetupQR(nil, &out, envMap(map[string]string{
			"FUENTE_API_TOKEN": testToken, "FUENTE_PUBLIC_URL": "https://fuente.example.com",
		}))
		if err != nil || !strings.Contains(out.String(), "Server: https://fuente.example.com") {
			t.Fatalf("err = %v, out:\n%s", err, out.String())
		}
	})

	t.Run("help prints usage and succeeds", func(t *testing.T) {
		for _, arg := range []string{"-h", "--help"} {
			var out bytes.Buffer
			if err := runSetupQR([]string{arg}, &out, envMap(nil)); err != nil {
				t.Fatalf("%s: err = %v, want nil", arg, err)
			}
			if got := strings.Count(out.String(), "Usage: fuente setup-qr"); got != 1 {
				t.Errorf("%s: usage printed %d times:\n%s", arg, got, out.String())
			}
		}
	})

	t.Run("bad flag is reported once, in the error", func(t *testing.T) {
		var out bytes.Buffer
		err := runSetupQR([]string{"--bogus"}, &out, envMap(map[string]string{"FUENTE_API_TOKEN": testToken}))
		if err == nil || strings.Count(err.Error(), "-bogus") != 1 || !strings.Contains(err.Error(), "Usage:") {
			t.Fatalf("err = %v, want one mention of -bogus plus usage", err)
		}
		if out.Len() != 0 {
			t.Errorf("printed to stdout as well:\n%s", out.String())
		}
	})

	errs := []struct {
		name string
		args []string
		env  map[string]string
		want string
	}{
		{"no token", []string{"--url", "http://10.0.0.2:8080"}, nil, "FUENTE_API_TOKEN is not set"},
		{"short token", []string{"--url", "http://10.0.0.2:8080"}, map[string]string{"FUENTE_API_TOKEN": "short"}, "at least"},
		{"no url", nil, map[string]string{"FUENTE_API_TOKEN": testToken}, "pass --url"},
		{"stray argument", []string{"http://10.0.0.2:8080"}, map[string]string{"FUENTE_API_TOKEN": testToken}, "unexpected argument"},
		{"bad url", []string{"--url", "10.0.0.2:8080"}, map[string]string{"FUENTE_API_TOKEN": testToken}, "invalid server address"},
	}
	for _, tt := range errs {
		t.Run(tt.name, func(t *testing.T) {
			var out bytes.Buffer
			err := runSetupQR(tt.args, &out, envMap(tt.env))
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("err = %v, want containing %q", err, tt.want)
			}
			if out.Len() != 0 && strings.Contains(out.String(), "█") {
				t.Error("printed a QR code despite the error")
			}
		})
	}
}

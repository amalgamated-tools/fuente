package main

import (
	"context"
	"strings"
	"testing"
)

func TestAPITokenFromEnv(t *testing.T) {
	tests := []struct {
		name, token, disabled string
		want, wantErr         string
	}{
		{name: "token set", token: "0123456789abcdef", want: "0123456789abcdef"},
		{name: "token trimmed", token: "  0123456789abcdef\n", want: "0123456789abcdef"},
		{name: "token too short", token: "short", wantErr: "at least"},
		{name: "missing token fails", wantErr: "FUENTE_API_TOKEN is not set"},
		{name: "explicitly disabled", disabled: "true", want: ""},
		{name: "token wins over disabled", token: "0123456789abcdef", disabled: "true", want: "0123456789abcdef"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Setenv("FUENTE_API_TOKEN", tt.token)
			t.Setenv("FUENTE_AUTH_DISABLED", tt.disabled)

			got, err := apiTokenFromEnv(context.Background())
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("err = %v, want containing %q", err, tt.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got != tt.want {
				t.Fatalf("token = %q, want %q", got, tt.want)
			}
		})
	}
}

package main

import (
	"fmt"
	"strconv"
	"strings"
)

// parsePort validates a PORT environment value.
func parsePort(p string) (int, error) {
	port, err := strconv.Atoi(strings.TrimSpace(p))
	if err != nil {
		return 0, fmt.Errorf("invalid PORT value: %q", p)
	}
	if port < 1 || port > 65535 {
		return 0, fmt.Errorf("invalid PORT value: %q (must be 1-65535)", p)
	}
	return port, nil
}

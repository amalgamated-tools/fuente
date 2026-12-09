package main

import (
	"flag"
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

// listenPort picks the port to listen on. An explicit -port flag wins;
// otherwise PORT, when set, replaces the flag's default.
func listenPort(fs *flag.FlagSet, flagPort int, env string) (int, error) {
	explicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "port" {
			explicit = true
		}
	})
	if explicit || env == "" {
		return flagPort, nil
	}
	return parsePort(env)
}

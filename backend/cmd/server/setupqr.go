package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strings"

	"github.com/mdp/qrterminal/v3"

	"github.com/amalgamated-tools/fuente/internal/server/middleware"
)

const setupQRUsage = `Usage: fuente setup-qr --url <server address>

Prints a QR code that sets up the Fuente iOS app: scan it with the iPhone
Camera app and tap the Fuente banner. The code holds the server address and
FUENTE_API_TOKEN, so treat it like the token itself.

The address is the one your iPhone uses to reach this server, for example
http://192.168.1.10:8080 or https://fuente.example.com. It can also come from
FUENTE_PUBLIC_URL.
`

// runSetupQR implements `fuente setup-qr`. It's a separate command, not
// something the server prints at startup, so the token never ends up in logs.
func runSetupQR(args []string, stdout io.Writer, getenv func(string) string) error {
	fs := flag.NewFlagSet("setup-qr", flag.ContinueOnError)
	// Report parse errors once, through the returned error, rather than
	// letting the flag package print them as well.
	fs.SetOutput(io.Discard)
	serverFlag := fs.String("url", "", "server address the iPhone uses (default $FUENTE_PUBLIC_URL)")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprint(stdout, setupQRUsage)
			return nil
		}
		return fmt.Errorf("%w\n\n%s", err, strings.TrimRight(setupQRUsage, "\n"))
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected argument %q\n\n%s", fs.Arg(0), strings.TrimRight(setupQRUsage, "\n"))
	}

	token := strings.TrimSpace(getenv("FUENTE_API_TOKEN"))
	if token == "" {
		return errors.New("FUENTE_API_TOKEN is not set; run this where the server's environment is available, e.g. `docker compose exec fuente ./fuente setup-qr --url ...`")
	}
	if len(token) < middleware.MinTokenLength {
		return fmt.Errorf("FUENTE_API_TOKEN must be at least %d characters", middleware.MinTokenLength)
	}

	raw := strings.TrimSpace(*serverFlag)
	if raw == "" {
		raw = strings.TrimSpace(getenv("FUENTE_PUBLIC_URL"))
	}
	if raw == "" {
		return errors.New(missingURLMessage(getenv))
	}
	serverURL, err := normalizeServerURL(raw)
	if err != nil {
		return err
	}

	fmt.Fprintln(stdout, "Scan this with your iPhone's Camera app, then tap the Fuente banner.")
	fmt.Fprintf(stdout, "Server: %s\n\n", serverURL)
	qrterminal.GenerateWithConfig(setupLink(serverURL, token), qrterminal.Config{
		Level:          qrterminal.M,
		Writer:         stdout,
		HalfBlocks:     true,
		BlackChar:      qrterminal.BLACK_BLACK,
		WhiteBlackChar: qrterminal.WHITE_BLACK,
		WhiteChar:      qrterminal.WHITE_WHITE,
		BlackWhiteChar: qrterminal.BLACK_WHITE,
		QuietZone:      2,
	})
	fmt.Fprintln(stdout, "\nThis code contains your API token: anyone who scans it can write and delete data on this server. Don't share or keep screenshots of it.")
	return nil
}

// setupLink is the URL the app handles: fuente://setup?server=...&token=...
func setupLink(serverURL, token string) string {
	q := url.Values{}
	q.Set("server", serverURL)
	q.Set("token", token)
	return (&url.URL{Scheme: "fuente", Host: "setup", RawQuery: q.Encode()}).String()
}

func normalizeServerURL(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" ||
		u.RawQuery != "" || u.Fragment != "" || u.User != nil {
		return "", fmt.Errorf("invalid server address %q: use something like http://192.168.1.10:8080 or https://fuente.example.com", raw)
	}
	if u.Scheme == "http" && !isLocalHost(u.Hostname()) {
		return "", fmt.Errorf("use https:// for %s: the app only allows plain http:// for addresses on your local network or Tailscale, because the API token would be sent unencrypted", u.Hostname())
	}
	u.Path = strings.TrimRight(u.Path, "/")
	return u.String(), nil
}

// isLocalHost mirrors the iOS app's ServerSettings.isLocalHost, so setup-qr
// refuses http:// addresses the app would reject: loopback, private and
// link-local IPs, Tailscale's 100.64.0.0/10, .local names and single-label
// names. Unusual numeric spellings (010.0.0.1, 0x0a000001, 167772161) are
// refused here; the app parses them, but a printed code doesn't need them.
func isLocalHost(host string) bool {
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	if strings.Contains(host, ":") {
		if i := strings.IndexByte(host, '%'); i >= 0 {
			host = host[:i] // IPv6 zone ID
		}
	}
	if host == "" {
		return false
	}
	if ip := net.ParseIP(host); ip != nil {
		return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
			(ip.To4() != nil && isTailscale(ip.To4()))
	}
	if strings.Trim(host, "0123456789") == "" || strings.HasPrefix(host, "0x") {
		return false
	}
	return host == "localhost" || strings.HasSuffix(host, ".local") || !strings.Contains(host, ".")
}

// missingURLMessage explains --url and, outside Docker, suggests this
// machine's local addresses. Inside a container those would be the
// container's own addresses, which the iPhone can't reach.
func missingURLMessage(getenv func(string) string) string {
	var b strings.Builder
	b.WriteString("pass --url with the address your iPhone uses to reach this server (or set FUENTE_PUBLIC_URL)")
	if _, err := os.Stat("/.dockerenv"); err == nil {
		b.WriteString("; inside Docker, use the host machine's address and the published port")
		return b.String()
	}
	port := getenv("PORT")
	if port == "" {
		port = "8080"
	}
	if addrs := localIPv4s(); len(addrs) > 0 {
		b.WriteString("; this machine's local addresses:")
		for _, a := range addrs {
			fmt.Fprintf(&b, "\n  http://%s", net.JoinHostPort(a, port))
		}
	}
	return b.String()
}

func localIPv4s() []string {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil
	}
	var out []string
	for _, a := range addrs {
		ipnet, ok := a.(*net.IPNet)
		if !ok {
			continue
		}
		ip := ipnet.IP.To4()
		if ip == nil || ip.IsLoopback() || !(ip.IsPrivate() || isTailscale(ip)) {
			continue
		}
		out = append(out, ip.String())
	}
	return out
}

func isTailscale(ip net.IP) bool {
	return ip[0] == 100 && ip[1]&0xC0 == 64
}

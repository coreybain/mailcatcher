package push

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

type webbuildr struct {
	api    string
	key    string
	client *http.Client
}

type settings struct {
	Origin      string `json:"origin"`
	Key         string `json:"key"`
	Project     string `json:"projectId,omitempty"`
	Environment string `json:"environment,omitempty"`
}

var integrationKey = regexp.MustCompile(`^[0-9a-f]{64}$`)

func originURL(origin string) (*url.URL, error) {
	u, err := url.Parse(origin)
	if err != nil || u.Hostname() == "" || u.User != nil || (u.EscapedPath() != "" && u.EscapedPath() != "/") ||
		strings.ContainsAny(origin, "?#") || (u.Scheme != "https" && !(u.Scheme == "http" && loopback(u.Hostname()))) {
		return nil, errors.New("expected a Webbuildr HTTPS project origin in webbuildr.json")
	}
	u.Path = ""
	return u, nil
}

func loopback(host string) bool {
	if host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return true
	}
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.IsLoopback()
}

func readSettings(dir string) (settings, error) {
	path := filepath.Join(dir, "webbuildr.json")
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return settings{}, os.ErrNotExist
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() > 8192 {
		return settings{}, errors.New("expected a private webbuildr.json file (0600)")
	}
	data, err := os.ReadFile(path)
	var cfg settings
	if err != nil || json.Unmarshal(data, &cfg) != nil || !integrationKey.MatchString(cfg.Key) {
		return settings{}, errors.New("check the integration key in webbuildr.json")
	}
	return cfg, nil
}

// New keeps ordinary capture and polling available on an unconfigured relay.
// Only the relay operator chooses a project address. Readers cannot change it.
func New(dir string) (*webbuildr, error) {
	disabled := &webbuildr{}
	cfg, err := readSettings(dir)
	if errors.Is(err, os.ErrNotExist) {
		return disabled, nil
	}
	if err != nil {
		return disabled, err
	}
	u, err := originURL(cfg.Origin)
	if err != nil {
		return disabled, err
	}
	client := &http.Client{
		Timeout:       20 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	if u.Scheme == "http" {
		// Local Webbuildr routes by Host. Preserve that header, but never send
		// a plaintext development credential to DNS-selected hosts or proxies.
		host := u.Hostname()
		if ip, err := netip.ParseAddr(host); err != nil || !ip.IsLoopback() {
			host = "127.0.0.1"
		}
		port := u.Port()
		if port == "" {
			port = "80"
		}
		client.Transport = &http.Transport{
			IdleConnTimeout: 30 * time.Second,
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, net.JoinHostPort(host, port))
			},
		}
	}
	return &webbuildr{api: u.String() + "/_ve/notify/v1/", key: cfg.Key, client: client}, nil
}

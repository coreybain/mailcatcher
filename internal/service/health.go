package service

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func (c config) readOwnerToken() (string, error) {
	if !c.mac {
		if err := c.checkStateDir(); err != nil {
			return "", err
		}
	}
	path := c.data
	if !c.mac {
		path = filepath.Join(filepath.Dir(path), "private", c.user)
	}
	info, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !info.IsDir() || info.Mode().Perm() != 0700 {
		return "", errors.New("expected a private service data directory")
	}
	file, err := os.OpenFile(filepath.Join(path, "owner.token"), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return "", err
	}
	defer file.Close()
	key, err := file.Stat()
	if err != nil {
		return "", err
	}
	if !key.Mode().IsRegular() || key.Mode().Perm()&0077 != 0 || owner(key) != owner(info) {
		return "", errors.New("expected a private owner token")
	}
	raw, err := io.ReadAll(io.LimitReader(file, 65))
	if err != nil {
		return "", err
	}
	token := strings.TrimSpace(string(raw))
	if b, err := base64.RawURLEncoding.DecodeString(token); err != nil || len(b) != 32 || len(raw) > 64 {
		return "", errors.New("invalid service owner token")
	}
	return token, nil
}

type serviceStatus struct {
	Mode       string `json:"mode"`
	Version    string `json:"version"`
	ActiveRuns *int   `json:"activeRuns"`
}

var errActiveRuns = errors.New("private test runs are active")

// Never send the owner token through a proxy or a redirect.
func (c config) readStatus(ctx context.Context, token, version string) (serviceStatus, error) {
	var state serviceStatus
	host, _, err := net.SplitHostPort(c.http)
	if err != nil || !net.ParseIP(host).IsLoopback() {
		return state, errors.New("expected a loopback service address")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+c.http+"/v1/status", nil)
	if err != nil {
		return state, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	client := http.Client{
		Timeout:       time.Second,
		Transport:     &http.Transport{DisableKeepAlives: true},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(req)
	if err != nil {
		return state, errors.New("could not reach the local service")
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, (1<<20)+1))
	if resp.StatusCode != http.StatusOK || err != nil || len(data) > 1<<20 || json.Unmarshal(data, &state) != nil {
		return state, errors.New("could not verify authenticated service status")
	}
	if state.Mode != c.mode || state.Version != version {
		return state, fmt.Errorf("expected the running %s to be version %s", c.mode, version)
	}
	return state, nil
}

func (c config) preflight(ctx context.Context, token, installed string) error {
	state, err := c.readStatus(ctx, token, installed)
	if err != nil {
		return err
	}
	if c.mode == "listener" {
		if state.ActiveRuns == nil || *state.ActiveRuns < 0 {
			return errors.New("listener did not report a valid active run count")
		}
		if *state.ActiveRuns > 0 {
			return errActiveRuns
		}
	}
	return nil
}

func (c config) waitHealthy(token, version string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	previous := false
	for {
		_, err := c.readStatus(ctx, token, version)
		ok := err == nil
		if ok && previous {
			return nil
		}
		previous = ok
		select {
		case <-ctx.Done():
			return fmt.Errorf("%s did not become healthy on version %s", c.unit, version)
		case <-ticker.C:
		}
	}
}

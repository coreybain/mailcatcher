package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"mailcatcher/internal/store"
)

// connection reads the file Mailcatcher writes, on every call. An agent can
// start before anyone connects it, and a new token needs no restart.
type connection struct{}

var (
	errNoConnection = errors.New("this computer is not connected for fix requests. Open Mailcatcher, go to Settings, Agents, and connect an agent")
	errNoFix        = errors.New("no fix request has that ID. It may have been removed. Use list_fix_requests or mcatch fix list")
)

const (
	maxFixReply = 48 << 20 // An email body can fill two 20 MB parts.
	longPoll    = 25 * time.Second
)

func connectionPath() (string, error) {
	if path := os.Getenv("MCATCH_FIX_CONFIG"); path != "" {
		return path, nil
	}
	if dir := os.Getenv("XDG_CONFIG_HOME"); runtime.GOOS != "darwin" && filepath.IsAbs(dir) {
		return filepath.Join(dir, "mailcatcher", "agent.json"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", errNoConnection
	}
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Application Support", "Mailcatcher", "agent.json"), nil
	}
	return filepath.Join(home, ".config", "mailcatcher", "agent.json"), nil
}

func (connection) open() (listener, string, error) {
	path, err := connectionPath()
	if err != nil {
		return listener{}, "", err
	}
	var saved struct{ URL, Token string }
	if err := readPrivate(path, &saved); errors.Is(err, os.ErrNotExist) {
		return listener{}, "", errNoConnection
	} else if err != nil {
		return listener{}, "", fmt.Errorf("cannot use the Mailcatcher connection file agent.json: %w", err)
	}
	l, err := parseOrigin("the address in agent.json", saved.URL)
	if err != nil {
		return listener{}, "", err
	}
	if saved.Token == "" || strings.ContainsAny(saved.Token, " \t\r\n\x00") {
		return listener{}, "", errNoConnection
	}
	return l, saved.Token, nil
}

var fixHTTP = &http.Client{Timeout: longPoll + 20*time.Second, CheckRedirect: httpClient.CheckRedirect}

func (c connection) request(ctx context.Context, method, path string, body, result any) error {
	l, token, err := c.open()
	if err != nil {
		return err
	}
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, l.base+"/v1/fixes"+path, &buf)
	if err != nil {
		return errors.New("invalid request to Mailcatcher")
	}
	req.Header.Set("Authorization", "Bearer "+token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := fixHTTP.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return errors.New("could not reach Mailcatcher. Check that it is running and that this computer is online")
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case 200:
	case 401, 403:
		return errors.New("Mailcatcher no longer accepts this connection. Open Settings, Agents in Mailcatcher and connect again")
	case 404:
		return errNoFix
	case 410:
		return errExpired
	default:
		return fmt.Errorf("Mailcatcher returned HTTP %d", res.StatusCode)
	}
	if json.NewDecoder(io.LimitReader(res.Body, maxFixReply)).Decode(result) != nil {
		return errors.New("could not read Mailcatcher's reply")
	}
	return nil
}

var errExpired = errors.New("this email has expired. The fix request still has the chosen part, its picture and the facts about the email")

func (c connection) Fixes(ctx context.Context, status string, wait time.Duration) ([]store.Fix, error) {
	until := time.Now().Add(wait)
	for {
		turn := min(max(0, time.Until(until)), longPoll)
		q := url.Values{"wait": {strconv.Itoa(int(turn.Round(time.Second) / time.Second))}}
		if status != "" {
			q.Set("status", status)
		}
		var page struct{ Fixes []store.Fix }
		started := time.Now()
		if err := c.request(ctx, http.MethodGet, "?"+q.Encode(), nil, &page); err != nil {
			return nil, err
		}
		left := time.Until(until)
		if len(page.Fixes) > 0 || left <= 0 {
			return page.Fixes, nil
		}
		// A service that answers early must not turn this into a tight loop.
		if pause := min(left, 2*time.Second-time.Since(started)); pause > 0 {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(pause):
			}
		}
	}
}

func fixPath(id string) (string, error) {
	if !validID(id) || len(id) > 128 {
		return "", errNoFix
	}
	return "/" + url.PathEscape(id), nil
}

func (c connection) Fix(ctx context.Context, id string) (fix store.Fix, err error) {
	path, err := fixPath(id)
	if err == nil {
		err = c.request(ctx, http.MethodGet, path, nil, &fix)
	}
	return fix, err
}

func (c connection) FixEmail(ctx context.Context, id string) (m FixEmail, err error) {
	path, err := fixPath(id)
	if err == nil {
		err = c.request(ctx, http.MethodGet, path+"/email", nil, &m)
	}
	return m, err
}

func (c connection) UpdateFix(ctx context.Context, id, status, reply string) (fix store.Fix, err error) {
	path, err := fixPath(id)
	if err != nil {
		return fix, err
	}
	body := map[string]string{"status": status}
	if reply != "" {
		body["reply"] = reply
	}
	err = c.request(ctx, http.MethodPatch, path, body, &fix)
	return fix, err
}

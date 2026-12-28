// Package agent implements run-scoped mail tests for the CLI and stdio MCP.
package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"mailcatcher/internal/model"
)

const maxMessages = 500

type listener struct {
	base  string
	local bool
}

type run struct {
	listener
	id, token string
}

// Only these settings can leave the MCP process. The token stays in run.
type settings struct {
	Run      string `json:"run"`
	SMTPHost string `json:"smtpHost"`
	SMTPPort int    `json:"smtpPort"`
	SMTPURL  string `json:"smtpUrl"`
}

func loopback(host string) bool {
	return strings.EqualFold(host, "localhost") || net.ParseIP(host).IsLoopback()
}

func newListener(raw string) (listener, error) {
	if raw == "" {
		raw = "http://127.0.0.1:1080"
	}
	return parseOrigin("MCATCH_URL", raw)
}

// parseOrigin never repeats the address in an error. It can hold a credential.
func parseOrigin(name, raw string) (listener, error) {
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.ForceQuery ||
		u.Fragment != "" || (u.Path != "" && u.Path != "/") || (u.Scheme != "http" && u.Scheme != "https") {
		return listener{}, fmt.Errorf("%s must be an HTTP or HTTPS origin without credentials", name)
	}
	local := loopback(u.Hostname())
	if !local && u.Scheme != "https" {
		return listener{}, fmt.Errorf("%s requires HTTPS outside loopback", name)
	}
	return listener{base: u.Scheme + "://" + u.Host, local: local}, nil
}

func validID(s string) bool {
	return strings.TrimSpace(s) != "" && s != "." && s != ".." && !strings.ContainsAny(s, "/\\\r\n\x00")
}

func (l listener) bind(id, token string) (run, error) {
	if !validID(id) || strings.TrimSpace(token) == "" || strings.ContainsAny(token, " \t\r\n\x00") {
		return run{}, errors.New("start a private run with mcatch run to set MCATCH_RUN_ID and MCATCH_RUN_TOKEN")
	}
	return run{l, id, token}, nil
}

var httpClient = &http.Client{
	Timeout:       10 * time.Second,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func (l listener) request(ctx context.Context, method, path, token string, body, result any) error {
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, l.base+path, &buf)
	if err != nil {
		return errors.New("invalid listener request")
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	} else if method != http.MethodPost || path != "/v1/runs" || !l.local {
		return errors.New("missing private run credentials")
	}

	// Transport errors and response bodies can contain request URLs, mail or credentials.
	res, err := httpClient.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return errors.New("could not reach Mailcatcher, check the listener and MCATCH_URL")
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return fmt.Errorf("Mailcatcher returned HTTP %d", res.StatusCode)
	}
	if result != nil && json.NewDecoder(res.Body).Decode(result) != nil {
		return errors.New("invalid listener response")
	}
	return nil
}

func (l listener) start(ctx context.Context, project, name string) (run, settings, error) {
	if !l.local {
		return run{}, settings{}, errors.New("start runs on a loopback listener")
	}
	if strings.TrimSpace(project) == "" || strings.TrimSpace(name) == "" {
		return run{}, settings{}, errors.New("project and name are required")
	}
	var reply struct {
		ID, Token, SMTPHost string
		SMTPPort            int
	}
	body := map[string]string{"project": project, "name": name}
	if err := l.request(ctx, http.MethodPost, "/v1/runs", "", body, &reply); err != nil {
		return run{}, settings{}, err
	}
	r, err := l.bind(reply.ID, reply.Token)
	if err != nil {
		return run{}, settings{}, errors.New("listener returned invalid run credentials")
	}
	if !loopback(reply.SMTPHost) || reply.SMTPPort < 1 || reply.SMTPPort > 65535 {
		r.close()
		return run{}, settings{}, errors.New("listener returned invalid local SMTP settings")
	}
	addr := net.JoinHostPort(reply.SMTPHost, strconv.Itoa(reply.SMTPPort))
	return r, settings{r.id, reply.SMTPHost, reply.SMTPPort, "smtp://" + addr}, nil
}

// Cleanup needs its own deadline even after a signal or MCP cancellation.
func (r run) close() error {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return r.request(ctx, http.MethodDelete, "/v1/runs/"+url.PathEscape(r.id), r.token, nil, nil)
}

type filter struct {
	Experiment string   `json:"experiment"`
	Subject    string   `json:"subject"`
	Tags       []string `json:"tags"`
}

func normalize(tags []string) ([]string, error) {
	for _, tag := range tags {
		if strings.TrimSpace(tag) == "" {
			return nil, errors.New("tags must be nonempty")
		}
	}
	return model.NormalizeTags(tags)
}

func hasTag(m *model.Message, want string) bool {
	for _, tag := range m.Tags {
		if strings.ToLower(strings.TrimSpace(tag)) == want {
			return true
		}
	}
	return false
}

func (f filter) matches(m *model.Message) bool {
	if f.Experiment != "" && f.Experiment != m.Experiment || f.Subject != "" && f.Subject != m.Subject {
		return false
	}
	for _, tag := range f.Tags {
		if !hasTag(m, tag) {
			return false
		}
	}
	return true
}

func (r run) list(ctx context.Context, f filter) ([]model.Message, bool, error) {
	q := url.Values{"run": {r.id}, "limit": {strconv.Itoa(maxMessages)}, "tag": f.Tags}
	if f.Experiment != "" {
		q.Set("experiment", f.Experiment)
	}
	var page struct{ Messages []model.Message }
	err := r.request(ctx, http.MethodGet, "/v1/messages?"+q.Encode(), r.token, nil, &page)
	if err != nil {
		return nil, false, err
	}
	matches := make([]model.Message, 0, len(page.Messages))
	for i := range page.Messages {
		m := &page.Messages[i]
		if m.Run != r.id || !validID(m.ID) {
			return nil, false, errors.New("listener returned a message outside this run")
		}
		if f.matches(m) {
			matches = append(matches, *m)
		}
	}
	return matches, len(page.Messages) >= maxMessages, nil
}

// A nil replacement reads the message. An explicit empty slice clears the tags.
func (r run) message(ctx context.Context, id string, replacement []string) (model.Message, error) {
	if !validID(id) {
		return model.Message{}, errors.New("a message ID is required")
	}
	method := http.MethodGet
	var body any
	if replacement != nil {
		method = http.MethodPatch
		body = map[string][]string{"tags": replacement}
	}
	var m model.Message
	if err := r.request(ctx, method, "/v1/messages/"+url.PathEscape(id), r.token, body, &m); err != nil {
		return model.Message{}, err
	}
	if m.Run != r.id || m.ID != id {
		return model.Message{}, errors.New("listener returned the wrong message or run")
	}
	return m, nil
}

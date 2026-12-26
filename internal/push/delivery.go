package push

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const waitSeconds = 15

type Capabilities struct {
	Version int  `json:"version"`
	Live    bool `json:"live"`
	Android bool `json:"android"`
	APNs    struct {
		Production bool `json:"production"`
		Sandbox    bool `json:"sandbox"`
	} `json:"apns"`
}

type publication struct {
	Installation string `json:"installationId"`
	Message      string `json:"messageId"`
	Expires      string `json:"expiresAt"`
	Delivery     string `json:"delivery"`
	Token        string `json:"token,omitempty"`
	Sandbox      bool   `json:"sandbox,omitempty"`
}

type waitRequest struct {
	Installation string `json:"installationId"`
	After        string `json:"after,omitempty"`
	Seconds      int    `json:"waitSeconds"`
}

// call never returns provider response text, request bodies, hostnames or keys
// in errors. Redirects must never forward the server's integration credential.
func (w *webbuildr) call(ctx context.Context, path string, input, output any) (int, error) {
	if w.client == nil {
		return 0, errUnavailable
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	method := http.MethodGet
	var body io.Reader
	if input != nil {
		method = http.MethodPost
		payload, err := json.Marshal(input)
		if err != nil {
			return 0, errUnavailable
		}
		body = bytes.NewReader(payload)
	}
	req, err := http.NewRequestWithContext(ctx, method, w.api+path, body)
	if err != nil {
		return 0, errUnavailable
	}
	req.Header.Set("Authorization", "Bearer "+w.key)
	req.Header.Set("Accept", "application/json")
	if input != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := w.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return 0, ctx.Err()
		}
		return 0, errUnavailable
	}
	defer res.Body.Close()
	const limit = 64 << 10
	data, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if res.StatusCode != http.StatusOK {
		if path == "publish" && (res.StatusCode == http.StatusTooManyRequests || res.StatusCode == http.StatusServiceUnavailable) {
			seconds, parseErr := strconv.ParseUint(res.Header.Get("Retry-After"), 10, 32)
			if parseErr == nil && seconds > 0 {
				return res.StatusCode, RetryAfter(time.Duration(seconds) * time.Second)
			}
		}
		return res.StatusCode, fmt.Errorf("Webbuildr notifications returned HTTP %d", res.StatusCode)
	}
	if err != nil || len(data) > limit || json.Unmarshal(data, output) != nil {
		return 0, errUnavailable
	}
	return res.StatusCode, nil
}

func (w *webbuildr) Available(ctx context.Context, r Registration) bool {
	if !r.Valid() {
		return false
	}
	caps, err := w.capabilities(ctx)
	if err != nil {
		return false
	}
	switch r.Platform {
	case Live:
		return caps.Live
	case Android:
		return caps.Android
	case APNs:
		if r.Sandbox {
			return caps.APNs.Sandbox
		}
		return caps.APNs.Production
	}
	return false
}

var captureID = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,64}$`)

func (w *webbuildr) Send(ctx context.Context, r Registration, installationID, messageID string, expires time.Time) error {
	if !captureID.MatchString(messageID) || !r.Valid() {
		return errUnavailable
	}
	now := time.Now()
	if !expires.After(now) {
		return context.DeadlineExceeded
	}
	if upper := now.Add(5 * time.Minute); expires.After(upper) {
		expires = upper
	}
	data := publication{
		Installation: strings.ToLower(installationID), Message: messageID, Delivery: r.Platform,
		Expires: expires.UTC().Format("2006-01-02T15:04:05.000Z"),
		Token:   r.Token, Sandbox: r.Sandbox,
	}
	var ack struct {
		Accepted bool `json:"accepted"`
	}
	status, err := w.call(ctx, "publish", data, &ack)
	if r.Token != "" && status == http.StatusGone {
		return ErrUnregistered
	}
	if err != nil {
		return err
	}
	if !ack.Accepted {
		return errors.New("Webbuildr declined notification")
	}
	return nil
}

var eventCursor = regexp.MustCompile(`^[a-zA-Z0-9_-]{32}$`)

func (w *webbuildr) Wait(ctx context.Context, installationID, after string) (Events, error) {
	if after != "" && !eventCursor.MatchString(after) {
		return Events{}, ErrInvalidCursor
	}
	var events Events
	status, err := w.call(ctx, "wait", waitRequest{strings.ToLower(installationID), after, waitSeconds}, &events)
	if err != nil {
		if status == 400 && after != "" {
			return Events{}, ErrInvalidCursor
		}
		return Events{}, err
	}
	if events.MessageIDs == nil || len(events.MessageIDs) > 100 ||
		(events.Cursor != "" && !eventCursor.MatchString(events.Cursor)) ||
		(len(events.MessageIDs) > 0 && events.Cursor == "") {
		return Events{}, errUnavailable
	}
	for _, id := range events.MessageIDs {
		if !captureID.MatchString(id) {
			return Events{}, errUnavailable
		}
	}
	return events, nil
}

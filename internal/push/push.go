// Package push connects a private relay to Webbuildr's native notifications.
// The service credential never leaves the relay for a reader or a workstation.
package push

import (
	"context"
	"encoding/hex"
	"errors"
	"time"
)

const (
	Android = "android"
	APNs    = "apns"
	Live    = "live"
)

type Registration struct {
	Platform string `json:"platform"`
	Token    string `json:"token,omitempty"`
	Sandbox  bool   `json:"sandbox,omitempty"`
}

// Valid checks the Webbuildr destination format at registration, reload and
// delivery. Android tokens are opaque and case sensitive.
func (r Registration) Valid() bool {
	switch r.Platform {
	case Android:
		if r.Sandbox || len(r.Token) == 0 || len(r.Token) > 2048 {
			return false
		}
		for i := range len(r.Token) {
			if r.Token[i] < '!' || r.Token[i] > '~' {
				return false
			}
		}
		return true
	case APNs:
		if len(r.Token) < 64 || len(r.Token) > 200 {
			return false
		}
		_, err := hex.DecodeString(r.Token)
		return err == nil
	case Live:
		return r.Token == "" && !r.Sandbox
	default:
		return false
	}
}

type Events struct {
	Cursor     string   `json:"cursor"`
	MessageIDs []string `json:"messageIds"`
}

type Sender interface {
	Available(ctx context.Context, registration Registration) bool
	Send(ctx context.Context, registration Registration, installationID, messageID string, expires time.Time) error
	Wait(ctx context.Context, installationID, after string) (Events, error)
}

// RetryAfter is Webbuildr's explicit delay for a temporary publish rejection.
type RetryAfter time.Duration

func (RetryAfter) Error() string { return "Webbuildr requested a later delivery attempt" }

// Only a permanent device rejection should remove an installation.
var ErrUnregistered = errors.New("device is no longer registered")
var errUnavailable = errors.New("Webbuildr notifications unavailable")

// ErrInvalidCursor lets the native reader restart its short-lived event feed.
var ErrInvalidCursor = errors.New("invalid notification cursor")

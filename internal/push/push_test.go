package push

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const deviceID = "9e21a0ee-8117-44ee-a79f-999f770c2655"
const cursor = "1234567890abcdefghijklmnopqrst_-"

func privateDir(t *testing.T) string {
	t.Helper()
	path := t.TempDir()
	if err := os.Chmod(path, 0700); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestSetupOnlyReturnsScopedDigest(t *testing.T) {
	dir := privateDir(t)
	config, err := New(dir)
	if err != nil || config.Available(t.Context(), Registration{Platform: "live"}) {
		t.Fatal("unconfigured relay must use polling")
	}
	for _, origin := range []string{"http://mail.example", "https://user:secret@mail.test", "https://mail.test/?url=private", "https://mail.test/api", "http://foo.localhost.example.test", "http://localhost#test", "garbage"} {
		if _, err := Setup(dir, origin, "mail", "production"); err == nil {
			t.Fatal("accepted invalid origin")
		}
	}
	for _, env := range []string{"api", "preview", "v18", "test--a", "test-", "foo bar"} {
		if _, err := Setup(dir, "https://mail.test", "mail", env); err == nil {
			t.Fatal("accepted invalid environment")
		}
	}
	grant, err := Setup(dir, "https://mail.test/", "mail-test", "staging")
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := readSettings(dir)
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256([]byte(cfg.Key))
	if grant != (Grant{"mail-test", "staging", hex.EncodeToString(digest[:])}) || cfg.Key == grant.KeyHash || cfg.Origin != "https://mail.test" {
		t.Fatal("unexpected grant")
	}
	if again, err := Setup(dir, cfg.Origin, "mail-test", "staging"); err != nil || grant != again {
		t.Fatal("repeated setup changed configuration")
	}
	if _, err := Setup(dir, cfg.Origin, "other", "staging"); err == nil {
		t.Fatal("reused a project key")
	}
	if _, err := Setup(dir, "https://other.test", "mail-test", "staging"); err == nil {
		t.Fatal("changed project host")
	}
	file := filepath.Join(dir, "webbuildr.json")
	if err := os.Chmod(file, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := New(dir); err == nil || strings.Contains(err.Error(), cfg.Key) {
		t.Fatal("loose file permissions")
	}
	linkDir := privateDir(t)
	if err := os.Chmod(file, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(file, filepath.Join(linkDir, "webbuildr.json")); err != nil {
		t.Fatal(err)
	}
	if _, err := New(linkDir); err == nil {
		t.Fatal("followed configuration symlink")
	}
}

func TestAndroidRegistration(t *testing.T) {
	for _, token := range []string{"", "bad token", "a\nb", "é", "abc\x7f", strings.Repeat("a", 2049)} {
		if (Registration{Platform: Android, Token: token}).Valid() {
			t.Error("accepted malformed Android token")
		}
	}
	if (Registration{Platform: Android, Token: "Aa:B", Sandbox: true}).Valid() {
		t.Error("accepted an Android sandbox")
	}
	if !(Registration{Platform: Android, Token: strings.Repeat("!~", 1024)}).Valid() {
		t.Error("rejected a valid Android token")
	}
}

func TestOlderWebbuildrOnlyOffersLiveForAndroid(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"version":1,"live":true,"apns":{"production":true,"sandbox":false}}`)
	}))
	defer srv.Close()
	dir := privateDir(t)
	if _, err := Setup(dir, srv.URL, "app_123", "production"); err != nil {
		t.Fatal(err)
	}
	w, err := New(dir)
	if err != nil {
		t.Fatal(err)
	}
	if w.Available(t.Context(), Registration{Platform: Android, Token: "Aa:B"}) || !w.Available(t.Context(), Registration{Platform: Live}) {
		t.Error("an older project should still support live events without Android push")
	}
}

func TestWebbuildrRequests(t *testing.T) {
	dir := privateDir(t)
	var grant Grant
	expiry := time.Now().Add(2 * time.Minute).UTC().Truncate(time.Millisecond)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Host, "mailcatcher.localhost:") {
			t.Error("unexpected host")
		}
		digest := sha256.Sum256([]byte(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")))
		if hex.EncodeToString(digest[:]) != grant.KeyHash {
			t.Error("invalid credential")
		}
		if r.Method == "POST" && r.Header.Get("Content-Type") != "application/json" {
			t.Error("missing JSON content type")
		}
		switch r.Method + " " + r.URL.Path {
		case "GET /_ve/notify/v1/capabilities":
			io.WriteString(w, `{"version":1,"live":true,"android":true,"apns":{"production":false,"sandbox":true}}`)
		case "POST /_ve/notify/v1/publish":
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			want := map[string]any{"installationId": deviceID, "messageId": "123_abc", "expiresAt": expiry.Format("2006-01-02T15:04:05.000Z"), "delivery": "live"}
			if body["delivery"] == "apns" {
				want["delivery"] = "apns"
				want["token"] = strings.Repeat("ab", 32)
				want["sandbox"] = true
			} else if body["delivery"] == "android" {
				want["delivery"] = "android"
				want["token"] = "CaseSensitive:AB_ca-12"
			}
			if !reflect.DeepEqual(body, want) {
				t.Error("unexpected fields in notification")
			}
			io.WriteString(w, `{"accepted":true}`)
		case "POST /_ve/notify/v1/wait":
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			if body["installationId"] != deviceID || body["waitSeconds"] != float64(15) {
				t.Error("wrong feed")
			}
			if body["after"] == cursor {
				io.WriteString(w, `{"cursor":"`+cursor+`","messageIds":[]}`)
			} else {
				if _, supplied := body["after"]; supplied {
					t.Error("sent blank cursor")
				}
				io.WriteString(w, `{"cursor":"`+cursor+`","messageIds":["123_abc"]}`)
			}
		default:
			t.Error("unexpected request")
		}
	}))
	defer srv.Close()
	var err error
	grant, err = Setup(dir, strings.Replace(srv.URL, "127.0.0.1", "mailcatcher.localhost", 1), "app_123", "production")
	if err != nil {
		t.Fatal(err)
	}
	caps, err := Check(t.Context(), dir)
	if err != nil || !caps.Live || !caps.Android || !caps.APNs.Sandbox || caps.APNs.Production {
		t.Fatal("capability mismatch", err)
	}
	w, err := New(dir)
	if err != nil {
		t.Fatal(err)
	}
	if w.Available(t.Context(), Registration{Platform: APNs, Token: strings.Repeat("ab", 32)}) {
		t.Fatal("production APNs should be disabled")
	}
	for _, r := range []Registration{
		{Platform: Live},
		{Platform: APNs, Token: strings.Repeat("ab", 32), Sandbox: true},
		{Platform: Android, Token: "CaseSensitive:AB_ca-12"},
	} {
		if !w.Available(t.Context(), r) {
			t.Fatal("missing capability")
		}
		if err := w.Send(t.Context(), r, strings.ToUpper(deviceID), "123_abc", expiry); err != nil {
			t.Fatal(err)
		}
	}
	first, err := w.Wait(t.Context(), deviceID, "")
	if err != nil || first.Cursor != cursor || !reflect.DeepEqual(first.MessageIDs, []string{"123_abc"}) {
		t.Fatal("missing live event", err)
	}
	end, err := w.Wait(t.Context(), deviceID, first.Cursor)
	if err != nil || end.Cursor != cursor || len(end.MessageIDs) != 0 {
		t.Fatal("cursor lost on timeout", err)
	}
}

func TestRetryOnlyOnExplicitTemporaryRejection(t *testing.T) {
	for _, tc := range []struct {
		status int
		header string
		delay  time.Duration
	}{
		{429, "60", time.Minute}, {503, "10", 10 * time.Second},
		{410, "10", 0}, {422, "10", 0}, {503, "", 0}, {503, "-1", 0}, {503, "4294967296", 0},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Retry-After", tc.header)
			w.WriteHeader(tc.status)
		}))
		client := &webbuildr{api: srv.URL + "/", client: srv.Client()}
		err := client.Send(t.Context(), Registration{Platform: Android, Token: "Aa:B"}, deviceID, "event", time.Now().Add(time.Minute))
		srv.Close()
		after, ok := errors.AsType[RetryAfter](err)
		if err == nil || ok != (tc.delay > 0) || time.Duration(after) != tc.delay {
			t.Errorf("unexpected retry for HTTP %d with %q", tc.status, tc.header)
		}
	}
}

func TestFailureHandling(t *testing.T) {
	for _, tc := range []struct {
		status   int
		body     string
		platform string
		stale    bool
	}{
		{410, "", "apns", true}, {410, "", "live", false}, {503, "", "apns", false},
		{200, `{"accepted":false}`, "apns", false}, {401, "secret-marker", "live", false},
		{307, "", "apns", false}, {400, "", "live", false},
		{410, "", Android, true}, {422, "secret-marker", Android, false},
		{429, "", Android, false}, {503, "", Android, false},
	} {
		var calls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
			w.Header().Set("Location", "/elsewhere")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
		}))
		dir := privateDir(t)
		if _, err := Setup(dir, srv.URL, "app_123", "production"); err != nil {
			t.Fatal(err)
		}
		w, err := New(dir)
		if err != nil {
			t.Fatal(err)
		}
		tokens := map[string]string{Android: "secret-marker", APNs: strings.Repeat("ab", 32)}
		err = w.Send(t.Context(), Registration{Platform: tc.platform, Token: tokens[tc.platform]}, deviceID, "message", time.Now().Add(time.Minute))
		if err == nil || errors.Is(err, ErrUnregistered) != tc.stale || strings.Contains(err.Error(), "secret-marker") || calls.Load() != 1 {
			t.Errorf("unexpected status handling %d: %v", tc.status, err)
		}
		if tc.status == 400 {
			if _, err := w.Wait(t.Context(), deviceID, cursor); !errors.Is(err, ErrInvalidCursor) {
				t.Error("client should reset cursor")
			}
		}
		srv.Close()
	}
}

func TestRejectBadResponsesAndExpiredEvents(t *testing.T) {
	for _, body := range []string{`{}`, `{"messageIds":[],"cursor":"bad!"}`, `{"messageIds":["a/b"],"cursor":"` + cursor + `"}`, `{"messageIds":["new"],"cursor":""}`, strings.Repeat("x", 65537)} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, body) }))
		dir := privateDir(t)
		if _, err := Setup(dir, srv.URL, "app_123", "production"); err != nil {
			t.Fatal(err)
		}
		w, err := New(dir)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = w.Wait(t.Context(), deviceID, ""); err == nil {
			t.Error("accepted malformed feed")
		}
		if err = w.Send(t.Context(), Registration{Platform: "live"}, deviceID, "mid", time.Now().Add(-time.Second)); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatal("expired mail sent")
		}
		srv.Close()
	}
}

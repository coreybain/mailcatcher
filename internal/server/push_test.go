package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"mailcatcher/internal/push"
	"mailcatcher/internal/store"
)

const (
	phoneID = "ac0e7a2b-ceeb-40df-bf2a-bc56caca4401"
	otherID = "ac0e7a2b-ceeb-40df-bf2a-bc56caca4402"
	thirdID = "ac0e7a2b-ceeb-40df-bf2a-bc56caca4403"
)

type pushCall struct {
	registration          push.Registration
	installation, message string
}

type fakePush struct {
	calls       chan pushCall
	disabled    bool
	onSend      func(context.Context, pushCall) error
	onAvailable func(context.Context, push.Registration) bool
	onWait      func(context.Context, string, string) (push.Events, error)
}

func (f *fakePush) Available(ctx context.Context, registration push.Registration) bool {
	if f.onAvailable != nil {
		return f.onAvailable(ctx, registration)
	}
	return !f.disabled
}

func (f *fakePush) Wait(ctx context.Context, installationID, after string) (push.Events, error) {
	if f.onWait != nil {
		return f.onWait(ctx, installationID, after)
	}
	return push.Events{}, errors.New("unavailable")
}
func (f *fakePush) Send(ctx context.Context, r push.Registration, id, message string, expires time.Time) error {
	call := pushCall{r, id, message}
	select {
	case f.calls <- call:
	case <-ctx.Done():
		return ctx.Err()
	}
	if f.onSend != nil {
		return f.onSend(ctx, call)
	}
	return nil
}

func (f *fakePush) receive(t *testing.T) pushCall {
	t.Helper()
	select {
	case c := <-f.calls:
		return c
	case <-time.After(3 * time.Second):
		t.Fatal("missing push")
		return pushCall{}
	}
}

func (f *fakePush) quiet(t *testing.T) {
	t.Helper()
	select {
	case <-f.calls:
		t.Fatal("unexpected push")
	case <-time.After(80 * time.Millisecond):
	}
}

func pushMail(at time.Time) transfer {
	return transfer{Origin: store.Random(32), ID: store.NewID(at), CapturedAt: at, Revision: 1,
		Raw: []byte("From: contact@example.test\r\nSubject: capture\r\n\r\nPrivate body\r\n")}
}

func TestPushDefersThrottledDeliveries(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, stop := context.WithCancel(t.Context())
		defer stop()
		f := &fakePush{calls: make(chan pushCall, 12), onSend: func(_ context.Context, c pushCall) error {
			if c.message == "ok" {
				return nil
			}
			return push.RetryAfter(10 * time.Second)
		}}
		s := &Server{ctx: ctx, cfg: Config{Push: f}, deliveries: make(chan delivery, 8), pushRetries: make(chan struct{}, 2)}
		s.wg.Go(s.pushLoop)
		subCtx, revoke := context.WithCancel(ctx)
		defer revoke()
		sub := &subscription{ctx: subCtx, ID: phoneID, Registration: push.Registration{Platform: push.Android, Token: "sample"}}
		job := delivery{to: sub, messageID: "delayed", expires: time.Now().Add(maxPushAge)}
		send := func(msg string, ttl time.Duration) {
			s.deliveries <- delivery{to: sub, messageID: msg, expires: time.Now().Add(ttl)}
			synctest.Wait()
		}
		s.deliveries <- job
		first := f.receive(t)
		send("ok", time.Minute)
		if f.receive(t).message != "ok" {
			t.Fatal("retry blocked a fresh alert")
		}
		time.Sleep(9 * time.Second)
		if len(f.calls) != 0 || len(s.pushRetries) != 1 {
			t.Fatal("retried before the requested delay")
		}
		time.Sleep(4 * time.Second)
		synctest.Wait()
		if f.receive(t) != first {
			t.Fatal("retry changed destination or event")
		}
		time.Sleep(time.Minute)
		synctest.Wait()
		if len(f.calls) != 1 || f.receive(t) != first || len(s.pushRetries) != 0 {
			t.Fatal("expected exactly two retries")
		}
		send("expired", 5*time.Second)
		if len(s.pushRetries) != 0 {
			t.Fatal("scheduled a retry past expiry")
		}
		send("cancelled", time.Minute)
		revoke()
		synctest.Wait()
		time.Sleep(time.Minute)
		if len(f.calls) != 2 || len(s.pushRetries) != 0 {
			t.Fatal("a revoked installation retained pending work")
		}
	})
}

func TestPushRegistrationAccessAndValidation(t *testing.T) {
	f := &fakePush{calls: make(chan pushCall, 8)}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	a, b, u := home.pair(t, "reader"), home.pair(t, "reader"), home.pair(t, "uploader")
	r := push.Registration{Platform: "live"}
	path := "push/" + phoneID
	home.request(t, "PUT", path, "", r, 401, nil)
	home.request(t, "PUT", path, u.Token, r, 403, nil)
	home.request(t, "DELETE", path, u.Token, nil, 403, nil)
	home.request(t, "PUT", "push/not-an-id", a.Token, r, 400, nil)
	for _, bad := range []push.Registration{
		{Platform: "unknown", Token: "fake"},
		{Platform: "apns", Token: "aabb"},
		{Platform: "apns", Token: strings.Repeat("z", 64)},
		{Platform: "apns", Token: strings.Repeat("a", 62)},
		{Platform: "apns", Token: strings.Repeat("a", 65)},
		{Platform: "apns", Token: strings.Repeat("a", 202)},
		{Platform: "live", Token: "unexpected"},
		{Platform: "live", Sandbox: true},
		{Platform: push.Android},
		{Platform: push.Android, Token: "test", Sandbox: true},
		{Platform: push.Android, Token: "a b"},
		{Platform: push.Android, Token: "\ttest"},
		{Platform: push.Android, Token: "nón-ascii"},
		{Platform: push.Android, Token: strings.Repeat("a", 2049)},
		{Platform: "fcm", Token: "obsolete"},
	} {
		home.request(t, "PUT", path, a.Token, bad, 400, nil)
	}
	var result struct{ Registered bool }
	home.request(t, "PUT", path, a.Token, r, 200, &result)
	if !result.Registered {
		t.Fatal("missing registration acknowledgement")
	}
	home.request(t, "PUT", path, b.Token, r, 403, nil)
	home.request(t, "DELETE", "push/"+strings.ToUpper(phoneID), b.Token, nil, 403, nil)
	home.request(t, "DELETE", path, home.owner, nil, 403, nil)
	home.request(t, "PUT", "push/"+otherID, home.owner, push.Registration{Platform: "apns", Token: strings.Repeat("a", 200)}, 200, nil)
	home.request(t, "GET", "push/"+otherID+"/events", home.owner, nil, 404, nil)
	home.request(t, "DELETE", "push/"+otherID, home.owner, nil, 204, nil)
	for _, token := range []string{"!", strings.Repeat("&", 2048)} {
		home.request(t, "PUT", "push/"+otherID, home.owner, push.Registration{Platform: push.Android, Token: token}, 200, nil)
	}
	home.request(t, "DELETE", "push/"+otherID, home.owner, nil, 204, nil)

	cfg := home.cfg
	home.stop()
	cfg.Push = &fakePush{disabled: true}
	home = start(t, cfg)
	home.request(t, "PUT", path, a.Token, r, 503, nil)
	home.request(t, "DELETE", path, a.Token, nil, 204, nil)
	home.request(t, "DELETE", path, a.Token, nil, 204, nil)
	box := start(t, Config{Name: "Listener", Push: f})
	box.request(t, "PUT", path, box.owner, r, 404, nil)
}

func TestLiveSubscriptionsAndEvents(t *testing.T) {
	var capabilities, waits atomic.Int32
	next := store.Random(24)
	stale, offline := store.Random(24), store.Random(24)
	f := &fakePush{calls: make(chan pushCall, 4)}
	f.onAvailable = func(_ context.Context, _ push.Registration) bool {
		capabilities.Add(1)
		return true
	}
	f.onWait = func(ctx context.Context, id, after string) (push.Events, error) {
		waits.Add(1)
		if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > 20*time.Second {
			t.Error("missing poll deadline")
		}
		switch after {
		case "":
			return push.Events{Cursor: next, MessageIDs: []string{id}}, nil
		case next:
			return push.Events{Cursor: next}, nil
		case stale:
			return push.Events{}, fmt.Errorf("provider: %w", push.ErrInvalidCursor)
		case offline:
			return push.Events{}, errors.New("provider unavailable")
		default:
			t.Error("cursor changed in transit")
			return push.Events{}, nil
		}
	}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	phone, other, uploader := home.pair(t, "reader"), home.pair(t, "reader"), home.pair(t, "uploader")
	route := "push/" + strings.ToUpper(phoneID)
	events := route + "/events"
	home.request(t, "GET", events, phone.Token, nil, 404, nil)
	home.request(t, "PUT", route, phone.Token, object{"platform": "live"}, 200, nil)
	home.request(t, "PUT", "push/"+otherID, home.owner, object{"platform": "live"}, 200, nil)
	home.request(t, "POST", "upload", uploader.Token, pushMail(time.Now()), 200, nil)
	got := map[string]bool{}
	for range 2 {
		call := f.receive(t)
		if call.registration != (push.Registration{Platform: "live"}) {
			t.Fatal("expected tokenless registration")
		}
		got[call.installation] = true
	}
	if !got[phoneID] || !got[otherID] {
		t.Fatal("one tokenless installation replaced another", got)
	}
	home.request(t, "GET", events, "", nil, 401, nil)
	home.request(t, "GET", events, other.Token, nil, 403, nil)
	home.request(t, "GET", events, home.owner, nil, 403, nil)
	home.request(t, "GET", events, uploader.Token, nil, 403, nil)
	home.request(t, "GET", "push/not-an-id/events", phone.Token, nil, 400, nil)
	for _, bad := range []string{"short", strings.Repeat("a", 33), strings.Repeat("+", 32), next + "&after=" + next} {
		home.request(t, "GET", events+"?after="+bad, phone.Token, nil, 400, nil)
	}
	if waits.Load() != 0 {
		t.Fatal("unauthorized or malformed poll reached provider")
	}
	var page push.Events
	home.request(t, "GET", events, phone.Token, nil, 200, &page)
	if len(page.MessageIDs) != 1 || page.MessageIDs[0] != phoneID || page.Cursor != next {
		t.Fatal("wrong events page", page)
	}
	page = push.Events{}
	home.request(t, "GET", events+"?after="+url.QueryEscape(next), phone.Token, nil, 200, &page)
	if page.MessageIDs == nil || len(page.MessageIDs) != 0 || page.Cursor != next {
		t.Fatal("empty event page must include an array and cursor")
	}
	home.request(t, "GET", events+"?after="+stale, phone.Token, nil, 400, nil)
	home.request(t, "GET", events+"?after="+offline, phone.Token, nil, 503, nil)
	home.request(t, "GET", "push/"+otherID+"/events", home.owner, nil, 200, &page)
	if len(page.MessageIDs) != 1 || page.MessageIDs[0] != otherID {
		t.Fatal("owner received the wrong installation's events")
	}
	if capabilities.Load() != 2 || waits.Load() != 5 {
		t.Fatal("unexpected provider requests", capabilities.Load(), waits.Load())
	}
}

func TestAndroidSwitchesInPlace(t *testing.T) {
	var enabled atomic.Bool
	polling := make(chan struct{}, 1)
	canceled := make(chan struct{})
	f := &fakePush{calls: make(chan pushCall, 4)}
	f.onAvailable = func(_ context.Context, r push.Registration) bool {
		return r.Platform == push.Live || enabled.Load()
	}
	f.onWait = func(ctx context.Context, _, after string) (push.Events, error) {
		if after == "" {
			polling <- struct{}{}
			<-ctx.Done()
			return push.Events{MessageIDs: []string{"late"}}, nil
		}
		return push.Events{Cursor: after}, nil
	}
	f.onSend = func(ctx context.Context, c pushCall) error {
		if c.registration.Platform == push.Android {
			<-ctx.Done()
			close(canceled)
			return push.ErrUnregistered
		}
		return nil
	}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	reader := home.pair(t, "reader")
	path := "push/" + phoneID
	events := path + "/events"
	live := push.Registration{Platform: push.Live}
	native := push.Registration{Platform: push.Android, Token: "MiXeD-Case_android:Opaque_1234"}
	home.request(t, "PUT", path, reader.Token, live, 200, nil)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	poll := asyncPushRequest(t, ctx, home, reader.Token, "GET", events, "")
	select {
	case <-polling:
	case <-ctx.Done():
		t.Fatal("live poll did not start")
	}
	// A failed switch must preserve the ongoing live poll and its binding.
	var unavailable json.RawMessage
	home.request(t, "PUT", path, reader.Token, native, 503, &unavailable)
	home.request(t, "GET", events, reader.Token, nil, 429, nil)
	enabled.Store(true)
	var response, devices json.RawMessage
	home.request(t, "PUT", path, reader.Token, native, 200, &response)
	home.request(t, "GET", "devices", reader.Token, nil, 200, &devices)
	for _, data := range []json.RawMessage{unavailable, response, devices} {
		if bytes.Contains(data, []byte(native.Token)) {
			t.Fatal("registration token exposed in response")
		}
	}
	if status := <-poll; status != 404 {
		t.Fatalf("old live poll returned %d", status)
	}
	home.request(t, "GET", events, reader.Token, nil, 404, nil)
	home.queuePush("native", time.Now())
	if call := f.receive(t); call != (pushCall{native, phoneID, "native"}) {
		t.Fatal("wrong Android destination or changed token")
	}
	home.request(t, "PUT", path, reader.Token, live, 200, nil)
	select {
	case <-canceled:
	case <-ctx.Done():
		t.Fatal("old Android delivery still active")
	}
	home.request(t, "GET", events+"?after="+store.Random(24), reader.Token, nil, 200, nil)
	home.queuePush("live", time.Now())
	if call := f.receive(t); call != (pushCall{live, phoneID, "live"}) {
		t.Fatal("live registration did not replace native")
	}
	f.quiet(t)
}

func TestAndroidTokenOwnershipAndRevocation(t *testing.T) {
	f := &fakePush{calls: make(chan pushCall, 8)}
	home := start(t, Config{Name: "Relay", Relay: true, Push: f})
	a, b := home.pair(t, "reader"), home.pair(t, "reader")
	first := push.Registration{Platform: push.Android, Token: "Opaque:ABC-123"}
	second := push.Registration{Platform: push.Android, Token: strings.ToLower(first.Token)}
	home.request(t, "PUT", "push/"+phoneID, a.Token, first, 200, nil)
	home.request(t, "PUT", "push/"+phoneID, b.Token, second, 403, nil)
	home.request(t, "PUT", "push/"+otherID, a.Token, second, 200, nil)
	home.request(t, "PUT", "push/"+thirdID, b.Token, first, 200, nil)
	home.request(t, "DELETE", "push/"+thirdID, a.Token, nil, 403, nil)
	cfg := home.cfg
	home.stop()
	raw, err := os.ReadFile(filepath.Join(cfg.Dir, "inbox.db"))
	if err != nil || bytes.Contains(raw, []byte(first.Token)) || bytes.Contains(raw, []byte(second.Token)) {
		t.Fatal("Android registration tokens must be encrypted", err)
	}
	home = start(t, cfg)
	home.queuePush("first", time.Now())
	got := map[string]push.Registration{}
	for range 2 {
		call := f.receive(t)
		got[call.installation] = call.registration
	}
	if got[thirdID] != first || got[otherID] != second {
		t.Fatal("Android token ownership or case was lost")
	}
	f.quiet(t)
	home.request(t, "DELETE", "devices/"+b.ID, home.owner, nil, 200, nil)
	home.queuePush("second", time.Now())
	if call := f.receive(t); call.installation != otherID {
		t.Fatal("revoked Android subscription remained")
	}
	f.quiet(t)
}

// Start a request which intentionally blocks inside the fake provider. No
// testing methods run on the client goroutine, including after cancellation.
func asyncPushRequest(t *testing.T, ctx context.Context, home *instance, token, method, path, body string) <-chan int {
	t.Helper()
	r, err := http.NewRequestWithContext(ctx, method, home.url+"/v1/"+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("Authorization", "Bearer "+token)
	status := make(chan int, 1)
	go func() {
		resp, err := client.Do(r)
		if err != nil {
			status <- 0
			return
		}
		resp.Body.Close()
		status <- resp.StatusCode
	}()
	return status
}

func TestLivePollCancellation(t *testing.T) {
	for _, action := range []string{"disconnect", "delete", "replace", "revoke"} {
		t.Run(action, func(t *testing.T) {
			started := make(chan struct{}, 1)
			stopped := make(chan struct{}, 1)
			f := &fakePush{onWait: func(ctx context.Context, _, _ string) (push.Events, error) {
				started <- struct{}{}
				<-ctx.Done()
				stopped <- struct{}{}
				// Even an uncooperative provider cannot return stale events.
				return push.Events{MessageIDs: []string{"late"}}, nil
			}}
			home := start(t, Config{Name: "Home", Relay: true, Push: f})
			reader := home.pair(t, "reader")
			path := "push/" + phoneID
			home.request(t, "PUT", path, reader.Token, object{"platform": "live"}, 200, nil)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			result := asyncPushRequest(t, ctx, home, reader.Token, "GET", path+"/events", "")
			select {
			case <-started:
			case <-time.After(2 * time.Second):
				t.Fatal("wait did not start")
			}
			home.request(t, "GET", path+"/events", reader.Token, nil, 429, nil)
			home.request(t, "GET", "messages", reader.Token, nil, 200, nil)
			want := 404
			switch action {
			case "disconnect":
				cancel()
				want = 0
			case "delete":
				home.request(t, "DELETE", path, reader.Token, nil, 204, nil)
			case "replace":
				home.request(t, "PUT", path, reader.Token, push.Registration{Platform: "apns", Token: strings.Repeat("b", 64)}, 200, nil)
			case "revoke":
				home.request(t, "DELETE", "devices/"+reader.ID, home.owner, nil, 200, nil)
				want = 401
			}
			select {
			case <-stopped:
			case <-time.After(2 * time.Second):
				t.Fatal("wait did not stop")
			}
			if status := <-result; status != want {
				t.Fatalf("got %d, want %d", status, want)
			}
			eventually(t, func() bool {
				home.mu.Lock()
				defer home.mu.Unlock()
				return len(home.polling) == 0
			})
		})
	}
}

func TestPushRegistrationRechecksGrantAfterCapabilityRequest(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	f := &fakePush{onAvailable: func(ctx context.Context, _ push.Registration) bool {
		close(started)
		select {
		case <-ctx.Done():
			return false
		case <-release:
			return true
		}
	}}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	reader := home.pair(t, "reader")
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	result := asyncPushRequest(t, ctx, home, reader.Token, "PUT", "push/"+phoneID, "{\"platform\":\"live\"}")
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("registration did not check provider capabilities")
	}
	revocation := asyncPushRequest(t, ctx, home, home.owner, "DELETE", "devices/"+reader.ID, "")
	if status := <-revocation; status != 200 {
		t.Fatalf("provider held the server lock during registration, revocation status %d", status)
	}
	close(release)
	if status := <-result; status != 401 {
		t.Fatalf("grant revoked during capability check, got %d", status)
	}
	home.request(t, "GET", "push/"+phoneID+"/events", home.owner, nil, 404, nil)
}

func TestPushStartupMigration(t *testing.T) {
	f := &fakePush{calls: make(chan pushCall, 4)}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	grant := digest(home.owner)
	legacy := map[string]*subscription{
		phoneID: {ID: strings.ToUpper(phoneID), Grant: grant, Registration: push.Registration{Platform: "apns", Token: strings.Repeat("a", 64)}},
		otherID: {ID: otherID, Grant: grant, Registration: push.Registration{Platform: "fcm", Token: "obsolete"}},
	}
	if err := home.db.Save("subscriptions", legacy); err != nil {
		t.Fatal(err)
	}
	cfg := home.cfg
	home.stop()
	home = start(t, cfg)
	var saved map[string]*subscription
	if err := home.db.Load("subscriptions", &saved); err != nil {
		t.Fatal(err)
	}
	if len(saved) != 1 || saved[phoneID] == nil || saved[phoneID].ID != phoneID {
		t.Fatal("migration did not persist canonical UUID and remove obsolete token")
	}
	home.queuePush("m1", time.Now())
	if call := f.receive(t); call.installation != phoneID {
		t.Fatal("expected canonical installation ID")
	}
	f.quiet(t)
}

func TestPushOnlyForFirstNewUpload(t *testing.T) {
	f := &fakePush{calls: make(chan pushCall, 32)}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	reader, uploader := home.pair(t, "reader"), home.pair(t, "uploader")
	r := push.Registration{Platform: "apns", Token: strings.Repeat("de", 32)}
	before := pushMail(time.Now().UTC().Add(-time.Second))
	home.request(t, "PUT", "push/"+phoneID, reader.Token, r, 200, nil)
	home.request(t, "POST", "upload", uploader.Token, before, 200, nil)
	// A recent capture first sent as part of a pairing backfill is history.
	box := start(t, Config{Name: "Source"})
	send(t, box.SMTPAddress(), "backfill")
	relay := upstream{URL: home.url, Token: uploader.Token}
	if err := box.db.QueueAll(relay); err != nil {
		t.Fatal(err)
	}
	queued, err := box.db.Next()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := box.db.Tags(queued.Message.ID, "", []string{"updated"}, true); err != nil {
		t.Fatal(err)
	}
	if _, err := box.drain(t.Context(), relay); err != nil {
		t.Fatal(err)
	}
	f.quiet(t)

	// Simulate an installation which was registered before the age cutoff.
	home.mu.Lock()
	home.subscriptions[phoneID].Since = time.Now().Add(-time.Hour)
	home.mu.Unlock()
	home.request(t, "POST", "upload", uploader.Token, pushMail(time.Now().Add(-6*time.Minute)), 200, nil)
	f.quiet(t)
	fresh := pushMail(time.Now().UTC())
	done := make(chan error, 10)
	for range 10 {
		go func() { _, err := relay.request(t.Context(), "/v1/upload", fresh, nil); done <- err }()
	}
	for range 10 {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	if call := f.receive(t); call != (pushCall{r, phoneID, fresh.ID}) {
		t.Fatal("wrong installation or message")
	}
	fresh.Revision++
	fresh.Tags = []string{"listener"}
	home.request(t, "POST", "upload", uploader.Token, fresh, 200, nil)
	home.request(t, "PATCH", "messages/"+fresh.ID, reader.Token, object{"tags": []string{"phone"}}, 200, nil)
	f.quiet(t)
	cfg := home.cfg
	home.stop()
	data, err := os.ReadFile(filepath.Join(cfg.Dir, "inbox.db"))
	if err != nil || bytes.Contains(data, []byte(r.Token)) || bytes.Contains(data, []byte(phoneID)) {
		t.Fatal("push bindings must be encrypted at rest", err)
	}
	home = start(t, cfg)
	home.request(t, "POST", "upload", uploader.Token, fresh, 200, nil)
	another := pushMail(time.Now().UTC())
	home.request(t, "POST", "upload", uploader.Token, another, 200, nil)
	if call := f.receive(t); call.message != another.ID {
		t.Fatal("delivery replayed after restart")
	}
	f.quiet(t)
}

func TestPushTokenMoveAndRevocation(t *testing.T) {
	f := &fakePush{calls: make(chan pushCall, 8)}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	a, b, u := home.pair(t, "reader"), home.pair(t, "reader"), home.pair(t, "uploader")
	r := push.Registration{Platform: "apns", Token: strings.Repeat("ab", 32)}
	home.request(t, "PUT", "push/"+phoneID, a.Token, r, 200, nil)
	r.Token = strings.ToUpper(r.Token)
	home.request(t, "PUT", "push/"+otherID, b.Token, r, 200, nil)
	home.request(t, "PUT", "push/"+otherID, b.Token, r, 200, nil)
	r.Sandbox = true
	home.request(t, "PUT", "push/"+thirdID, a.Token, r, 200, nil)
	home.request(t, "POST", "upload", u.Token, pushMail(time.Now()), 200, nil)
	got := make(map[string]bool)
	for range 2 {
		call := f.receive(t)
		got[call.installation] = call.registration.Sandbox
	}
	if len(got) != 2 || !got[thirdID] || got[otherID] {
		t.Fatal("incorrect token deduplication", got)
	}
	if _, ok := got[otherID]; !ok {
		t.Fatal("token did not move to new installation")
	}
	f.quiet(t)
	home.request(t, "DELETE", "devices/"+b.ID, home.owner, nil, 200, nil)
	cfg := home.cfg
	home.stop()
	home = start(t, cfg)
	home.request(t, "POST", "upload", u.Token, pushMail(time.Now()), 200, nil)
	if call := f.receive(t); call.installation != thirdID {
		t.Fatal("revoked device still receiving push")
	}
	f.quiet(t)
}

func TestStalePushResponseDoesNotDeleteReplacement(t *testing.T) {
	for _, platform := range []string{push.APNs, push.Android} {
		t.Run(platform, func(t *testing.T) { testStalePushReplacement(t, platform) })
	}
}

func testStalePushReplacement(t *testing.T, platform string) {
	canceled := make(chan struct{})
	f := &fakePush{calls: make(chan pushCall, 4), onSend: func(ctx context.Context, c pushCall) error {
		if c.registration.Token == strings.Repeat("a", 64) {
			<-ctx.Done()
			close(canceled)
			return push.ErrUnregistered
		}
		return fmt.Errorf("provider: %w", push.ErrUnregistered)
	}}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	r := push.Registration{Platform: platform, Token: strings.Repeat("a", 64)}
	home.request(t, "PUT", "push/"+phoneID, home.owner, r, 200, nil)
	home.queuePush("old", time.Now())
	f.receive(t)
	r.Token = strings.Repeat("b", 64)
	home.request(t, "PUT", "push/"+phoneID, home.owner, r, 200, nil)
	select {
	case <-canceled:
	case <-time.After(2 * time.Second):
		t.Fatal("old registration was not canceled")
	}
	home.queuePush("new", time.Now())
	if call := f.receive(t); call.registration.Token != r.Token {
		t.Fatal("wrong token")
	}
	eventually(t, func() bool {
		home.mu.Lock()
		defer home.mu.Unlock()
		return len(home.subscriptions) == 0
	})
	home.queuePush("again", time.Now())
	f.quiet(t)
}

func TestPushQueueDoesNotBlockMailAndCancelsOnRevoke(t *testing.T) {
	stopped := make(chan struct{}, 4)
	f := &fakePush{calls: make(chan pushCall, 8), onSend: func(ctx context.Context, _ pushCall) error {
		<-ctx.Done()
		stopped <- struct{}{}
		return ctx.Err()
	}}
	home := start(t, Config{Name: "Home", Relay: true, Push: f})
	reader, uploader := home.pair(t, "reader"), home.pair(t, "uploader")
	home.request(t, "PUT", "push/"+phoneID, reader.Token,
		push.Registration{Platform: "live"}, 200, nil)
	for range 4 {
		home.queuePush("in-flight", time.Now())
		f.receive(t)
	}
	for range cap(home.deliveries) {
		home.queuePush("queued", time.Now())
	}
	// No worker or queue slot is available. Upload must still commit.
	relay := upstream{URL: home.url, Token: uploader.Token}
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	msg := pushMail(time.Now())
	status, err := relay.request(ctx, "/v1/upload", msg, nil)
	if err != nil || status != 200 {
		t.Fatalf("full notification queue blocked upload: %d %v", status, err)
	}
	if _, err := home.db.Detail(msg.ID, ""); err != nil {
		t.Fatal("capture lost when push queue was full", err)
	}
	home.request(t, "DELETE", "devices/"+reader.ID, home.owner, nil, 200, nil)
	eventually(t, func() bool { return len(stopped) == 4 && len(home.deliveries) == 0 })
	f.quiet(t)
}

func TestStatusForShortLivedNotifications(t *testing.T) {
	box := start(t, Config{Name: "Short", Relay: true, Retention: 90 * time.Second})
	var status struct{ RetentionSeconds int }
	box.request(t, "GET", "status", box.owner, nil, 200, &status)
	if status.RetentionSeconds != 90 {
		t.Fatal("alert targets need the actual retention window")
	}
}

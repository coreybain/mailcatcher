package server

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/smtp"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
	"mailcatcher/internal/update"
)

type instance struct {
	*Server
	stop func()
	url  string
}

func start(t *testing.T, cfg Config) *instance {
	t.Helper()
	if cfg.Dir == "" {
		cfg.Dir = filepath.Join(t.TempDir(), "data")
	}
	if cfg.HTTP == "" {
		cfg.HTTP = "127.0.0.1:0"
	}
	if cfg.SMTP == "" {
		cfg.SMTP = "127.0.0.1:0"
	}
	s, err := Open(cfg)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() { done <- s.Serve(ctx) }()
	stop := sync.OnceFunc(func() {
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Errorf("serve: %v", err)
			}
		case <-time.After(6 * time.Second):
			t.Error("shutdown timed out")
		}
	})
	t.Cleanup(stop)
	return &instance{s, stop, "http://" + s.Address()}
}

func (i *instance) request(t *testing.T, method, path, token string, body any, status int, dst any) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatal(err)
		}
	}
	r, err := http.NewRequestWithContext(t.Context(), method, i.url+"/v1/"+path, &buf)
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	res, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != status {
		b, _ := io.ReadAll(res.Body)
		t.Fatalf("%s %s got %d want %d: %.200s", method, path, res.StatusCode, status, b)
	}
	if dst != nil {
		if err = json.NewDecoder(res.Body).Decode(dst); err != nil {
			t.Fatal(err)
		}
	}
}
func (i *instance) messages(t *testing.T, token string) []model.Message {
	t.Helper()
	var page struct{ Messages []model.Message }
	i.request(t, "GET", "messages", token, nil, 200, &page)
	return page.Messages
}
func send(t *testing.T, addr, subject string) {
	t.Helper()
	data := strings.Join([]string{"From: Dev <dev@example.test>", "To: alex@example.test", "Date: Tue, 1 Dec 2026 02:05:06 +0000", "Message-ID: <abc@example.test>", "Subject: " + subject, "X-Mailcatcher-Project: Harbour", "X-Mailcatcher-Tags: checkout, Variant-A", "X-Mailcatcher-Run: fake", "X-Mailcatcher-Experiment: booking", "Content-Type: text/html; charset=utf-8", "", "<b>HL-2841</b> <a href=\"http://localhost:3000/view\">Booking</a>", ""}, "\r\n")
	if err := smtp.SendMail(addr, nil, "dev@example.test", []string{"alex@example.test"}, []byte(data)); err != nil {
		t.Fatal(err)
	}
}
func eventually(t *testing.T, check func() bool) {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	for !check() {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for sync")
		}
		time.Sleep(25 * time.Millisecond)
	}
}
func TestConcurrentRuns(t *testing.T) {
	host := start(t, Config{Name: "Mac"})
	var a, b struct {
		ID, Token, SMTPHost string
		SMTPPort            int
	}
	host.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "Agent A"}, 201, &a)
	host.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "Agent B"}, 201, &b)
	var state struct {
		Version    string
		ActiveRuns int
	}
	host.request(t, "GET", "status", host.owner, nil, 200, &state)
	if state.Version != update.Version || state.ActiveRuns != 2 {
		t.Fatal("wrong update preflight state", state)
	}
	send(t, host.SMTPAddress(), "manual")
	send(t, fmt.Sprintf("%s:%d", a.SMTPHost, a.SMTPPort), "same receipt")
	send(t, fmt.Sprintf("%s:%d", b.SMTPHost, b.SMTPPort), "same receipt")
	all := host.messages(t, host.owner)
	if len(all) != 3 || all[2].Run != "" || all[0].RunName != "Agent B" || all[1].Run != a.ID {
		t.Fatal("incorrect project inbox")
	}
	one, two := host.messages(t, a.Token), host.messages(t, b.Token)
	if len(one) != 1 || len(two) != 1 || one[0].Run != a.ID || two[0].Run != b.ID || one[0].ID == two[0].ID {
		t.Fatal("run isolation failed")
	}
	host.request(t, "GET", "messages", "", nil, 401, nil)
	host.request(t, "GET", "messages?run="+b.ID, a.Token, nil, 403, nil)
	host.request(t, "GET", "messages/"+one[0].ID, b.Token, nil, 404, nil)
	host.request(t, "PATCH", "messages/"+one[0].ID, b.Token, object{"tags": []string{"changed"}}, 404, nil)
	host.request(t, "GET", "pair", a.Token, nil, 403, nil)
	host.request(t, "DELETE", "runs/"+b.ID, a.Token, nil, 403, nil)
	host.request(t, "DELETE", "runs/"+a.ID, a.Token, nil, 200, nil)
	host.request(t, "GET", "status", host.owner, nil, 200, &state)
	if state.ActiveRuns != 1 {
		t.Fatal("completed run retained in update preflight")
	}
	host.request(t, "GET", "messages", a.Token, nil, 401, nil)
	if len(host.messages(t, host.owner)) != 3 {
		t.Fatal("ending a run lost its email")
	}
}

type challenge struct{ ID, Code, Secret, Token string }

func (i *instance) pair(t *testing.T, role string) challenge {
	t.Helper()
	var p challenge
	i.request(t, "POST", "pair", "", object{"name": "Test " + role, "role": role}, 201, &p)
	if len(p.Code) != 6 || p.Secret == "" {
		t.Fatal("missing pairing challenge")
	}
	i.request(t, "GET", "pair/"+p.ID, p.Secret, nil, 202, nil)
	i.request(t, "POST", "pair/"+p.ID+"/approve", i.owner, object{}, 200, nil)
	i.request(t, "GET", "pair/"+p.ID, p.Secret, nil, 200, &p)
	i.request(t, "GET", "pair/"+p.ID, p.Secret, nil, 404, nil)
	if p.Token == "" {
		t.Fatal("no issued token")
	}
	return p
}
func TestRoles(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	reader, up := relay.pair(t, "reader"), relay.pair(t, "uploader")
	relay.request(t, "GET", "messages", up.Token, nil, 403, nil)
	relay.request(t, "GET", "pair", up.Token, nil, 403, nil)
	relay.request(t, "POST", "upload", reader.Token, object{}, 403, nil)
	relay.request(t, "GET", "messages", reader.Token, nil, 200, nil)
	relay.request(t, "DELETE", "devices/"+reader.ID, relay.owner, nil, 200, nil)
	relay.request(t, "GET", "messages", reader.Token, nil, 401, nil)
	host := start(t, Config{Name: "Mac"})
	host.request(t, "POST", "listener/pair", host.owner, object{"url": "http://example.test"}, 400, nil)
}

func TestOfflineRelayAndRestart(t *testing.T) {
	relay := start(t, Config{Name: "Home", Relay: true})
	workstation := start(t, Config{Name: "Linux 01"})
	reader := relay.pair(t, "reader")
	send(t, workstation.SMTPAddress(), "before pairing")
	var p challenge
	pair := func() {
		workstation.request(t, "POST", "listener/pair", workstation.owner, object{"url": relay.url}, 200, &p)
		if p.Secret != "" || len(p.Code) != 6 {
			t.Fatal("listener challenge should only expose code and request id")
		}
		relay.request(t, "POST", "pair/"+p.ID+"/approve", reader.Token, object{}, 200, nil)
	}
	pair()
	eventually(t, func() bool { return len(relay.messages(t, reader.Token)) == 1 })
	rc, wc := relay.cfg, workstation.cfg
	rc.HTTP = relay.Address()
	relay.stop()
	send(t, workstation.SMTPAddress(), "offline")
	if workstation.db.Pending() != 1 {
		t.Fatal("local queue lost mail")
	}
	workstation.stop()
	relay = start(t, rc)
	workstation = start(t, wc)
	eventually(t, func() bool { return len(relay.messages(t, reader.Token)) == 2 && workstation.db.Pending() == 0 })
	msg := relay.messages(t, reader.Token)[0]
	if msg.Subject != "offline" || msg.Workstation != "Linux 01" || msg.Project != "Harbour" || msg.Run != "" {
		t.Fatal("incorrect provenance")
	}
	workstation.request(t, "PATCH", "messages/"+msg.ID, workstation.owner, object{"tags": []string{"Compared"}}, 200, nil)
	eventually(t, func() bool { return slices.Equal(relay.messages(t, reader.Token)[0].Tags, []string{"compared"}) })
	workstation.stop()
	var detail model.Message
	relay.request(t, "GET", "messages/"+msg.ID, reader.Token, nil, 200, &detail)
	if !strings.Contains(detail.HTML, "HL-2841") || len(detail.Links) != 1 || len(detail.Parts) == 0 || !strings.Contains(detail.Source, "Variant-A") {
		t.Fatal("missing message after workstation stopped")
	}
	var status struct{ Workstations []Device }
	relay.request(t, "GET", "status", reader.Token, nil, 200, &status)
	if len(status.Workstations) != 1 || status.Workstations[0].LastSync == "" || status.Workstations[0].LastSeen == "" {
		t.Fatal("missing heartbeat")
	}
}

func TestReapproveAndDisconnect(t *testing.T) {
	home := start(t, Config{Name: "Relay", Relay: true})
	box := start(t, Config{Name: "Laptop"})
	begin := func() string {
		var p challenge
		box.request(t, "POST", "listener/pair", box.owner, object{"url": home.url}, 200, &p)
		return p.ID
	}
	state := func(want string) bool {
		var result struct{ RelayState string }
		box.request(t, "GET", "status", box.owner, nil, 200, &result)
		return result.RelayState == want
	}
	approve := func() string {
		id := begin()
		home.request(t, "POST", "pair/"+id+"/approve", home.owner, object{}, 200, nil)
		eventually(t, func() bool { return state("connected") && box.db.Pending() == 0 })
		return id
	}
	send(t, box.SMTPAddress(), "First")
	id := approve()
	first := home.messages(t, home.owner)[0]
	home.request(t, "DELETE", "devices/"+id, home.owner, nil, 200, nil)
	send(t, box.SMTPAddress(), "Second")
	eventually(t, func() bool { return state("revoked") })
	// Expire a pending replacement request, then try again without a restart.
	abandoned := begin()
	home.mu.Lock()
	home.requests[abandoned].until = time.Now().Add(-time.Second)
	home.mu.Unlock()
	eventually(t, func() bool { return state("expired") })
	box.request(t, "PATCH", "messages/"+first.ID, box.owner, object{"tags": []string{"keep-this"}}, 200, nil)
	approve()
	got := home.messages(t, home.owner)
	if len(got) != 2 || got[0].Subject != "Second" || !slices.Equal(got[1].Tags, []string{"keep-this"}) {
		t.Fatal("reapproval lost queued mail or edits")
	}
	box.request(t, "DELETE", "listener/pair", box.owner, nil, 200, nil)
	if !state("off") {
		t.Fatal("still paired")
	}
	send(t, box.SMTPAddress(), "Third")
	cfg := box.cfg
	box.stop()
	box = start(t, cfg)
	if !state("off") || len(box.messages(t, box.owner)) != 3 || box.db.Pending() != 0 {
		t.Fatal("disconnect did not persist")
	}
	begin()
	box.request(t, "DELETE", "listener/pair", box.owner, nil, 200, nil)
	if !state("off") {
		t.Fatal("pending request survived disconnect")
	}
}

func TestRejectedUploadDoesNotBlockQueue(t *testing.T) {
	home := start(t, Config{Name: "Relay", Relay: true})
	box := start(t, Config{Name: "Laptop"})
	grant := home.pair(t, "uploader")
	relay := upstream{URL: home.url, Token: grant.Token}
	send(t, box.SMTPAddress(), "First")
	send(t, box.SMTPAddress(), "Next")
	if err := box.db.QueueAll(relay); err != nil {
		t.Fatal(err)
	}
	first, err := box.db.Next()
	if err != nil {
		t.Fatal(err)
	}
	// This item has a different owner at the relay. Preserve both copies.
	if err = home.db.Insert(first.Message, "elsewhere", 1, false); err != nil {
		t.Fatal(err)
	}
	if _, err = box.drain(t.Context(), relay); err != nil {
		t.Fatal(err)
	}
	msgs := home.messages(t, home.owner)
	if len(msgs) != 2 || msgs[0].Subject != "Next" || box.db.Pending() != 1 {
		t.Fatal("one conflict blocked unrelated mail")
	}
	var status struct{ Workstations []Device }
	home.request(t, "GET", "status", home.owner, nil, 200, &status)
	if len(status.Workstations) != 1 || status.Workstations[0].Pending != 1 || status.Workstations[0].LastSync != "" {
		t.Fatal("relay did not report the backlog")
	}
}

func TestExpiredBeforeUpload(t *testing.T) {
	home := start(t, Config{Name: "Relay", Relay: true, Retention: time.Hour})
	box := start(t, Config{Name: "Laptop"})
	grant := home.pair(t, "uploader")
	relay := upstream{URL: home.url, Token: grant.Token}
	at := time.Now().Add(-2 * time.Hour)
	if err := box.db.Insert(&model.Message{ID: store.NewID(at), CapturedAt: at}, "", 1, true); err != nil {
		t.Fatal(err)
	}
	if _, err := box.drain(t.Context(), relay); err != nil {
		t.Fatal(err)
	}
	var status struct{ Workstations []Device }
	home.request(t, "GET", "status", home.owner, nil, 200, &status)
	if len(status.Workstations) != 1 || status.Workstations[0].ExpiredUploads != 1 || status.Workstations[0].Pending != 0 {
		t.Fatal("missing expiry report", status)
	}
	if len(home.messages(t, home.owner)) != 0 || len(box.messages(t, box.owner)) != 1 {
		t.Fatal("retention should be independent")
	}
}

func TestRetireOfflineAndRePair(t *testing.T) {
	relay := start(t, Config{Name: "Home", Relay: true})
	box := start(t, Config{Name: "Laptop"})
	pair := func() string {
		var p challenge
		box.request(t, "POST", "listener/pair", box.owner, object{"url": relay.url}, 200, &p)
		relay.request(t, "POST", "pair/"+p.ID+"/approve", relay.owner, object{}, 200, nil)
		eventually(t, func() bool {
			box.syncer.mu.RLock()
			defer box.syncer.mu.RUnlock()
			return box.syncer.state == "connected"
		})
		return p.ID
	}
	devices := func() []Device {
		var obj struct{ Devices []Device }
		relay.request(t, "GET", "devices", relay.owner, nil, 200, &obj)
		return obj.Devices
	}
	other := relay.pair(t, "uploader")
	first := pair()
	relayConfig, boxConfig := relay.cfg, box.cfg
	relayConfig.HTTP = relay.Address()
	relay.stop()
	box.request(t, "DELETE", "listener/pair", box.owner, nil, 200, nil)
	box.stop()
	relay = start(t, relayConfig)
	if len(devices()) != 2 {
		t.Fatal("test should start with two grants")
	}
	box = start(t, boxConfig)
	eventually(t, func() bool { return len(devices()) == 1 })
	if devices()[0].ID != other.ID {
		t.Fatal("wrong grant removed")
	}
	second := pair()
	if first == second || len(devices()) != 2 {
		t.Fatal("failed to issue new grant")
	}
	box.request(t, "DELETE", "listener/pair", box.owner, nil, 200, nil)
	eventually(t, func() bool { return len(devices()) == 1 })
	if devices()[0].ID != other.ID {
		t.Fatal("different workstation removed")
	}
}

func TestReaderTagsReachOwnAgent(t *testing.T) {
	relay := start(t, Config{Name: "Home", Relay: true})
	box := start(t, Config{Name: "Laptop"})
	var p challenge
	box.request(t, "POST", "listener/pair", box.owner, object{"url": relay.url}, 200, &p)
	relay.request(t, "POST", "pair/"+p.ID+"/approve", relay.owner, object{}, 200, nil)
	phone := relay.pair(t, "reader")
	var a, b struct {
		ID, Token, SMTPHost string
		SMTPPort            int
	}
	box.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "Test A"}, 201, &a)
	box.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "Test B"}, 201, &b)
	send(t, fmt.Sprintf("%s:%d", a.SMTPHost, a.SMTPPort), "receipt")
	send(t, fmt.Sprintf("%s:%d", b.SMTPHost, b.SMTPPort), "receipt")
	eventually(t, func() bool { return len(relay.messages(t, phone.Token)) == 2 })
	target := box.messages(t, a.Token)[0].ID
	relay.request(t, "PATCH", "messages/"+target, phone.Token, object{"tags": []string{"phone-reviewed"}}, 200, nil)
	box.notify()
	eventually(t, func() bool { return slices.Equal(box.messages(t, a.Token)[0].Tags, []string{"phone-reviewed"}) })
	if slices.Contains(box.messages(t, b.Token)[0].Tags, "phone-reviewed") {
		t.Fatal("other agent got the wrong tag")
	}
	if box.db.Pending() != 0 {
		t.Fatal("reader tag echoed back as a fresh upload")
	}
}

func TestGrantArrivingAfterCancel(t *testing.T) {
	relay := start(t, Config{Name: "Home", Relay: true})
	box := start(t, Config{Name: "Laptop"})
	stale := relay.pair(t, "uploader")
	current := relay.pair(t, "uploader")
	box.request(t, "DELETE", "listener/pair", box.owner, nil, 200, nil)
	box.finishPair(upstream{URL: relay.url, Token: stale.Token}, 0)
	eventually(t, func() bool { return relay.identity(stale.Token).Role == "" })
	if relay.identity(current.Token).Role != "uploader" {
		t.Fatal("unrelated grant discarded")
	}
	box.syncer.mu.RLock()
	defer box.syncer.mu.RUnlock()
	if box.syncer.state != "off" || box.syncer.config.Token != "" {
		t.Fatal("cancelled approval took effect")
	}
}

package server

import (
	"bytes"
	"errors"
	"fmt"
	"log"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

type fakeManage struct {
	mu       sync.Mutex
	off      bool
	broken   error
	requests []string
	status   model.Command
}

func (f *fakeManage) Enabled() bool { f.mu.Lock(); defer f.mu.Unlock(); return !f.off }
func (f *fakeManage) Request(id string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, id)
	return f.broken
}
func (f *fakeManage) Progress() (model.Command, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.status, f.status.ID != ""
}
func (f *fakeManage) Cancel() {}
func (f *fakeManage) asked() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.requests)
}
func (f *fakeManage) say(state, from, to string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.status = model.Command{ID: f.requests[len(f.requests)-1], State: state, From: from, To: to, UpdatedAt: time.Now()}
}

type fleetPair struct {
	relay, box *instance
	helper     *fakeManage
	station    string
}

func managed(t *testing.T, cfg Config) *fleetPair {
	t.Helper()
	f := &fleetPair{helper: &fakeManage{}}
	cfg.Name, cfg.Manage = "ubuntu-macbook", f.helper
	if cfg.version == "" {
		cfg.version = "0.2.4"
	}
	f.relay, f.box = start(t, Config{Name: "Fleet", Relay: true}), start(t, cfg)
	link(t, f.relay, f.box)
	f.ready(t)
	return f
}

// ready waits for the listener to hold its poll open.
func (f *fleetPair) ready(t *testing.T) {
	t.Helper()
	eventually(t, func() bool {
		f.relay.mu.Lock()
		defer f.relay.mu.Unlock()
		for id := range f.relay.pollers {
			f.station = id
			return true
		}
		return false
	})
}

func (f *fleetPair) order(t *testing.T, body object) string {
	t.Helper()
	var c model.Command
	f.relay.request(t, "POST", "workstations/"+f.station+"/commands", f.relay.owner, body, 201, &c)
	return c.ID
}

func (f *fleetPair) reach(t *testing.T, id, state string) (c model.Command) {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	for {
		f.relay.request(t, "GET", "workstations/"+f.station+"/commands/"+id, f.relay.owner, nil, 200, &c)
		if c.State == state {
			return c
		}
		if finished(c.State) || time.Now().After(deadline) {
			t.Fatalf("state is %q (%s), want %q", c.State, c.Detail, state)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestUpdateAcrossRestart(t *testing.T) {
	f := managed(t, Config{})
	var run struct {
		ID        string
		RunNumber int
	}
	f.box.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "ci"}, 201, &run)
	began := time.Now()
	id := f.order(t, object{"kind": "update"})
	if c := f.reach(t, id, "waiting"); c.Detail != "Waits for run 1 to finish" || time.Since(began) > 2*time.Second {
		t.Fatal(c, time.Since(began))
	}
	if f.helper.asked() != 0 {
		t.Fatal("asked for an update during a private run")
	}
	f.box.request(t, "DELETE", "runs/"+run.ID, f.box.owner, nil, 200, nil)
	eventually(t, func() bool { return f.helper.asked() == 1 })
	if f.helper.requests[0] != id {
		t.Fatal("the request must carry the command ID only", f.helper.requests)
	}
	f.helper.say("downloading", "0.2.4", "0.3.0")
	f.reach(t, id, "downloading")

	// A run slipped in before the restart. The helper leaves it alone.
	f.helper.say("waiting", "0.2.4", "0.3.0")
	eventually(t, func() bool { return f.helper.asked() == 2 })
	f.helper.say("restarting", "0.2.4", "0.3.0")
	f.reach(t, id, "restarting")

	f.box.stop()
	cfg := f.box.cfg
	cfg.version = "0.3.0"
	f.box = start(t, cfg)
	f.helper.say("checking", "0.2.4", "0.3.0")
	f.reach(t, id, "checking")
	f.helper.say("done", "0.2.4", "0.3.0")
	if c := f.reach(t, id, "done"); c.From != "0.2.4" || c.To != "0.3.0" {
		t.Fatal(c)
	}
	eventually(t, func() bool { _, busy := f.box.activeCommand(); return !busy })
	f.ready(t)
	f.reach(t, f.order(t, object{"kind": "retention", "hours": 12}), "done")
}

func TestUpdateRollsBack(t *testing.T) {
	f := managed(t, Config{})
	id := f.order(t, object{"kind": "update"})
	eventually(t, func() bool { return f.helper.asked() == 1 })
	f.helper.say("restarting", "0.2.4", "0.3.0")
	f.reach(t, id, "restarting")
	f.box.stop() // The new version never answers.
	station := challenge{ID: f.station}
	f.relay.mu.Lock()
	for grant, d := range f.relay.devices {
		d.LastSeen = time.Now().Add(-time.Minute).UTC().Format(time.RFC3339Nano)
		f.relay.devices[grant] = d
	}
	f.relay.fleet.started = time.Now().Add(-time.Hour)
	f.relay.mu.Unlock()
	if c := f.relay.command(t, station, id); c.State != "lost" {
		t.Fatal(c)
	}
	f.helper.say("restored", "0.2.4", "0.3.0")
	f.box = start(t, f.box.cfg)
	if c := f.reach(t, id, "restored"); c.From != "0.2.4" {
		t.Fatal(c)
	}
}

func TestUpdateThatNeverStarts(t *testing.T) {
	was := helperSilence
	helperSilence = 100 * time.Millisecond
	t.Cleanup(func() { helperSilence = was })
	f := managed(t, Config{})
	if c := f.reach(t, f.order(t, object{"kind": "update"}), "failed"); !strings.Contains(c.Detail, "enable-management") || f.helper.asked() != 3 {
		t.Fatal(c, f.helper.asked())
	}
	f.helper.mu.Lock()
	f.helper.broken = errors.New("disk full at /private/path")
	f.helper.mu.Unlock()
	f.ready(t)
	if c := f.reach(t, f.order(t, object{"kind": "update"}), "failed"); strings.Contains(c.Detail, "/private") {
		t.Fatal(c)
	}
}

func TestListenerDecidesForItself(t *testing.T) {
	// A listener without consent never asks for work.
	relay, box := start(t, Config{Name: "Fleet", Relay: true}), start(t, Config{Name: "Mac", Manage: &fakeManage{off: true}})
	link(t, relay, box)
	eventually(t, func() bool {
		box.syncer.mu.RLock()
		defer box.syncer.mu.RUnlock()
		return box.advertised(box.syncer.config, "fleet")
	})
	time.Sleep(700 * time.Millisecond)
	relay.mu.Lock()
	polls := len(relay.pollers)
	relay.mu.Unlock()
	if polls != 0 {
		t.Fatal("an unmanaged listener polled")
	}
	// Turning it off beats a command that was already on its way.
	f := managed(t, Config{})
	f.helper.mu.Lock()
	f.helper.off = true
	f.helper.mu.Unlock()
	for _, kind := range []string{"update", "diagnose", "retention"} {
		f.box.advance(func(*activeCommand) {})
		f.box.fleet.mu.Lock()
		f.box.fleet.active = &activeCommand{Command: model.Command{ID: store.Random(16), Kind: kind, State: "queued"}, Station: "x", Expires: time.Now().Add(time.Minute)}
		a := *f.box.fleet.active
		f.box.fleet.mu.Unlock()
		f.box.runCommand(t.Context(), upstream{URL: "http://127.0.0.1:1"}, a)
		if a, _ := f.box.activeCommand(); a.Command.State != "failed" || !strings.Contains(a.Command.Detail, "turned off") {
			t.Fatal(kind, a)
		}
	}
	if f.helper.asked() != 0 {
		t.Fatal("asked root for an update without consent")
	}
}

func TestRetentionCommand(t *testing.T) {
	f := managed(t, Config{Retention: 72 * time.Hour})
	old := capturedAt(t, f.box, 30*time.Hour)
	recent := capturedAt(t, f.box, time.Hour)
	if c := f.reach(t, f.order(t, object{"kind": "retention", "hours": 96}), "failed"); !strings.Contains(c.Detail, "up to 3 days") {
		t.Fatal(c)
	}
	f.ready(t)
	if c := f.reach(t, f.order(t, object{"kind": "retention", "hours": 24}), "done"); c.Detail != "Keeping mail for 1 day." {
		t.Fatal(c)
	}
	state := func() (seconds int) {
		var status struct{ RetentionSeconds int }
		f.box.request(t, "GET", "status", f.box.owner, nil, 200, &status)
		return status.RetentionSeconds
	}
	got := f.box.messages(t, f.box.owner)
	if state() != 86400 || len(got) != 1 || got[0].ID != recent {
		t.Fatal("not applied right away", state(), got)
	}
	f.box.request(t, "GET", "messages/"+old, f.box.owner, nil, 404, nil)
	if f.box.db.CapturedSince(time.Unix(0, 1)) != 1 {
		t.Fatal("expired mail stayed on disk")
	}
	eventually(t, func() bool {
		var status struct{ Workstations []Device }
		f.relay.request(t, "GET", "status", f.relay.owner, nil, 200, &status)
		return status.Workstations[0].RetentionSeconds == 86400
	})
	f.box.stop()
	f.box = start(t, f.box.cfg)
	if state() != 86400 {
		t.Fatal("a restart forgot the setting")
	}
	f.ready(t)
	f.reach(t, f.order(t, object{"kind": "retention"}), "done")
	if state() != 72*3600 {
		t.Fatal("not restored", state())
	}

	// A shorter configured time wins over a saved choice.
	f.box.stop()
	if s, err := store.Open(f.box.cfg.Dir, time.Hour); err != nil {
		t.Fatal(err)
	} else if err := errors.Join(s.Save(retentionKey, 48), s.Close()); err != nil {
		t.Fatal(err)
	}
	cfg := f.box.cfg
	cfg.Retention = 6 * time.Hour
	f.box = start(t, cfg)
	if state() != 6*3600 {
		t.Fatal(state())
	}
}

func capturedAt(t *testing.T, box *instance, ago time.Duration) string {
	t.Helper()
	at := time.Now().Add(-ago).UTC()
	m := &model.Message{ID: store.NewID(at), CapturedAt: at, Project: "Harbour", Subject: "old", Source: "Subject: old\r\n\r\n"}
	if err := box.db.Insert(m, "", 1, false); err != nil {
		t.Fatal(err)
	}
	return m.ID
}

func TestRetentionKeepsUnsentMail(t *testing.T) {
	box := start(t, Config{Name: "Mac", Retention: 72 * time.Hour})
	capturedAt(t, box, 30*time.Hour)
	if err := box.db.QueueAll(upstream{}); err != nil {
		t.Fatal(err)
	}
	if _, err := box.changeRetention(24); err == nil || !strings.Contains(err.Error(), "1 email older than 1 day") {
		t.Fatal(err)
	}
	if step := box.judgeSpace(lowSpace / 2); step.State != "problem" || step.Hours != 0 {
		t.Fatal(step)
	}
	if box.db.Pending() != 1 || box.db.Retention() != 72*time.Hour {
		t.Fatal("mail the relay doesn't have was removed")
	}
}

func TestDiagnose(t *testing.T) {
	var logged bytes.Buffer
	log.SetOutput(&logged)
	defer log.SetOutput(os.Stderr)
	f := managed(t, Config{})
	c := f.reach(t, f.order(t, object{"kind": "diagnose"}), "done")
	if len(c.Steps) != 5 {
		t.Fatal(c)
	}
	for i, want := range []struct{ name, words string }{{"smtp", "Accepted in"}, {"capture", ", then removed"}, {"space", " left"}, {"upload", " ms"}, {"clock", " s apart"}} {
		step := c.Steps[i]
		// The disk under the test may really be low.
		if step.Name != want.name || step.State != "ok" && step.Name != "space" || !strings.Contains(step.Detail, want.words) {
			t.Fatal(step)
		}
	}
	// The test email left nothing behind, here or on the relay.
	var status struct{ Workstations []Device }
	f.relay.request(t, "GET", "status", f.relay.owner, nil, 200, &status)
	var kept any
	if len(f.box.messages(t, f.box.owner)) != 0 || len(f.relay.messages(t, f.relay.owner)) != 0 || f.box.db.Pending() != 0 ||
		status.Workstations[0].CapturedToday != 0 || !errors.Is(f.box.db.Load(probeKey, &kept), store.ErrMissing) {
		t.Fatal("the test email was kept")
	}
	// The header alone is ordinary mail.
	if err := smtpSend(f.box.SMTPAddress(), "a@one.test", []string{"b@one.test"}, probeHeader+": guess\r\nSubject: mine\r\n\r\nhi\r\n"); err != nil {
		t.Fatal(err)
	}
	if len(f.box.messages(t, f.box.owner)) != 1 {
		t.Fatal("an app's email was mistaken for the test")
	}
	if strings.Contains(logged.String(), "@") {
		t.Fatal("logged an address", logged.String())
	}
}

func TestDiagnoseProblems(t *testing.T) {
	box := start(t, Config{Name: "Mac", Retention: 96 * time.Hour})
	gone := upstream{URL: "http://127.0.0.1:1", Token: "x"}
	if step := box.checkUpload(t.Context(), gone); step.State != "problem" || !strings.Contains(step.Detail, "network") {
		t.Fatal(step)
	}
	if step := box.checkClock(t.Context(), gone); step.State != "problem" {
		t.Fatal(step)
	}
	relay := start(t, Config{Name: "Fleet", Relay: true})
	if step := box.checkUpload(t.Context(), upstream{URL: relay.url, Token: "revoked"}); !strings.Contains(step.Detail, "Pair it again") {
		t.Fatal(step)
	}
	for apart, want := range map[time.Duration]string{
		200 * time.Millisecond: "0.2 s apart", -200 * time.Millisecond: "0.2 s apart",
		-42 * time.Second: "42 s behind the relay", 3 * time.Hour: "3 hours ahead of the relay",
	} {
		if step := judgeClock(apart); !strings.Contains(step.Detail, want) || (step.State == "ok") != (apart.Abs() <= clockLimit) {
			t.Fatal(step, want)
		}
	}
	box.smtp.Close()
	if step := box.checkSMTP(t.Context(), gone); step.State != "problem" {
		t.Fatal(step)
	}
	if step := box.checkCapture(t.Context(), gone); step.State != "problem" {
		t.Fatal(step)
	}
}

func TestSpaceSuggestion(t *testing.T) {
	box := start(t, Config{Name: "Mac", Retention: 96 * time.Hour})
	if !box.db.CanCompact() {
		t.Skip("needs go-fleet-patch.sh")
	}
	body := strings.Repeat("x", 1<<20)
	for _, hours := range []int{90, 80, 60, 50, 30, 2} {
		at := time.Now().Add(-time.Duration(hours) * time.Hour)
		m := &model.Message{ID: store.NewID(at), CapturedAt: at, Project: "Harbour", Source: body}
		if err := box.db.Insert(m, "", 1, false); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := box.db.Compact(); err != nil { // Start without spare pages.
		t.Fatal(err)
	}
	const plenty = 100 << 30
	for _, tc := range []struct {
		need  int64
		hours int
	}{{1 << 20, 72}, {3 << 20, 48}, {4<<20 + 1<<19, 24}, {1 << 30, 0}} {
		hours, frees, held := box.shorterRetention(plenty, tc.need)
		if hours != tc.hours || hours > 0 && frees < tc.need || held < 6<<20 {
			t.Fatal(tc, hours, frees, held)
		}
	}
	// There must be room for the smaller copy.
	if hours, _, _ := box.shorterRetention(spareRoom, 1<<20); hours != 0 {
		t.Fatal(hours)
	}
	if step := box.judgeSpace(1_200_000_000); step.State != "problem" || !strings.HasPrefix(step.Detail, "1.2 GB left. Mailcatcher uses") {
		t.Fatal(step)
	}
	if step := box.judgeSpace(3_000_000_000); step.State != "ok" || step.Detail != "3.0 GB left" {
		t.Fatal(step)
	}
}

func TestCapturedTodaySurvivesRestart(t *testing.T) {
	box := start(t, Config{Name: "Mac"})
	for i := range 3 {
		send(t, box.SMTPAddress(), fmt.Sprint(i))
	}
	box.stop()
	box = start(t, box.cfg)
	send(t, box.SMTPAddress(), "again")
	if n := box.fleet.today.Count; n != 4 {
		t.Fatal(n)
	}
	// Yesterday's count is not today's.
	box.fleet.mu.Lock()
	box.fleet.today.Day = "2001-01-01"
	box.fleet.mu.Unlock()
	body := object{}
	box.learn(upstream{Token: "x"}, []string{"fleet"})
	box.addReport(upstream{Token: "x"}, body)
	if body["capturedToday"] != 0 {
		t.Fatal(body)
	}
}

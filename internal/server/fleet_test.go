package server

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func facts(version string, managed bool, results ...commandResult) object {
	body := object{"pending": 0, "expiredUploads": 0, "version": version, "startedAt": time.Now().UTC(), "diskFree": 5_000_000_000,
		"capturedToday": 3, "retentionSeconds": 86400, "managed": managed}
	if len(results) > 0 {
		body["results"] = results
	}
	return body
}

func (i *instance) command(t *testing.T, station challenge, id string) (c model.Command) {
	t.Helper()
	i.request(t, "GET", "workstations/"+station.ID+"/commands/"+id, i.owner, nil, 200, &c)
	return
}

// silence moves the workstation's last contact into the past.
func (i *instance) silence(station challenge, ago time.Duration) {
	i.mu.Lock()
	defer i.mu.Unlock()
	d := i.devices[digest(station.Token)]
	d.LastSeen = time.Now().Add(-ago).UTC().Format(time.RFC3339Nano)
	i.devices[digest(station.Token)] = d
	i.fleet.started = time.Now().Add(-time.Hour)
}

type rawReply struct {
	Command   *model.Command
	ExpiresIn int
}

func TestFleetRouteRoles(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	reader, station := relay.pair(t, "reader"), relay.pair(t, "uploader")
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	relay.mu.Lock()
	for _, role := range []string{"fixer", "agent"} {
		relay.devices[digest(role+"-token")] = Device{ID: role, Name: role, Role: role}
	}
	relay.mu.Unlock()
	box := start(t, Config{Name: "Mac"})
	local := box.pair(t, "reader")
	var run struct{ Token string }
	box.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "x"}, 201, &run)

	commands := "workstations/" + station.ID + "/commands"
	for _, tc := range []struct {
		host         *instance
		method, path string
		body         any
		status       map[string]int
	}{
		{relay, "POST", commands, object{"kind": "nonsense"}, map[string]int{reader.Token: 400, relay.owner: 400, station.Token: 403, "fixer-token": 403, "agent-token": 403, "": 401, "bad": 401}},
		{relay, "GET", commands + "/none", nil, map[string]int{reader.Token: 404, relay.owner: 404, station.Token: 403, "fixer-token": 403, "agent-token": 403, "": 401, "bad": 401}},
		{relay, "GET", "uploader/commands", nil, map[string]int{reader.Token: 403, relay.owner: 403, station.Token: 200, "fixer-token": 403, "agent-token": 403, "": 401, "bad": 401}},
		{relay, "POST", "simulations", object{"scenario": "drop"}, map[string]int{relay.owner: 404}},
		{box, "POST", "simulations", object{"scenario": "nonsense"}, map[string]int{local.Token: 400, box.owner: 400, run.Token: 403, "": 401}},
		{box, "GET", "simulations/none", nil, map[string]int{local.Token: 404, box.owner: 404, run.Token: 403, "": 401}},
		{box, "DELETE", "simulations/none", nil, map[string]int{local.Token: 404, box.owner: 404, run.Token: 403, "": 401}},
		{box, "GET", "uploader/commands", nil, map[string]int{box.owner: 404}},
	} {
		for token, status := range tc.status {
			tc.host.request(t, tc.method, tc.path, token, tc.body, status, nil)
		}
	}
}

func TestCommandRefusals(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	station := relay.pair(t, "uploader")
	path := "workstations/" + station.ID + "/commands"
	refused := func(status int, words string, body object) {
		t.Helper()
		var reply struct{ Error string }
		relay.request(t, "POST", path, relay.owner, body, status, &reply)
		if !strings.Contains(reply.Error, words) {
			t.Fatalf("%q does not mention %q", reply.Error, words)
		}
	}
	update := object{"kind": "update"}
	refused(409, "can't be managed from here", update)
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", false), 200, nil)
	refused(409, "enable-management", update)
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	relay.silence(station, time.Minute)
	refused(409, "offline", update)
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	refused(400, "Only retention", object{"kind": "update", "hours": 3})
	refused(400, "1 hour", object{"kind": "retention", "hours": -1})
	refused(400, "invalid", object{"kind": "update", "version": "9.9.9"})
	refused(400, "invalid", object{"kind": "update", "url": "https://example.test"})
	relay.request(t, "POST", path, relay.owner, update, 201, nil)
	refused(409, "still busy", object{"kind": "diagnose"})
	relay.request(t, "POST", "workstations/unknown/commands", relay.owner, update, 404, nil)
	reader := relay.pair(t, "reader")
	relay.request(t, "POST", "workstations/"+reader.ID+"/commands", relay.owner, update, 404, nil)

	var status struct{ Workstations []map[string]any }
	relay.request(t, "GET", "status", relay.owner, nil, 200, &status)
	got := status.Workstations[0]
	if got["version"] != "0.2.4" || got["managed"] != true || got["capturedToday"] != 3.0 || got["results"] != nil {
		t.Fatal(got)
	}
}

func TestCommandPickupIsPrompt(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	station := relay.pair(t, "uploader")
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	picked := make(chan rawReply, 2)
	poll := func() {
		var reply rawReply
		relay.request(t, "GET", "uploader/commands?wait=20", station.Token, nil, 200, &reply)
		picked <- reply
	}
	go poll()
	eventually(t, func() bool { relay.mu.Lock(); defer relay.mu.Unlock(); return len(relay.pollers) == 1 })
	// A listener that restarted polls again. The old request must let go.
	go poll()
	if first := <-picked; first.Command != nil {
		t.Fatal("the replaced poll got a command")
	}
	began := time.Now()
	var c model.Command
	relay.request(t, "POST", "workstations/"+station.ID+"/commands", relay.owner, object{"kind": "diagnose"}, 201, &c)
	got := <-picked
	if took := time.Since(began); took > time.Second {
		t.Fatal("pickup took", took)
	}
	if got.Command == nil || got.Command.ID != c.ID || got.ExpiresIn < 500 || got.ExpiresIn > 600 {
		t.Fatal(got)
	}
	// Until the listener answers, a lost reply is sent again.
	relay.request(t, "GET", "uploader/commands", station.Token, nil, 200, &got)
	if got.Command == nil {
		t.Fatal("a lost reply lost the command")
	}
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true, commandResult{ID: c.ID, Sequence: 1, State: "checking"}), 200, nil)
	got = rawReply{}
	relay.request(t, "GET", "uploader/commands", station.Token, nil, 200, &got)
	if got.Command != nil {
		t.Fatal("command delivered again after an answer")
	}
	relay.request(t, "GET", "uploader/commands?wait=600", station.Token, nil, 400, nil)
}

func TestCommandEndsWithItsGrant(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	station, other := relay.pair(t, "uploader"), relay.pair(t, "uploader")
	for _, p := range []challenge{station, other} {
		relay.request(t, "POST", "heartbeat", p.Token, facts("0.2.4", true), 200, nil)
	}
	var c model.Command
	relay.request(t, "POST", "workstations/"+station.ID+"/commands", relay.owner, object{"kind": "update"}, 201, &c)

	// Another workstation can neither see the command nor answer it.
	var next rawReply
	relay.request(t, "GET", "uploader/commands", other.Token, nil, 200, &next)
	relay.request(t, "POST", "heartbeat", other.Token, facts("0.3.0", true, commandResult{ID: c.ID, Sequence: 9, State: "done", To: "0.3.0"}), 200, nil)
	if got := relay.command(t, station, c.ID); next.Command != nil || got.State != "queued" {
		t.Fatal(next, got)
	}
	// Restarting the relay keeps it.
	relay.stop()
	relay = start(t, relay.cfg)
	if got := relay.command(t, station, c.ID); got.State != "queued" {
		t.Fatal(got)
	}
	relay.request(t, "DELETE", "devices/"+station.ID, relay.owner, nil, 200, nil)
	relay.request(t, "GET", "uploader/commands", station.Token, nil, 401, nil)
	relay.request(t, "GET", "workstations/"+station.ID+"/commands/"+c.ID, relay.owner, nil, 404, nil)
	relay.request(t, "POST", "workstations/"+station.ID+"/commands", relay.owner, object{"kind": "update"}, 404, nil)

	// Revoking also ends a poll that is already open.
	relay.request(t, "POST", "heartbeat", other.Token, facts("0.2.4", true), 200, nil)
	ended := make(chan int, 1)
	go func() {
		r, _ := http.NewRequest("GET", relay.url+"/v1/uploader/commands?wait=20", nil)
		r.Header.Set("Authorization", "Bearer "+other.Token)
		if res, err := client.Do(r); err == nil {
			res.Body.Close()
			ended <- res.StatusCode
		}
	}()
	eventually(t, func() bool { relay.mu.Lock(); defer relay.mu.Unlock(); return len(relay.pollers) == 1 })
	relay.request(t, "DELETE", "devices/"+other.ID, relay.owner, nil, 200, nil)
	select {
	case status := <-ended:
		if status != 401 {
			t.Fatal(status)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("a revoked workstation kept its poll")
	}
}

func TestUpdateStatesOnTheRelay(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	station := relay.pair(t, "uploader")
	sequence := int64(0)
	say := func(version, state, to string) {
		t.Helper()
		sequence++
		c := relay.commands[station.ID]
		relay.request(t, "POST", "heartbeat", station.Token, facts(version, true, commandResult{ID: c.Command.ID, Sequence: sequence, State: state, To: to}), 200, nil)
	}
	begin := func() string {
		t.Helper()
		sequence = 0
		relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
		var c model.Command
		relay.request(t, "POST", "workstations/"+station.ID+"/commands", relay.owner, object{"kind": "update"}, 201, &c)
		if c.From != "0.2.4" || c.State != "queued" {
			t.Fatal(c)
		}
		say("0.2.4", "downloading", "0.3.0")
		say("0.2.4", "restarting", "")
		return c.ID
	}
	expect := func(id, state string) model.Command {
		t.Helper()
		c := relay.command(t, station, id)
		if c.State != state {
			t.Fatalf("state is %q (%s), want %q", c.State, c.Detail, state)
		}
		return c
	}

	id := begin()
	expect(id, "restarting")
	relay.silence(station, 6*time.Second)
	expect(id, "checking")
	relay.silence(station, 30*time.Second)
	expect(id, "lost")
	relay.silence(station, 24*time.Hour)
	expect(id, "lost") // Only the workstation can say more, however long it takes.
	say("0.2.4", "restored", "")
	expect(id, "restored")

	id = begin()
	relay.silence(station, 30*time.Second)
	expect(id, "lost")
	say("0.3.0", "checking", "")
	expect(id, "checking")
	say("0.3.0", "done", "0.3.0")
	if c := expect(id, "done"); c.To != "0.3.0" || c.From != "0.2.4" {
		t.Fatal(c)
	}

	// A claim that the reported version contradicts is not believed.
	id = begin()
	say("0.2.4", "done", "0.3.0")
	expect(id, "failed")
	id = begin()
	say("0.3.0", "restored", "")
	expect(id, "failed")

	// The listener came back without a record of the command.
	for version, state := range map[string]string{"0.3.0": "done", "0.2.4": "restored"} {
		id = begin()
		relay.silence(station, 30*time.Second)
		relay.request(t, "POST", "heartbeat", station.Token, facts(version, true), 200, nil)
		expect(id, state)
	}

	// Late and repeated heartbeats cannot move progress backwards.
	id = begin()
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true, commandResult{ID: id, Sequence: 1, State: "downloading"}), 200, nil)
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	expect(id, "restarting")
	say("0.2.4", "lost", "")
	say("0.2.4", "nonsense", "")
	expect(id, "restarting")
	say("0.2.4", "failed", "")

	// Nobody picked it up.
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	var c model.Command
	relay.request(t, "POST", "workstations/"+station.ID+"/commands", relay.owner, object{"kind": "update"}, 201, &c)
	relay.mu.Lock()
	relay.commands[station.ID].Command.CreatedAt = time.Now().Add(-11 * time.Minute)
	relay.mu.Unlock()
	expect(c.ID, "failed")
	var next rawReply
	relay.request(t, "GET", "uploader/commands", station.Token, nil, 200, &next)
	if next.Command != nil {
		t.Fatal("an expired command was delivered")
	}
}

func TestHeartbeatTextIsBounded(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	station := relay.pair(t, "uploader")
	odd := facts("not a version", true)
	odd["diskFree"], odd["capturedToday"] = -5, -1
	relay.request(t, "POST", "heartbeat", station.Token, odd, 200, nil) // Odd facts never stop syncing.
	if d := relay.devices[digest(station.Token)]; d.Report != nil {
		t.Fatal(d)
	}
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true), 200, nil)
	var c model.Command
	relay.request(t, "POST", "workstations/"+station.ID+"/commands", relay.owner, object{"kind": "diagnose"}, 201, &c)
	steps := slices.Repeat([]model.DiagnosticStep{{Name: "smtp", State: "ok", Detail: "a\nb\x1b[31m"}, {Name: "made-up", State: "ok"}}, 5)
	relay.request(t, "POST", "heartbeat", station.Token, facts("0.2.4", true, commandResult{ID: c.ID, Sequence: 1, State: "done", Detail: strings.Repeat("é", 4000), Steps: steps}), 200, nil)
	got := relay.command(t, station, c.ID)
	if len(got.Detail) > maxDetail || len(got.Steps) > 5 || strings.ContainsAny(got.Steps[0].Detail, "\n\x1b") || slices.ContainsFunc(got.Steps, func(s model.DiagnosticStep) bool { return s.Name == "made-up" }) {
		t.Fatal(got)
	}
	// An older listener drops back to no report instead of keeping stale facts.
	relay.request(t, "POST", "heartbeat", station.Token, object{"pending": 0, "expiredUploads": 0}, 200, nil)
	var status struct{ Workstations []map[string]any }
	relay.request(t, "GET", "status", relay.owner, nil, 200, &status)
	if _, ok := status.Workstations[0]["version"]; ok {
		t.Fatal(status)
	}
}

// oldRelay is the 0.2.2 wire format, with its strict decoder.
type oldRelay struct {
	*httptest.Server
	rejected, uploads atomic.Int32
	mu                sync.Mutex
	features          []string // what it advertises, nil for the real 0.2.2
	fields            [][]string
}

func newOldRelay(t *testing.T) *oldRelay {
	o := &oldRelay{}
	o.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		recorder := httptest.NewRecorder()
		defer func() {
			if recorder.Code == 400 {
				o.rejected.Add(1)
			}
			w.WriteHeader(recorder.Code)
			w.Write(recorder.Body.Bytes())
		}()
		switch r.URL.Path {
		case "/v1/heartbeat":
			var in struct {
				Pending, ExpiredUploads int
				Receipts, MarkReceipts  map[string]string
			}
			if decode(recorder, r, &in, 64<<10) {
				o.mu.Lock()
				defer o.mu.Unlock()
				reply := object{"ok": true, "edits": []any{}, "marks": []any{}, "deviceID": "station"}
				if o.features != nil {
					reply["features"] = o.features
				}
				respond(recorder, 200, reply)
			}
		case "/v1/upload":
			var in struct {
				Origin                              string
				ID, Project, Run, RunName, MailFrom string
				Tags, RcptTo                        []string
				Raw                                 []byte
				CapturedAt                          time.Time
				Revision                            uint64
				SMTPMillis                          int64
			}
			if decode(recorder, r, &in, 24<<20) {
				o.uploads.Add(1)
				respond(recorder, 200, object{"ok": true})
			}
		default:
			respond(recorder, 404, nil)
		}
	}))
	t.Cleanup(o.Close)
	return o
}

func sendTo(t *testing.T, port int, subject string) {
	t.Helper()
	send(t, fmt.Sprintf("127.0.0.1:%d", port), subject)
}

func runMail(t *testing.T, box *instance, project string) (number int) {
	t.Helper()
	var run struct {
		SMTPHost            string
		SMTPPort, RunNumber int
		ID                  string
	}
	box.request(t, "POST", "runs", "", object{"project": project, "name": "ci"}, 201, &run)
	sendTo(t, run.SMTPPort, "from a run")
	box.request(t, "DELETE", "runs/"+run.ID, box.owner, nil, 200, nil)
	return run.RunNumber
}

func TestNewListenerWithOldRelay(t *testing.T) {
	old := newOldRelay(t)
	box := start(t, Config{Name: "Mac"})
	if err := box.db.Save("upstream", object{"URL": old.URL, "Token": "synthetic", "DeviceID": "station"}); err != nil {
		t.Fatal(err)
	}
	box.stop()
	box = start(t, box.cfg)
	runMail(t, box, "Harbour")
	eventually(t, func() bool { return old.uploads.Load() == 1 })
	if old.rejected.Load() != 0 {
		t.Fatal("the listener sent a field the relay never advertised")
	}
	// A newer relay taught it more, then the old version was put back.
	box.learn(upstream{Token: "synthetic"}, []string{"fleet", "runNumber"})
	runMail(t, box, "Harbour")
	eventually(t, func() bool { return old.uploads.Load() == 2 && box.db.Pending() == 0 })
	if box.advertised(upstream{Token: "synthetic"}, "fleet") || old.rejected.Load() != 1 {
		t.Fatal("one rejection should be enough", old.rejected.Load())
	}
}

func TestOldListenerWithNewRelay(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	station := relay.pair(t, "uploader")
	var reply map[string]any
	relay.request(t, "POST", "heartbeat", station.Token, object{"pending": 0, "expiredUploads": 0, "receipts": object{}, "markReceipts": object{}}, 200, &reply)
	if reply["ok"] != true || reply["deviceID"] != station.ID {
		t.Fatal(reply)
	}
	at := time.Now().UTC()
	body := object{"Origin": store.Random(32), "ID": store.NewID(at), "Project": "Harbour", "Run": "r", "RunName": "ci", "MailFrom": "a@one.test",
		"Tags": nil, "RcptTo": []string{"b@one.test"}, "Raw": []byte("Subject: hi\r\n\r\nbody"), "CapturedAt": at, "Revision": 1, "SMTPMillis": 4}
	relay.request(t, "POST", "upload", station.Token, body, 200, nil)
	if m := relay.messages(t, relay.owner); len(m) != 1 || m[0].RunNumber != 0 {
		t.Fatal(m)
	}
}

func TestReportsAndRunNumbersReachTheRelay(t *testing.T) {
	relay, box := start(t, Config{Name: "Fleet", Relay: true}), start(t, Config{Name: "Mac", version: "0.3.1"})
	if a, b, c := runMail(t, box, "Harbour"), runMail(t, box, "Harbour"), runMail(t, box, "Other"); a != 1 || b != 2 || c != 1 {
		t.Fatal("runs count up per project", a, b, c)
	}
	box.stop()
	box = start(t, box.cfg)
	if n := runMail(t, box, "Harbour"); n != 3 {
		t.Fatal("a restart must not repeat a run number", n)
	}
	send(t, box.SMTPAddress(), "outside a run")
	link(t, relay, box)
	eventually(t, func() bool { return len(relay.messages(t, relay.owner)) == 5 })
	var numbers []int
	for _, m := range relay.messages(t, relay.owner) {
		numbers = append(numbers, m.RunNumber)
	}
	if !slices.Equal(numbers, []int{0, 3, 1, 2, 1}) {
		t.Fatal(numbers)
	}
	// The first contact already carries the report, without a 20 second wait.
	var status struct{ Workstations []Device }
	relay.request(t, "GET", "status", relay.owner, nil, 200, &status)
	d := status.Workstations[0]
	if d.Report == nil || d.Version != "0.3.1" || d.CapturedToday != 5 || d.RetentionSeconds != 86400 || d.DiskFree <= 0 || d.Managed || d.StartedAt.IsZero() {
		t.Fatal(d, d.Report)
	}
}

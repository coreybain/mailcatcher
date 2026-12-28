package server

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

type catalog struct {
	ProjectRevision string
	Projects        store.Projects
	ProjectSettings store.Settings
	SavedIDs        []string
	TrashedIDs      []string
	ProjectSMTP     map[string]string
}

func (i *instance) catalog(t *testing.T) (c catalog) {
	t.Helper()
	i.request(t, "GET", "status?projects=1", i.owner, nil, 200, &c)
	return
}

func (i *instance) act(t *testing.T, token, name, action string, ids []string, status int) []string {
	t.Helper()
	var out struct{ IDs []string }
	if status != 200 {
		i.request(t, "POST", "projects/action", token, object{"name": name, "action": action, "ids": ids}, status, nil)
		return nil
	}
	i.request(t, "POST", "projects/action", token, object{"name": name, "action": action, "ids": ids}, status, &out)
	if out.IDs == nil {
		t.Fatal("ids must be an array")
	}
	return out.IDs
}

func link(t *testing.T, relay, box *instance) {
	t.Helper()
	var p challenge
	box.request(t, "POST", "listener/pair", box.owner, object{"url": relay.url}, 200, &p)
	relay.request(t, "POST", "pair/"+p.ID+"/approve", relay.owner, object{}, 200, nil)
}

func freePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

func TestProjectActionPermissions(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	relay.act(t, relay.pair(t, "uploader").Token, "Harbour", "list", nil, 403)
	relay.act(t, "", "Harbour", "list", nil, 401)
	if c := relay.catalog(t); c.SavedIDs == nil || c.TrashedIDs == nil || c.ProjectSettings == nil || c.ProjectSMTP != nil {
		t.Fatal("status needs empty collections", c)
	}
	host := start(t, Config{Name: "Mac"})
	reader := host.pair(t, "reader")
	var run struct {
		Token, SMTPHost string
		SMTPPort        int
	}
	host.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "test"}, 201, &run)
	send(t, fmt.Sprintf("%s:%d", run.SMTPHost, run.SMTPPort), "run")
	send(t, host.SMTPAddress(), "manual")
	host.act(t, run.Token, "Harbour", "trash", nil, 403)
	ids := host.act(t, reader.Token, "Harbour", "preview", nil, 200)
	if len(ids) != 2 || len(host.act(t, reader.Token, "Harbour", "trash", ids, 200)) != 2 {
		t.Fatal(ids)
	}
	if len(host.messages(t, reader.Token)) != 0 || len(host.messages(t, run.Token)) != 1 {
		t.Fatal("a clear must empty the inbox and leave the private run alone")
	}
	host.act(t, reader.Token, "Other", "trash", ids, 409)
	host.act(t, reader.Token, "Harbour", "erase", ids, 400)
	host.act(t, reader.Token, "Harbour", "trash", make([]string, store.MaxActionIDs+1), 413)
	host.stop()
	host = start(t, host.cfg)
	if c := host.catalog(t); len(c.TrashedIDs) != 2 {
		t.Fatal("restart brought back cleared mail", c)
	}
	host.act(t, reader.Token, "Harbour", "restore", ids, 200)
	if len(host.messages(t, reader.Token)) != 2 {
		t.Fatal("restore failed")
	}
}

func TestClearAndRestoreReachTheWorkstation(t *testing.T) {
	relay, box := start(t, Config{Name: "Fleet", Relay: true}), start(t, Config{Name: "Mac"})
	send(t, box.SMTPAddress(), "cleared before pairing")
	private := box.messages(t, box.owner)[0].ID
	box.act(t, box.owner, "Harbour", "trash", []string{private}, 200)
	send(t, box.SMTPAddress(), "shared")
	link(t, relay, box)
	eventually(t, func() bool { return len(relay.messages(t, relay.owner)) == 1 })
	id := relay.messages(t, relay.owner)[0].ID
	if id == private {
		t.Fatal("uploaded mail that was cleared on the workstation")
	}

	// Go offline, clear on the relay, then reconnect with a newer revision.
	uploads := func(enabled bool) {
		box.request(t, "PUT", "listener/uploads", box.owner, object{"enabled": enabled}, 200, nil)
	}
	uploads(false)
	relay.act(t, relay.owner, "Harbour", "trash", []string{id}, 200)
	box.request(t, "PATCH", "messages/"+id, box.owner, object{"tags": []string{"later"}}, 200, nil)
	uploads(true)
	eventually(t, func() bool { return len(box.messages(t, box.owner)) == 0 })
	time.Sleep(150 * time.Millisecond)
	if len(relay.messages(t, relay.owner)) != 0 || !slices.Equal(relay.catalog(t).TrashedIDs, []string{id}) {
		t.Fatal("reconnect brought back cleared mail")
	}
	relay.act(t, relay.owner, "Harbour", "restore", []string{id}, 200)
	relay.act(t, relay.owner, "Harbour", "save", []string{id}, 200)
	box.notify()
	eventually(t, func() bool { return slices.Equal(box.catalog(t).SavedIDs, []string{id}) })
	if len(box.messages(t, box.owner)) != 1 {
		t.Fatal("restore did not reach the workstation")
	}
	// The label edit made while the capture was cleared still arrives.
	box.notify()
	eventually(t, func() bool { return slices.Equal(relay.messages(t, relay.owner)[0].Tags, []string{"later"}) })
}

// An older relay rejects unknown heartbeat fields and never sends marks.
func TestListenerWorksWithOlderRelay(t *testing.T) {
	var beats, uploads atomic.Int32
	old := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/heartbeat":
			var in struct {
				Pending, ExpiredUploads int
				Receipts                map[string]string
			}
			if decode(w, r, &in, 8192) {
				beats.Add(1)
				respond(w, 200, object{"ok": true, "edits": []any{}})
			}
		case "/v1/upload":
			uploads.Add(1)
			respond(w, 200, object{"ok": true})
		}
	}))
	defer old.Close()
	box := start(t, Config{Name: "Mac"})
	if err := box.db.Save("upstream", object{"URL": old.URL, "Token": "synthetic", "DeviceID": "station"}); err != nil {
		t.Fatal(err)
	}
	box.stop()
	box = start(t, box.cfg)
	send(t, box.SMTPAddress(), "test")
	eventually(t, func() bool { return uploads.Load() == 1 && beats.Load() >= 2 })
	box.act(t, box.owner, "Harbour", "trash", []string{box.messages(t, box.owner)[0].ID}, 200)
	box.notify()
	before := beats.Load()
	eventually(t, func() bool { return beats.Load() > before })
}

// An older listener posts the original body and ignores marks.
func TestRelayWorksWithOlderListener(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	grant := relay.pair(t, "uploader")
	at := time.Now().UTC()
	m := transfer{Origin: store.Random(32), ID: store.NewID(at), CapturedAt: at, Revision: 1, Raw: []byte("From: a@one.test\r\nSubject: hi\r\n\r\nbody")}
	relay.request(t, "POST", "upload", grant.Token, m, 200, nil)
	relay.act(t, relay.owner, "Unsorted", "trash", []string{m.ID}, 200)
	for range 2 {
		var reply struct {
			Edits []store.TagEdit
			Marks []json.RawMessage
		}
		relay.request(t, "POST", "heartbeat", grant.Token, object{"pending": 0, "expiredUploads": 0}, 200, &reply)
		if len(reply.Marks) != 1 || len(reply.Edits) != 0 {
			t.Fatal(reply)
		}
	}
	relay.request(t, "POST", "upload", grant.Token, m, 200, nil)
	if len(relay.messages(t, relay.owner)) != 0 {
		t.Fatal("repeated upload brought back cleared mail")
	}
}

func TestProjectSMTPPort(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	port := freePort(t)
	settings := func(p int) *store.ProjectSettings { return &store.ProjectSettings{SMTPPort: p} }
	create := store.ProjectEdit{Name: "Harbour", Senders: []string{}, Settings: settings(port)}
	relay.request(t, "PUT", "projects", relay.owner, create, 400, nil)

	host := start(t, Config{Name: "Mac"})
	busy := host.smtp.Addr().(*net.TCPAddr).Port
	host.request(t, "PUT", "projects", host.owner, store.ProjectEdit{Name: "Busy", Senders: []string{}, Settings: settings(busy)}, 400, nil)
	if c := host.catalog(t); len(c.Projects) != 0 {
		t.Fatal("saved a project whose port is taken")
	}
	host.request(t, "PUT", "projects", host.owner, create, 200, nil)
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	if c := host.catalog(t); c.ProjectSMTP["Harbour"] != addr {
		t.Fatal(c.ProjectSMTP)
	}
	projectMail(t, addr, "From: a@one.test\r\n")
	projectMail(t, addr, "From: a@one.test\r\nX-Mailcatcher-Project: Explicit\r\n")
	link(t, relay, host)
	eventually(t, func() bool { return len(relay.messages(t, relay.owner)) == 2 })
	check := func(messages []model.Message) {
		t.Helper()
		if messages[0].Project != "Explicit" || messages[1].Project != "Harbour" {
			t.Fatal(messages[0].Project, messages[1].Project)
		}
	}
	check(host.messages(t, host.owner))
	check(relay.messages(t, relay.owner))

	// Another program takes the port while the service is down. The rest of
	// the listener still starts and the project stays editable.
	host.stop()
	taken, err := net.Listen("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	host = start(t, host.cfg)
	if c := host.catalog(t); len(c.ProjectSMTP) != 0 || c.ProjectSettings["Harbour"].SMTPPort != port {
		t.Fatal(c)
	}
	taken.Close()
	renamed := settings(port)
	renamed.DisplayName = "Bookings"
	host.request(t, "PUT", "projects", host.owner, store.ProjectEdit{Name: "Harbour", Senders: []string{}, Previous: []string{}, Settings: renamed, PreviousSettings: settings(port)}, 200, nil)
	projectMail(t, addr, "From: a@one.test\r\n")

	// Older clients leave the port open. Removing the project closes it.
	host.request(t, "PUT", "projects", host.owner, object{"name": "Harbour", "senders": []string{"a@one.test"}, "previous": []string{}}, 200, nil)
	projectMail(t, addr, "From: a@one.test\r\n")
	host.request(t, "PUT", "projects", host.owner, object{"name": "Harbour", "senders": []string{}, "previous": []string{"a@one.test"}, "remove": true}, 200, nil)
	if conn, err := net.DialTimeout("tcp4", addr, time.Second); err == nil {
		conn.Close()
		t.Fatal("removed project still accepts mail")
	}
}

func TestProjectSettingsWire(t *testing.T) {
	host := start(t, Config{Name: "Mac"})
	put := func(settings, previous any, status int) map[string]any {
		t.Helper()
		body := object{"name": "Harbour", "senders": []string{}, "settings": settings}
		if previous != nil {
			body["previous"], body["previousSettings"] = []string{}, previous
		}
		if status != 200 {
			host.request(t, "PUT", "projects", host.owner, body, status, nil)
			return nil
		}
		var out struct{ ProjectSettings map[string]map[string]any }
		host.request(t, "PUT", "projects", host.owner, body, status, &out)
		return out.ProjectSettings["Harbour"]
	}
	// The Swift client sends every field, including the empty ones.
	full := object{"displayName": "", "icon": "", "color": "", "domains": []string{}, "recipients": []string{}, "keywords": []string{"Booking"},
		"autoTags": []string{}, "environment": "", "expectedSender": "", "expectedLinkHost": "", "retentionHours": 0, "smtpPort": 0, "archived": false}
	got := put(full, nil, 200)
	if len(got) != 1 || fmt.Sprint(got["keywords"]) != "[booking]" {
		t.Fatal(got)
	}
	revision := host.catalog(t).ProjectRevision
	var cached catalog
	host.request(t, "GET", "status?projects=1&projectRevision="+revision, host.owner, nil, 200, &cached)
	if revision == "" || cached.ProjectRevision != revision || cached.Projects != nil || cached.ProjectSettings != nil || cached.SavedIDs == nil {
		t.Fatal("unchanged catalog should omit the project maps and still send marks", cached)
	}
	put(object{"archived": true}, object{}, 409)
	put(object{"unknown": true}, got, 400)
	if got = put(object{}, got, 200); len(got) != 0 {
		t.Fatal("settings not cleared", got)
	}
	body := strings.Repeat("x", 2<<20)
	put(object{"displayName": body}, object{}, 400)
}

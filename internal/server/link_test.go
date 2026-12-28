package server

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"mailcatcher/internal/store"
)

func TestWebbuildrLink(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	key := store.Random(32)
	file := filepath.Join(dir, "webbuildr-link.json")
	if err := os.WriteFile(file, []byte(`{"origin":"https://login.example.test","key":"`+key+`"}`), 0600); err != nil {
		t.Fatal(err)
	}
	r := start(t, Config{Name: "fleet", Dir: dir, Relay: true})
	var p struct{ ID, Code, Secret, SignIn string }
	request := object{"name": "Mac", "role": "reader", "webbuildr": true}
	r.request(t, "POST", "pair", "", request, 201, &p)
	bridge := "webbuildr/" + p.ID
	poll := "pair/" + p.ID
	if p.SignIn != "https://login.example.test/signin/?request="+p.ID || len(p.Code) != 6 {
		t.Fatal("bad login URL")
	}
	r.request(t, "GET", bridge, p.Secret, nil, 403, nil)
	r.request(t, "GET", "status", key, nil, 401, nil)
	r.request(t, "GET", poll, key, nil, 404, nil)
	var info map[string]string
	r.request(t, "GET", bridge, key, nil, 200, &info)
	if info["name"] != "Mac" || info["role"] != "reader" || info["secret"] != "" || info["code"] != p.Code {
		t.Fatal("wrong review")
	}
	r.request(t, "POST", bridge, key, object{"code": "wrong"}, 403, nil)
	r.request(t, "GET", poll, p.Secret, nil, 202, nil)
	confirm := object{"code": p.Code}
	r.request(t, "POST", bridge, key, confirm, 200, nil)
	r.request(t, "POST", bridge, key, confirm, 404, nil)
	var ticket struct{ Token string }
	r.request(t, "GET", poll, p.Secret, nil, 200, &ticket)
	r.request(t, "GET", poll, p.Secret, nil, 404, nil)
	var state struct {
		Readers   []Device
		DeviceID  string
		Webbuildr bool
	}
	r.request(t, "GET", "status", ticket.Token, nil, 200, &state)
	if !state.Webbuildr || len(state.Readers) != 1 || state.DeviceID != p.ID || state.Readers[0].LastSeen == "" {
		t.Fatal("missing reader")
	}
	r.request(t, "POST", "pair", "", object{"name": "manual", "role": "reader"}, 201, &p)
	r.request(t, "GET", "webbuildr/"+p.ID, key, nil, 404, nil)
	r.request(t, "POST", "pair", "", request, 201, &p)
	r.mu.Lock()
	r.requests[p.ID].until = time.Now().Add(-time.Second)
	r.mu.Unlock()
	r.request(t, "POST", "webbuildr/"+p.ID, key, object{"code": p.Code}, 404, nil)

	station := start(t, Config{Name: "Linux"})
	station.request(t, "POST", "pair", "", request, 409, nil)
	var link map[string]string
	station.request(t, "POST", "listener/pair", station.owner, object{"url": r.url, "webbuildr": true}, 200, &link)
	if link["secret"] != "" || link["signIn"] == "" {
		t.Fatal("bad uploader handoff")
	}
	r.request(t, "POST", "webbuildr/"+link["id"], key, object{"code": link["code"]}, 200, nil)
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		var snapshot struct{ Workstations []Device }
		r.request(t, "GET", "status", ticket.Token, nil, 200, &snapshot)
		if len(snapshot.Workstations) == 1 && snapshot.Workstations[0].Name == "Linux" {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatal("uploader did not appear")
}

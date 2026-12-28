package server

import (
	"testing"
	"time"
)

func TestPauseResumeUploader(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	box := start(t, Config{Name: "M1-Macbook.local"})
	reader := box.pair(t, "reader")
	const route = "listener/uploads"
	disable := object{"enabled": false}
	box.request(t, "PUT", route, box.owner, disable, 409, nil)
	box.request(t, "PUT", route, box.owner, object{}, 400, nil)
	var p challenge
	box.request(t, "POST", "listener/pair", box.owner, object{"url": relay.url, "name": "M1 Macbook"}, 200, &p)
	box.request(t, "PUT", route, box.owner, disable, 409, nil)
	relay.request(t, "POST", "pair/"+p.ID+"/approve", relay.owner, object{}, 200, nil)
	type state struct {
		UploaderID, RelayState string
		CanToggleUploads       bool
		Pending                int
	}
	status := func() state {
		var result state
		box.request(t, "GET", "status", box.owner, nil, 200, &result)
		return result
	}
	eventually(t, func() bool { return status().RelayState == "connected" })
	if got := status(); got.UploaderID != p.ID || !got.CanToggleUploads {
		t.Fatal(got)
	}
	box.request(t, "PUT", route, reader.Token, disable, 403, nil)
	box.request(t, "PUT", route, box.owner, disable, 200, nil)
	box.request(t, "PUT", route, box.owner, disable, 200, nil)
	send(t, box.SMTPAddress(), "paused")
	box.stop()
	box = start(t, box.cfg)
	send(t, box.SMTPAddress(), "after restart")
	time.Sleep(150 * time.Millisecond)
	if s := status(); s.RelayState != "paused" || s.Pending != 2 || s.UploaderID != p.ID {
		t.Fatal(s)
	}
	if len(box.messages(t, reader.Token)) != 2 || len(relay.messages(t, relay.owner)) != 0 {
		t.Fatal("pause affected local capture or uploaded mail")
	}
	box.request(t, "PUT", route, box.owner, object{"enabled": true}, 200, nil)
	eventually(t, func() bool { return status().Pending == 0 && len(relay.messages(t, relay.owner)) == 2 })
	var fleet struct{ Workstations []Device }
	relay.request(t, "GET", "status", relay.owner, nil, 200, &fleet)
	if len(fleet.Workstations) != 1 || fleet.Workstations[0].ID != p.ID {
		t.Fatal(fleet)
	}
	box.request(t, "PUT", route, box.owner, disable, 200, nil)
	box.request(t, "DELETE", "listener/pair", box.owner, nil, 200, nil)
	if s := status(); s.RelayState != "off" || s.UploaderID != "" {
		t.Fatal(s)
	}
}

func TestExistingListenerLearnsUploaderID(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	grant := relay.pair(t, "uploader")
	box := start(t, Config{Name: "Mac"})
	if err := box.db.Save("upstream", object{"URL": relay.url, "Token": grant.Token}); err != nil {
		t.Fatal(err)
	}
	box.stop()
	box = start(t, box.cfg)
	eventually(t, func() bool {
		var result struct{ UploaderID string }
		box.request(t, "GET", "status", box.owner, nil, 200, &result)
		return result.UploaderID == grant.ID
	})
	var saved upstream
	if err := box.db.Load("upstream", &saved); err != nil || saved.DeviceID != grant.ID {
		t.Fatal("missing saved ID", err)
	}
}

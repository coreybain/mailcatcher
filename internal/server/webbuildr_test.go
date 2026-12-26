package server

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"testing"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/push"
)

// Test the Webbuildr HTTP handlers, storage, relay and listener together with
// an ephemeral native project. The external fixture never receives a mail body.
func TestWebbuildrNativeNotifications(t *testing.T) {
	root := os.Getenv("WEBBUILDR_DIR")
	if root == "" {
		t.Skip("set WEBBUILDR_DIR to the Webbuildr checkout with the native notification fixture")
	}
	key := make([]byte, 32)
	rand.Read(key)
	secret := hex.EncodeToString(key)
	sum := sha256.Sum256([]byte(secret))
	ctx, cancel := context.WithTimeout(context.Background(), 70*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, "node", "--import", "tsx", "apps/server/test/native-notify-local.ts")
	cmd.Dir = root
	cmd.Env = []string{
		"PATH=" + os.Getenv("PATH"), "HOME=" + os.Getenv("HOME"),
		"NOTIFY_TEST_KEY_SHA256=" + hex.EncodeToString(sum[:]),
		"NOTIFY_TEST_SLUG=postbox", "NOTIFY_TEST_ANDROID=mock",
	}
	cmd.Stderr = os.Stderr
	output, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Signal(os.Interrupt)
		if err := cmd.Wait(); err != nil && !t.Failed() {
			t.Error(err)
		}
	})
	lines := bufio.NewScanner(output)
	var origin string
	pattern := regexp.MustCompile(`^http://postbox\.localhost:[0-9]+$`)
	for lines.Scan() {
		if pattern.MatchString(lines.Text()) {
			origin = lines.Text()
			break
		}
	}
	if origin == "" {
		t.Fatal("Webbuildr fixture failed to start")
	}
	dir := filepath.Join(t.TempDir(), "relay")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	settings, _ := json.Marshal(map[string]string{"origin": origin, "key": secret})
	if err := os.WriteFile(filepath.Join(dir, "webbuildr.json"), settings, 0600); err != nil {
		t.Fatal(err)
	}
	caps, err := push.Check(ctx, dir)
	if err != nil || !caps.Live || !caps.Android || caps.APNs.Production || caps.APNs.Sandbox {
		t.Fatal("unexpected project capabilities", err)
	}
	home := start(t, Config{Name: "Test relay", Relay: true, Dir: dir})
	host := start(t, Config{Name: "Test workstation"})
	a, b := home.pair(t, "reader"), home.pair(t, "reader")
	for id, token := range map[string]string{phoneID: a.Token, otherID: b.Token} {
		home.request(t, "PUT", "push/"+id, token, object{"platform": "live"}, 200, nil)
	}
	send(t, host.SMTPAddress(), "Retained during pairing")
	var pair challenge
	host.request(t, "POST", "listener/pair", host.owner, object{"url": home.url}, 200, &pair)
	home.request(t, "POST", "pair/"+pair.ID+"/approve", a.Token, object{}, 200, nil)
	eventually(t, func() bool { return len(home.messages(t, a.Token)) == 1 && host.db.Pending() == 0 })
	feed := "push/" + phoneID + "/events"
	home.request(t, "GET", feed, b.Token, nil, http.StatusForbidden, nil)
	read := func(after string) push.Events {
		t.Helper()
		var events push.Events
		home.request(t, "GET", feed+"?after="+after, a.Token, nil, 200, &events)
		if len(events.MessageIDs) != 1 || len(events.Cursor) != 32 || events.Cursor == after {
			t.Fatalf("unexpected event count %d or cursor", len(events.MessageIDs))
		}
		return events
	}
	send(t, host.SMTPAddress(), "First alert")
	first := read("")
	send(t, host.SMTPAddress(), "Second alert")
	second := read(first.Cursor)
	if slices.Equal(first.MessageIDs, second.MessageIDs) {
		t.Fatal("feed did not advance")
	}
	var other push.Events
	home.request(t, "GET", "push/"+otherID+"/events", b.Token, nil, 200, &other)
	if !slices.Contains(other.MessageIDs, first.MessageIDs[0]) {
		t.Fatal("second installation did not receive the first notification")
	}
	// Upgrade just one installation. Only the final hop out of Webbuildr is
	// simulated. This exercises the same API on a different project's origin.
	home.request(t, "PUT", "push/"+otherID, b.Token, object{"platform": "android", "token": "TestOnly:Ab_12"}, 200, nil)
	home.request(t, "GET", "push/"+otherID+"/events", b.Token, nil, 404, nil)
	send(t, host.SMTPAddress(), "Android delivery")
	third := read(second.Cursor)
	accepted := false
	deadline := time.AfterFunc(10*time.Second, cancel)
	for lines.Scan() {
		if lines.Text() == "mock android accepted" {
			accepted = true
			break
		}
	}
	deadline.Stop()
	if !accepted {
		t.Fatal("Webbuildr did not forward the Android notification")
	}
	host.stop()
	var msg model.Message
	home.request(t, "GET", "messages/"+third.MessageIDs[0], b.Token, nil, 200, &msg)
	if msg.Subject != "Android delivery" {
		t.Fatal("Android reader could not fetch the notified message")
	}
	home.request(t, "GET", "messages/"+first.MessageIDs[0], a.Token, nil, 200, &msg)
	if msg.Subject != "First alert" || msg.Workstation != "Test workstation" {
		t.Fatal("older tap failed after workstation shutdown")
	}
	home.request(t, "DELETE", "push/"+phoneID, a.Token, nil, 204, nil)
	home.request(t, "GET", feed, a.Token, nil, 404, nil)
}

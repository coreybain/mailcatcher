package service

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"mailcatcher/internal/model"
	"mailcatcher/internal/update"
)

const testRequest = "abcdefghij_klmnop-qrst"

// helperFixture is a listener directory and a system directory, both owned by
// the test's user, who stands in for root.
func helperFixture(t *testing.T, platform string) manager {
	t.Helper()
	dir := t.TempDir()
	c := configuration(platform, "listener", "Workstation")
	c.root = os.Geteuid()
	c.file = filepath.Join(dir, "units", filepath.Base(c.file))
	c.binary = filepath.Join(dir, "bin", "mcatch")
	c.data = filepath.Join(dir, "state", c.user)
	for path, mode := range map[string]os.FileMode{filepath.Dir(c.file): 0755, filepath.Dir(c.binary): 0755, c.private(): 0700} {
		if err := os.MkdirAll(path, mode); err != nil {
			t.Fatal(err)
		}
	}
	if !c.mac {
		if err := os.Symlink(c.private(), c.data); err != nil {
			t.Fatal(err)
		}
	}
	return manager{config: c, out: io.Discard}
}

func TestRequestRoundTrip(t *testing.T) {
	for _, platform := range []string{"darwin", "linux"} {
		m := helperFixture(t, platform)
		listener := &Management{m.config}
		if _, err := m.takeRequest(time.Now()); !errors.Is(err, errNoRequest) {
			t.Fatal(err)
		}
		if err := listener.Request(testRequest); err != nil {
			t.Fatal(err)
		}
		if id, err := m.takeRequest(time.Now()); err != nil || id != testRequest {
			t.Fatal(id, err)
		}
		if _, err := m.takeRequest(time.Now()); !errors.Is(err, errNoRequest) {
			t.Fatal("a request must work once", err)
		}
		for _, id := range []string{"", "short", "../../etc/passwd-and-more", testRequest + "\n0.0.1", strings.Repeat("a", 33)} {
			if listener.Request(id) == nil {
				t.Fatalf("wrote %q", id)
			}
		}
	}
}

func TestHostileRequests(t *testing.T) {
	valid := testRequest + "\n"
	for name, plant := range map[string]func(t *testing.T, path, outside string) error{
		"symlink":       func(_ *testing.T, path, outside string) error { return os.Symlink(outside, path) },
		"dangling link": func(_ *testing.T, path, outside string) error { return os.Symlink(outside+"-missing", path) },
		"hard link":     func(_ *testing.T, path, outside string) error { return os.Link(outside, path) },
		"pipe":          func(_ *testing.T, path, _ string) error { return unix.Mkfifo(path, 0600) },
		"directory":     func(_ *testing.T, path, _ string) error { return os.Mkdir(path, 0600) },
		"public":        func(t *testing.T, path, _ string) error { writeTestFile(t, path, valid, 0644); return nil },
		"setuid": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, valid, 0600)
			return os.Chmod(path, 0600|os.ModeSetuid)
		},
		"empty": func(t *testing.T, path, _ string) error { writeTestFile(t, path, "", 0600); return nil },
		"large": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, strings.Repeat("a", 65), 0600)
			return nil
		},
		"version": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, testRequest+" 0.1.0\n", 0600)
			return nil
		},
		"url": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, "https://example.test/mcatch\n", 0600)
			return nil
		},
		"path": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, "/tmp/evil-binary-here\n", 0600)
			return nil
		},
		"flag": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, "--mode=relay --x\n", 0600)
			return nil
		},
		"two lines": func(t *testing.T, path, _ string) error { writeTestFile(t, path, valid+valid, 0600); return nil },
		"nul":       func(t *testing.T, path, _ string) error { writeTestFile(t, path, testRequest+"\x00", 0600); return nil },
		"old": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, valid, 0600)
			at := time.Now().Add(-time.Hour)
			return os.Chtimes(path, at, at)
		},
		"future": func(t *testing.T, path, _ string) error {
			writeTestFile(t, path, valid, 0600)
			at := time.Now().Add(time.Hour)
			return os.Chtimes(path, at, at)
		},
	} {
		t.Run(name, func(t *testing.T) {
			m := helperFixture(t, "darwin")
			path := filepath.Join(m.private(), requestFile)
			outside := filepath.Join(t.TempDir(), "outside")
			writeTestFile(t, outside, valid, 0600)
			if err := plant(t, path, outside); err != nil {
				t.Fatal(err)
			}
			m.exec = func(path string, args ...string) (string, error) {
				t.Fatal("ran something for a hostile request", path, args)
				return "", nil
			}
			done := make(chan error, 1)
			go func() { done <- m.answerRequests(false) }()
			select {
			case err := <-done:
				if err == nil {
					t.Fatal("accepted")
				}
			case <-time.After(3 * time.Second):
				t.Fatal("root got stuck")
			}
			if fileExists(path) {
				t.Fatal("left the request in place, which would start the helper again")
			}
			if fileExists(m.statusFile()) || readTestFile(t, outside) != valid {
				t.Fatal("a refused request changed a file")
			}
		})
	}

	// Someone who controls the name keeps a second one to the same file.
	m := helperFixture(t, "darwin")
	path := filepath.Join(m.private(), requestFile)
	writeTestFile(t, path, valid, 0600)
	if err := os.Link(path, path+".kept"); err != nil {
		t.Fatal(err)
	}
	if _, err := m.takeRequest(time.Now()); err == nil {
		t.Fatal("accepted a file that has another name")
	}

	// The directory itself must be the private one.
	writeTestFile(t, path, valid, 0600)
	if err := os.Chmod(m.data, 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := m.takeRequest(time.Now()); err == nil {
		t.Fatal("accepted a public data directory")
	}
	if err := os.Rename(m.data, m.data+"-real"); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(m.data+"-real", 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(m.data+"-real", m.data); err != nil {
		t.Fatal(err)
	}
	if _, err := m.takeRequest(time.Now()); err == nil {
		t.Fatal("followed a linked data directory")
	}
}

// Swap the request as fast as possible while root reads it. Every accepted
// value must still be a plain ID.
func TestRequestRace(t *testing.T) {
	m := helperFixture(t, "darwin")
	path := filepath.Join(m.private(), requestFile)
	secret := filepath.Join(t.TempDir(), "secret")
	writeTestFile(t, secret, "root-only-secret-value\n", 0600)
	stop, done := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		for i := 0; ; i++ {
			select {
			case <-stop:
				return
			default:
			}
			next := fmt.Sprintf("%s.%d", path, i%3)
			os.Remove(next)
			switch i % 3 {
			case 0:
				os.WriteFile(next, []byte(testRequest+"\n"), 0600)
			case 1:
				os.Symlink(secret, next)
			case 2:
				os.WriteFile(next, []byte("https://example.test\n"), 0600)
			}
			os.Rename(next, path)
		}
	}()
	taken := 0
	for deadline := time.Now().Add(500 * time.Millisecond); time.Now().Before(deadline); {
		if id, err := m.takeRequest(time.Now()); err == nil {
			taken++
			if id != testRequest {
				t.Fatal("read something else", id)
			}
		}
	}
	close(stop)
	<-done
	if taken == 0 {
		t.Log("no swap won the race in this run")
	}
}

func TestStatusIsOnlyReadFromRoot(t *testing.T) {
	m := helperFixture(t, "linux")
	listener := &Management{m.config}
	if _, ok := listener.Progress(); ok {
		t.Fatal("status before any request")
	}
	if update.Configured() {
		t.Skip("release build")
	}
	if err := listener.Request(testRequest); err != nil {
		t.Fatal(err)
	}
	if err := m.answerRequests(false); err != nil {
		t.Fatal(err)
	}
	status, ok := listener.Progress()
	if !ok || status.ID != testRequest || status.State != "failed" || !strings.Contains(status.Detail, "no release source") || status.UpdatedAt.IsZero() {
		t.Fatal(status, ok)
	}
	if info, err := os.Lstat(m.statusFile()); err != nil || info.Mode().Perm() != 0644 {
		t.Fatal(info, err)
	}
	if err := os.Chmod(m.statusFile(), 0666); err != nil {
		t.Fatal(err)
	}
	if _, ok := listener.Progress(); ok {
		t.Fatal("trusted a status anyone can write")
	}
	listener.root++
	if err := os.Chmod(m.statusFile(), 0644); err != nil {
		t.Fatal(err)
	}
	if _, ok := listener.Progress(); ok {
		t.Fatal("trusted a status that isn't from root")
	}
}

func TestUpgradeReportsProgress(t *testing.T) {
	const old, next = "0.9.9", "0.10.0"
	for _, tc := range []struct {
		name   string
		busy   int // the preflight that finds an active run
		broken []string
		want   []string
		reason string
	}{
		{name: "success", want: []string{"downloading", "verifying", "restarting", "checking"}},
		{name: "rolled back", broken: []string{next}, want: []string{"downloading", "verifying", "restarting", "checking", "restoring", "restored"}},
		{name: "not restored", broken: []string{next, old}, want: []string{"downloading", "verifying", "restarting", "checking", "restoring"}, reason: "in person"},
		{name: "run began while telling", busy: 2, want: []string{"downloading", "verifying", "restarting"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := helperFixture(t, "darwin")
			writeTestFile(t, m.binary, old, 0755)
			m.exec = func(path string, args ...string) (string, error) {
				if slices.Equal(args, []string{"version"}) {
					return readTestFile(t, path), nil
				}
				return "", nil
			}
			var states []string
			m.progress = func(p progress) { states = append(states, p.state) }
			fetch := func(_ context.Context, dir string) (string, error) {
				path := filepath.Join(dir, "asset")
				writeTestFile(t, path, next, 0600)
				return path, nil
			}
			checks := 0
			before := func() error {
				if checks++; checks == tc.busy {
					return errActiveRuns
				}
				return nil
			}
			verify := func(version string) error {
				if slices.Contains(tc.broken, version) {
					return errors.New("no answer")
				}
				return nil
			}
			err := m.upgrade(t.Context(), old, next, fetch, before, verify)
			if !slices.Equal(states, tc.want) {
				t.Fatal(states, err)
			}
			if tc.reason != "" && !strings.Contains(reason(err), tc.reason) {
				t.Fatal(reason(err))
			}
			if tc.busy > 0 && (!errors.Is(err, errActiveRuns) || readTestFile(t, m.binary) != old) {
				t.Fatal("replaced the listener under an active run", err)
			}
		})
	}
	// Reasons reach another computer. They never quote paths or output.
	for _, err := range []error{errors.New("open /private/var/db/x: denied"), fmt.Errorf("%w: http://127.0.0.1", errPreflight), &failedRestore{errors.New("/Library/x")}, update.ErrDisabled} {
		if text := reason(err); strings.ContainsAny(text, "/") {
			t.Fatal(text)
		}
	}
}

func TestManagementCLI(t *testing.T) {
	for _, platform := range []string{"darwin", "linux"} {
		c := configuration(platform, "listener", "Workstation")
		dryRun := func(args ...string) string {
			t.Helper()
			var out bytes.Buffer
			if code := run(append(args, "--dry-run"), platform, 501, &out, &out); code != 0 {
				t.Fatalf("%q: %s", args, out.String())
			}
			return out.String()
		}
		enable, disable, remove := dryRun("enable-management"), dryRun("disable-management"), dryRun("uninstall")
		if strings.Contains(dryRun("install", "--name", "Workstation"), manageMarker) {
			t.Fatal("management must start off")
		}
		for _, def := range c.management() {
			contains(t, enable, "Write "+def.path, def.body)
			contains(t, disable, "Remove "+def.path)
			contains(t, remove, "Remove "+def.path)
		}
		contains(t, disable, "Remove "+c.statusFile())
		contains(t, remove, "Remove "+c.statusFile())
		contains(t, dryRun(answer), filepath.Join(c.private(), requestFile), c.statusFile())
		if strings.Contains(disable, "Remove "+c.binary+"\n") || strings.Contains(disable, "Remove "+c.file+"\n") {
			t.Fatal("turning management off removed the service")
		}
		if strings.HasPrefix(c.statusFile(), c.data) {
			t.Fatal("root must not write in the listener's directory")
		}
		body := c.management()[0].body
		if c.mac {
			var plist struct {
				Args []string `xml:"dict>array>string"`
			}
			if err := xml.Unmarshal([]byte(body), &plist); err != nil {
				t.Fatal(err)
			}
			if want := []string{c.binary, "service", answer, "--mode", "listener", "/private/var/db/mcatch-listener/update.request"}; !slices.Equal(plist.Args, want) {
				t.Fatal(plist.Args)
			}
			contains(t, enable, "bootstrap system /Library/LaunchDaemons/dev.mcatch.listener.manage.plist")
			contains(t, disable, "bootout system/dev.mcatch.listener.manage")
			if runtime.GOOS == "darwin" {
				lint := exec.Command("/usr/bin/plutil", "-lint", "-")
				lint.Stdin = strings.NewReader(body)
				if out, err := lint.CombinedOutput(); err != nil {
					t.Fatalf("%v\n%s", err, out)
				}
			}
		} else {
			contains(t, body, "ExecStart=/opt/mcatch/mcatch-listener service answer-request --mode listener", "ReadWritePaths=/opt/mcatch /var/lib/private/mcatch-listener", "ProtectSystem=strict")
			contains(t, enable, "PathChanged=/var/lib/private/mcatch-listener/update.request", "enable --now mcatch-listener-manage.path")
			contains(t, disable, "disable --now mcatch-listener-manage.path")
		}
		for _, action := range []string{"enable-management", "disable-management", answer} {
			if code := run([]string{action}, platform, 501, io.Discard, io.Discard); code != 1 {
				t.Fatalf("unprivileged %s returned %d", action, code)
			}
			if code := run([]string{action, "--mode", "relay", "--dry-run"}, platform, 501, io.Discard, io.Discard); code != 2 {
				t.Fatalf("%s accepted a relay", action)
			}
		}
	}
}

func TestManagementFiles(t *testing.T) {
	for _, platform := range []string{"darwin", "linux"} {
		m := helperFixture(t, platform)
		writeTestFile(t, m.file, "original service", 0644)
		var calls []string
		m.exec = func(path string, args ...string) (string, error) {
			calls = append(calls, strings.Join(args, " "))
			return "", nil
		}
		listener := &Management{m.config}
		if listener.Enabled() {
			t.Fatal("on by default")
		}
		if err := m.setManagement(true, false, 0); err != nil || !listener.Enabled() {
			t.Fatal(err)
		}
		if err := m.writeStatus(model.Command{State: "done"}); err != nil {
			t.Fatal(err)
		}
		for _, call := range calls {
			if strings.HasSuffix(call, m.unit) {
				t.Fatal("turning management on touched the listener itself", call)
			}
		}
		// A file the listener could have written does not count.
		trigger := m.management()[len(m.management())-1].path
		if err := os.Chmod(trigger, 0666); err != nil {
			t.Fatal(err)
		}
		if listener.Enabled() {
			t.Fatal("trusted a unit anyone can write")
		}
		if err := os.Chmod(trigger, 0644); err != nil {
			t.Fatal(err)
		}
		// A reinstall keeps the choice and refreshes an older definition.
		writeTestFile(t, trigger, "older definition", 0644)
		if err := m.keepJobs(false, 0, 1); err != nil || !listener.Enabled() || fileExists(m.schedule()[0].path) {
			t.Fatal("reinstall lost the choice", err)
		}
		if err := m.setManagement(false, false, len(m.management())); err != nil || listener.Enabled() || fileExists(m.statusFile()) {
			t.Fatal("not removed", err)
		}
		if readTestFile(t, m.file) != "original service" {
			t.Fatal("changed the service definition")
		}
	}
	m := helperFixture(t, "linux")
	if err := m.keepJobs(false, 0, 0); err != nil || (&Management{m.config}).Enabled() {
		t.Fatal("a reinstall turned management on", err)
	}
	if ListenerManagement(t.TempDir()) != nil || ListenerManagement(ListenerDirectory()) == nil {
		t.Fatal("only the installed listener can be managed")
	}
}

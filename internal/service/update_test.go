package service

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/update"
)

func writeTestFile(t *testing.T, path, body string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, []byte(body), mode); err != nil {
		t.Fatal(err)
	}
}

func readTestFile(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestUpgrade(t *testing.T) {
	const old, newVersion = "0.9.9", "0.10.0"
	for _, tc := range []struct {
		step, version string
		restarts      int
	}{
		{"success", newVersion, 1},
		{"download", newVersion, 0},
		{"mismatch", newVersion, 0},
		{"cancel", newVersion, 0},
		{"symlink", newVersion, 0},
		{"busy", newVersion, 0},
		{"status unavailable", newVersion, 0},
		{"restart", newVersion, 2},
		{"health", newVersion, 2},
		{"rollback-health", newVersion, 2},
		{"downgrade", "0.9.8", 0},
		{"same", old, 0},
	} {
		for _, platform := range []string{"darwin", "linux"} {
			t.Run(platform+"/"+tc.step, func(t *testing.T) {
				dir := t.TempDir()
				m := manager{config: configuration(platform, "relay", "")}
				m.binary = filepath.Join(dir, "mcatch")
				m.file = filepath.Join(dir, "definition")
				m.data = filepath.Join(dir, "private")
				if err := os.Mkdir(m.data, 0700); err != nil {
					t.Fatal(err)
				}
				token := filepath.Join(m.data, "owner.token")
				writeTestFile(t, m.binary, old, 0755)
				writeTestFile(t, m.file, "unchanged settings", 0644)
				writeTestFile(t, token, "unchanged token", 0600)
				original, err := os.Stat(m.binary)
				if err != nil {
					t.Fatal(err)
				}
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				var restarted, verified []string
				staged := false
				checked := false
				m.exec = func(path string, args ...string) (string, error) {
					if slices.Equal(args, []string{"version"}) {
						if filepath.Dir(filepath.Dir(path)) != dir || readTestFile(t, m.binary) != old {
							t.Fatal("unexpected staged version check")
						}
						if tc.step == "mismatch" {
							return "0.8.1", nil
						}
						staged = true
						return readTestFile(t, path), nil
					}
					if !checked {
						t.Fatal("restarted without a preflight check")
					}
					switch platform {
					case "darwin":
						if path != launchctl || !slices.Equal(args, []string{"kickstart", "-k", "system/" + m.unit}) {
							t.Fatal("unexpected launchd command", path, args)
						}
					case "linux":
						if path != systemctl || !slices.Equal(args, []string{"restart", m.unit}) {
							t.Fatal("unexpected systemd command", path, args)
						}
					}
					restarted = append(restarted, readTestFile(t, m.binary))
					if tc.step == "restart" && len(restarted) == 1 {
						return "", errors.New("restart failed")
					}
					return "", nil
				}
				fetch := func(ctx context.Context, staging string) (string, error) {
					if !update.Newer(tc.version, old) {
						t.Fatal("downloaded an older or equal version")
					}
					if filepath.Dir(staging) != dir {
						t.Fatal("download outside binary filesystem")
					}
					path := filepath.Join(staging, "asset")
					if tc.step == "symlink" {
						return path, os.Symlink(token, path)
					}
					writeTestFile(t, path, newVersion, 0600)
					if tc.step == "download" {
						return "", errors.New("download failed")
					}
					if tc.step == "cancel" {
						cancel()
					}
					return path, nil
				}
				verify := func(version string) error {
					verified = append(verified, version)
					if version != readTestFile(t, m.binary) {
						t.Fatal("checking the wrong installation")
					}
					if (tc.step == "health" && version == newVersion) || tc.step == "rollback-health" {
						return errors.New("not healthy")
					}
					return nil
				}
				before := func() error {
					if !staged || readTestFile(t, m.binary) != old {
						t.Fatal("preflight should run between staging and replacement")
					}
					checked = true
					switch tc.step {
					case "busy":
						return errActiveRuns
					case "status unavailable":
						return errors.New("missing status")
					}
					return nil
				}
				err = m.upgrade(ctx, old, tc.version, fetch, before, verify)
				if tc.step == "busy" && !errors.Is(err, errActiveRuns) {
					t.Fatal("lost active run deferral", err)
				}
				if (err == nil) != (tc.step == "success") {
					t.Fatal("unexpected result", err)
				}
				if tc.step == "rollback-health" && !strings.Contains(err.Error(), "restored") {
					t.Fatal("rollback failure hidden", err)
				}
				if len(restarted) != tc.restarts {
					t.Fatal("unexpected restarts", restarted, err)
				}
				if tc.restarts == 2 && !slices.Equal(restarted, []string{newVersion, old}) {
					t.Fatal("did not restore original", restarted)
				}
				if tc.restarts > 0 && (len(verified) == 0 || verified[len(verified)-1] != restarted[len(restarted)-1]) {
					t.Fatal("missing health check", verified)
				}
				now, err := os.Stat(m.binary)
				if err != nil || now.Mode().Perm() != 0755 || os.SameFile(original, now) == (tc.step == "success") {
					t.Fatal("wrong installed executable", err)
				}
				if readTestFile(t, m.file) != "unchanged settings" || readTestFile(t, token) != "unchanged token" {
					t.Fatal("service settings or identity changed")
				}
				if entries, err := os.ReadDir(dir); err != nil || len(entries) != 3 {
					t.Fatal("leftover staging files", entries, err)
				}
			})
		}
	}
}

func TestHealthRequiresActualVersionAndMode(t *testing.T) {
	const secret = "secret"
	for _, tc := range []struct {
		mode, version string
		status        int
		healthy       bool
	}{
		{"relay", "1.2.3", 200, true},
		{"listener", "1.2.3", 200, false},
		{"relay", "1.2.2", 200, false},
		{"relay", "1.2.3", 401, false},
		{"relay", "1.2.3", 302, false},
	} {
		t.Run(fmt.Sprintf("%s-%s-%d", tc.mode, tc.version, tc.status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "GET" || r.URL.Path != "/v1/status" || r.Header.Get("Authorization") != "Bearer "+secret {
					t.Error("unexpected or redirected health request")
					w.WriteHeader(400)
					return
				}
				if tc.status == 302 {
					w.Header().Set("Location", "/elsewhere")
				}
				w.WriteHeader(tc.status)
				fmt.Fprintf(w, "{\"mode\":%q,\"version\":%q}", tc.mode, tc.version)
			}))
			defer server.Close()
			c := configuration("linux", "relay", "")
			c.http = strings.TrimPrefix(server.URL, "http://")
			if _, err := c.readStatus(t.Context(), secret, "1.2.3"); (err == nil) != tc.healthy {
				t.Fatal("unexpected health result")
			}
		})
	}
}

func TestPrivateTokenOnly(t *testing.T) {
	for _, platform := range []string{"linux", "darwin"} {
		t.Run(platform, func(t *testing.T) {
			c := configuration(platform, "listener", "")
			c.data = filepath.Join(t.TempDir(), c.user)
			actual := c.data
			if !c.mac {
				actual = filepath.Join(filepath.Dir(c.data), "private", c.user)
				if err := os.Symlink(actual, c.data); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.MkdirAll(actual, 0700); err != nil {
				t.Fatal(err)
			}
			key := filepath.Join(actual, "owner.token")
			token := strings.Repeat("A", 43)
			writeTestFile(t, key, token+"\n", 0600)
			if read, err := c.readOwnerToken(); err != nil || read != token {
				t.Fatal("could not read token", err)
			}
			if err := os.Chmod(key, 0644); err != nil {
				t.Fatal(err)
			}
			if _, err := c.readOwnerToken(); err == nil {
				t.Fatal("accepted public owner token")
			}
			if err := os.Rename(key, key+".old"); err != nil {
				t.Fatal(err)
			}
			if err := os.Chmod(key+".old", 0600); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(key+".old", key); err != nil {
				t.Fatal(err)
			}
			if _, err := c.readOwnerToken(); err == nil {
				t.Fatal("followed token symlink")
			}
		})
	}
}

func TestDelegateUsesInstalledBinary(t *testing.T) {
	for _, action := range []string{"check", "update", "enable-updates"} {
		var out bytes.Buffer
		m := manager{config: configuration("linux", "relay", ""), out: &out}
		m.exec = func(path string, args ...string) (string, error) {
			if path != "/opt/mcatch/mcatch-relay" || !slices.Equal(args, []string{"service", action, "--mode", "relay"}) {
				t.Fatalf("wrong CLI %q %q", path, args)
			}
			return "installed release info", nil
		}
		if err := m.delegate(action); err != nil || out.String() != "installed release info\n" {
			t.Fatal(err)
		}
	}
}

func TestNoInstalledSourceNoUpdates(t *testing.T) {
	if update.Configured() {
		t.Skip("release build")
	}
	m := manager{config: configuration("linux", "listener", ""), out: io.Discard}
	m.automatic = true
	m.file = filepath.Join(t.TempDir(), "unused", m.unit)
	m.binary = filepath.Join(t.TempDir(), "unused", m.user)
	if err := m.apply("install", false); !errors.Is(err, update.ErrDisabled) {
		t.Fatal("unconfigured install should stop before accessing the service manager", err)
	}
	for _, apply := range []bool{false, true} {
		if err := m.updateService(apply, false); !errors.Is(err, update.ErrDisabled) {
			t.Fatal("expected updates disabled", err)
		}
	}
}

func TestWaitHealthy(t *testing.T) {
	var calls int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if calls == 1 {
			w.WriteHeader(503)
			return
		}
		io.WriteString(w, "{\"mode\":\"listener\",\"version\":\"1.0.2\"}")
	}))
	c := config{mode: "listener", http: strings.TrimPrefix(server.URL, "http://")}
	start := time.Now()
	err := c.waitHealthy("fake", "1.0.2")
	server.Close()
	if err != nil || calls < 3 || time.Since(start) < time.Second-50*time.Millisecond {
		t.Fatal("health check did not wait for stable service", calls, err)
	}
}

func TestUpdatePreflight(t *testing.T) {
	for _, tc := range []struct {
		name, mode, body string
		ok, busy         bool
	}{
		{"idle", "listener", `{"mode":"listener","version":"1.0.0","activeRuns":0}`, true, false},
		{"active", "listener", `{"mode":"listener","version":"1.0.0","activeRuns":2}`, false, true},
		{"missing", "listener", `{"mode":"listener","version":"1.0.0"}`, false, false},
		{"invalid", "listener", `{"mode":"listener","version":"1.0.0","activeRuns":-1}`, false, false},
		{"relay", "relay", `{"mode":"relay","version":"1.0.0"}`, true, false},
		{"another mode", "relay", `{"mode":"listener","version":"1.0.0","activeRuns":0}`, false, false},
		{"another version", "relay", `{"mode":"relay","version":"1.0.1"}`, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Header.Get("Authorization") != "Bearer fake" {
					w.WriteHeader(401)
					return
				}
				io.WriteString(w, tc.body)
			}))
			defer s.Close()
			c := config{mode: tc.mode, http: strings.TrimPrefix(s.URL, "http://")}
			err := c.preflight(t.Context(), "fake", "1.0.0")
			if tc.ok != (err == nil) || tc.busy != errors.Is(err, errActiveRuns) {
				t.Fatal("wrong preflight decision", err)
			}
		})
	}
}

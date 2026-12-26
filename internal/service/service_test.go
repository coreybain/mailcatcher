package service

import (
	"bytes"
	"encoding/xml"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func contains(t *testing.T, got string, want ...string) {
	t.Helper()
	for _, text := range want {
		if !strings.Contains(got, text) {
			t.Errorf("missing %q in:\n%s", text, got)
		}
	}
}

func TestSystemd(t *testing.T) {
	c := configuration("linux", "listener", `Linux 01 "%i" $HOME \`)
	body := c.systemd()
	contains(t, body,
		`ExecStart=/opt/mcatch/mcatch-listener serve --name "Linux 01 \"%%i\" $$HOME \\" --data-dir /var/lib/mcatch-listener --smtp 127.0.0.1:1025 --http 127.0.0.1:1080`,
		"WantedBy=multi-user.target", "Restart=always", "DynamicUser=yes", "User=mcatch-listener",
		"StateDirectory=mcatch-listener", "StateDirectoryMode=0700", "UMask=0077", "NoNewPrivileges=yes")
	if strings.Contains(body, "network-online") {
		t.Error("local capture should start without an upstream connection")
	}
}

func TestLaunchd(t *testing.T) {
	for _, mode := range []string{"listener", "relay"} {
		c := configuration("darwin", mode, `Mac "01" & <lab> %i $HOME`)
		body := c.launchd()
		var plist struct {
			Args []string `xml:"dict>array>string"`
		}
		if err := xml.Unmarshal([]byte(body), &plist); err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(plist.Args, c.arguments()) {
			t.Fatalf("ProgramArguments = %q, want %q", plist.Args, c.arguments())
		}
		contains(t, body, "<key>Label</key><string>dev.mcatch."+mode+"</string>",
			"<key>UserName</key><string>_mcatch"+mode+"</string>",
			"<key>GroupName</key><string>_mcatch"+mode+"</string>",
			"<key>RunAtLoad</key><true/>", "<key>KeepAlive</key><true/>", "<key>Umask</key><integer>63</integer>")
		if runtime.GOOS == "darwin" {
			check := exec.Command("/usr/bin/plutil", "-lint", "-")
			check.Stdin = strings.NewReader(body)
			if output, err := check.CombinedOutput(); err != nil {
				t.Fatalf("plutil: %v\n%s", err, output)
			}
		}
	}
}

func TestCLI(t *testing.T) {
	for _, tc := range []struct {
		args []string
		code int
	}{
		{nil, 2},
		{[]string{"bad"}, 2},
		{[]string{"--help"}, 0},
		{[]string{"install", "-h"}, 0},
		{[]string{"install", "--dry-run"}, 2},
		{[]string{"install", "--name", "--dry-run"}, 2},
		{[]string{"install", "--name", "   ", "--dry-run"}, 2},
		{[]string{"install", "--name", "foo\nExecStart=x", "--dry-run"}, 2},
		{[]string{"install", "--name", "\xff", "--dry-run"}, 2},
		{[]string{"status", "--mode", "other"}, 2},
		{[]string{"uninstall", "listener"}, 2},
		{[]string{"status", "--name", "copy"}, 2},
		{[]string{"install", "--name", "Linux 01"}, 1},
		{[]string{"uninstall"}, 1},
	} {
		var out bytes.Buffer
		if got := run(tc.args, "linux", 501, &out, &out); got != tc.code || out.Len() == 0 {
			t.Errorf("%q returned %d, want %d. Output: %s", tc.args, got, tc.code, out.String())
		}
	}
	if got := run([]string{"status"}, "unsupported", 501, io.Discard, io.Discard); got != 1 {
		t.Errorf("unsupported platform returned %d", got)
	}
}

func TestDryRun(t *testing.T) {
	for _, platform := range []string{"linux", "darwin"} {
		for _, mode := range []string{"listener", "relay"} {
			c := configuration(platform, mode, "Linux 01")
			for _, action := range []string{"install", "status", "uninstall"} {
				args := []string{action, "--dry-run"}
				if mode != "listener" {
					args = append(args, "--mode", mode)
				}
				if action == "install" {
					args = append(args, "--name", c.name)
				}
				var out bytes.Buffer
				if code := run(args, platform, 501, &out, &out); code != 0 {
					t.Fatalf("%s %v returned %d: %s", platform, args, code, out.String())
				}
				s := out.String()
				contains(t, s, "Dry run", c.unit, c.data, c.http)
				if mode == "relay" {
					if strings.Contains(s, "smtp") || strings.Contains(s, "1025") || strings.Contains(s, "listener") {
						t.Errorf("relay included listener settings: %s", s)
					}
				} else {
					contains(t, s, "127.0.0.1:1025", "127.0.0.1:1080")
				}
				if action == "install" {
					contains(t, s, "Linux 01", c.binary, c.file, c.user)
					if platform == "linux" {
						contains(t, s, "daemon-reload", "enable "+c.unit, "restart "+c.unit)
						if mode == "relay" {
							contains(t, s, `/opt/mcatch/mcatch-relay relay --name "Linux 01" --data-dir /var/lib/mcatch-relay --http 127.0.0.1:1081`)
						}
					} else {
						contains(t, s, "enable system/"+c.unit, "bootstrap system "+c.file)
					}
				}
				if action == "uninstall" {
					contains(t, s, "Remove "+c.file, "Remove "+c.binary, "Preserving "+c.data)
					if platform == "linux" {
						contains(t, s, "disable --now "+c.unit, "daemon-reload")
					} else {
						contains(t, s, "bootout system/"+c.unit)
					}
				}
			}
		}
	}
}

func TestStatusDoesNotPrintLaunchEnvironment(t *testing.T) {
	var out bytes.Buffer
	m := manager{config: configuration("darwin", "listener", ""), out: &out}
	m.exec = func(path string, args ...string) (string, error) {
		if path != launchctl || !slices.Equal(args, []string{"print", "system/dev.mcatch.listener"}) {
			t.Fatalf("unexpected command %q %q", path, args)
		}
		return "state = running\n\tpid = 123\n\tenvironment = {\n\t\tKEY => private\n\t}", nil
	}
	if err := m.status(); err != nil || out.String() != "state = running\npid = 123\n" {
		t.Fatalf("status = %q, error %v", out.String(), err)
	}
}

func TestFailedCopyKeepsPreviousVersion(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mcatch")
	if err := replace(path, strings.NewReader("working"), 0755); err != nil {
		t.Fatal(err)
	}
	r, w := io.Pipe()
	w.CloseWithError(io.ErrUnexpectedEOF)
	if err := replace(path, r, 0755); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("copy error = %v", err)
	}
	got, err := os.ReadFile(path)
	if err != nil || string(got) != "working" {
		t.Fatalf("previous version = %q, %v", got, err)
	}
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0755 {
		t.Fatalf("executable mode: %v, %v", info, err)
	}
}

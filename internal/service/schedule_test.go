package service

import (
	"bytes"
	"encoding/xml"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestServiceUpdateCLI(t *testing.T) {
	for _, platform := range []string{"darwin", "linux"} {
		for _, mode := range []string{"listener", "relay"} {
			t.Run(platform+"/"+mode, func(t *testing.T) {
				c := configuration(platform, mode, "Service")
				dryRun := func(action string, opts ...string) string {
					t.Helper()
					args := append([]string{action, "--mode", mode, "--dry-run"}, opts...)
					var output bytes.Buffer
					if code := run(args, platform, 501, &output, &output); code != 0 {
						t.Fatalf("dry run %q failed: %s", args, output.String())
					}
					return output.String()
				}
				if strings.Contains(dryRun("install", "--name", c.name), updateMarker) {
					t.Fatal("schedule enabled by default")
				}
				install := dryRun("install", "--name", c.name, "--auto-update")
				enable := dryRun("enable-updates")
				disable := dryRun("disable-updates")
				remove := dryRun("uninstall")
				for _, def := range c.schedule() {
					contains(t, install, def.path, def.body)
					contains(t, enable, def.path, def.body)
					contains(t, disable, "Remove "+def.path)
					contains(t, remove, "Remove "+def.path)
				}
				if strings.Contains(disable, "Remove "+c.binary+"\n") || strings.Contains(disable, "Remove "+c.file+"\n") {
					t.Fatal("disabling updates uninstalled the service")
				}
				preview := dryRun("update")
				contains(t, preview, c.binary, "/v1/status", "Restore")
				plan := dryRun("check")
				contains(t, plan, c.binary, "signed GitHub Releases")
				if strings.Contains(plan, "restart") || strings.Contains(plan, "kickstart") {
					t.Error("check should never restart")
				}
				if c.mac {
					var plist struct {
						Args []string `xml:"dict>array>string"`
					}
					body := c.schedule()[0].body
					if err := xml.Unmarshal([]byte(body), &plist); err != nil {
						t.Fatal(err)
					}
					if !slices.Equal(plist.Args, []string{c.binary, "service", "update", "--mode", mode}) {
						t.Fatal("wrong launchd arguments", plist.Args)
					}
					contains(t, enable, "<key>UserName</key><string>root</string>", "<key>StartInterval</key><integer>21600</integer>", "<key>RunAtLoad</key><true/>", "bootstrap system "+c.schedule()[0].path)
					contains(t, disable, "bootout system/"+c.unit+".update")
					contains(t, preview, "kickstart -k system/"+c.unit)
				} else {
					contains(t, enable, "ExecStart="+c.binary+" service update --mode "+mode, "User=root", "OnBootSec=5min", "OnUnitActiveSec=6h", "enable --now mcatch-"+mode+"-update.timer")
					contains(t, disable, "disable --now mcatch-"+mode+"-update.timer")
					contains(t, preview, "restart "+c.unit)
				}
			})
		}
	}
	for _, action := range []string{"enable-updates", "disable-updates", "update"} {
		if code := run([]string{action}, "linux", 501, io.Discard, io.Discard); code != 1 {
			t.Fatalf("unprivileged %s returned %d", action, code)
		}
	}
	if code := run([]string{"update", "--auto-update"}, "linux", 501, io.Discard, io.Discard); code != 2 {
		t.Fatalf("accepted unexpected flag: %d", code)
	}
}

func TestScheduleFilesAndCleanup(t *testing.T) {
	for _, platform := range []string{"darwin", "linux"} {
		t.Run(platform, func(t *testing.T) {
			dir := t.TempDir()
			m := manager{config: configuration(platform, "relay", "Private name"), out: io.Discard}
			m.file = filepath.Join(dir, filepath.Base(m.file))
			m.binary = filepath.Join(dir, "relay")
			m.data = filepath.Join(dir, "data")
			writeTestFile(t, m.file, "original service", 0644)
			writeTestFile(t, m.binary, "original binary", 0755)
			writeTestFile(t, m.data, "retained pairing", 0600)
			m.exec = func(path string, args ...string) (string, error) {
				if path != systemctl && path != launchctl {
					t.Fatal("unexpected executable", path)
				}
				if slices.Contains(args, "restart") || slices.Contains(args, "kickstart") {
					t.Fatal("schedule change restarted service")
				}
				return "", nil
			}
			if err := m.setSchedule(true, false, 0); err != nil {
				t.Fatal(err)
			}
			defs := m.schedule()
			for _, def := range defs {
				if readTestFile(t, def.path) != def.body {
					t.Fatal("incorrect definition", def.path)
				}
				if info, err := os.Lstat(def.path); err != nil || info.Mode().Perm() != 0644 {
					t.Fatal("wrong mode", err)
				}
			}
			if err := m.setSchedule(false, false, len(defs)); err != nil {
				t.Fatal(err)
			}
			for _, def := range defs {
				if fileExists(def.path) {
					t.Fatal("schedule file remained after disable", def.path)
				}
			}
			if readTestFile(t, m.file) != "original service" || readTestFile(t, m.binary) != "original binary" || readTestFile(t, m.data) != "retained pairing" {
				t.Fatal("changed service or data")
			}
			if err := os.Symlink(m.file, defs[0].path); err != nil {
				t.Fatal(err)
			}
			if _, err := m.scheduleState(); err == nil {
				t.Fatal("accepted linked schedule")
			}
		})
	}
}

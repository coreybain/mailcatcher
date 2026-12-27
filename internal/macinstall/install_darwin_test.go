package macinstall

import (
	"archive/zip"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// Build real ad hoc signed bundles in the test directory. Neither the stand-in
// Mach-O files nor an installed copy of Mailcatcher are ever run.
func fixture(t *testing.T, parent, version string) string {
	t.Helper()
	if os.Getuid() == 0 {
		t.Skip("app updates require a non-root user")
	}
	app := filepath.Join(parent, bundleName)
	stub, err := os.ReadFile("/usr/bin/true")
	must(t, err)
	for _, name := range []string{helperPath, "Contents/MacOS/Mailcatcher"} {
		dest := filepath.Join(app, name)
		must(t, os.MkdirAll(filepath.Dir(dest), 0755))
		must(t, os.WriteFile(dest, stub, 0755))
	}
	plist := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
	<plist version="1.0"><dict>
	<key>CFBundleIdentifier</key><string>%s</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleExecutable</key><string>Mailcatcher</string>
	<key>CFBundleShortVersionString</key><string>%s</string>
	<key>CFBundleVersion</key><string>1</string>
	</dict></plist>`, bundleID, version)
	must(t, os.WriteFile(filepath.Join(app, "Contents/Info.plist"), []byte(plist), 0644))
	for _, dest := range []string{filepath.Join(app, helperPath), app} {
		_, err := tool("codesign", "--force", "--sign", "-", "--timestamp=none", "--options", "runtime", dest)
		must(t, err)
	}
	return app
}

func compress(t *testing.T, app string) string {
	t.Helper()
	archive := filepath.Join(t.TempDir(), "private release.zip")
	_, err := tool("ditto", "-c", "-k", "--keepParent", app, archive)
	must(t, err)
	must(t, os.Chmod(archive, 0600))
	return archive
}

func TestInstallRehearsal(t *testing.T) {
	for _, scenario := range []string{"success", "open fails", "parent does not quit"} {
		t.Run(scenario, func(t *testing.T) {
			root, err := filepath.EvalSymlinks(t.TempDir())
			must(t, err)
			parent := filepath.Join(root, "My Applications")
			app := fixture(t, parent, "0.1.9")
			old, err := os.Stat(app)
			must(t, err)
			archive := compress(t, fixture(t, t.TempDir(), "0.1.10"))
			waits, launches := 0, 0
			failure := errors.New("simulated failure")
			wait := func() error {
				waits++
				if scenario == "parent does not quit" {
					return failure
				}
				return nil
			}
			launch := func(path string) error {
				launches++
				if path != app || waits != 1 || sameBundle(path, old) != (launches == 2) {
					t.Errorf("wrong launch %d at %q after %d waits", launches, path, waits)
				}
				if scenario == "open fails" && launches == 1 {
					return failure
				}
				return nil
			}
			relaunch, err := install(filepath.Join(app, helperPath), archive, "0.1.10", wait, launch)
			must(t, err)
			must(t, os.Remove(archive))
			if sameBundle(app, old) || waits != 0 || launches != 0 {
				t.Fatal("swap must complete before waiting for the caller to quit")
			}
			staged, err := filepath.Glob(filepath.Join(parent, ".Mailcatcher-update-*", bundleName))
			must(t, err)
			if len(staged) != 1 || !sameBundle(staged[0], old) {
				t.Fatal("old app missing before handoff")
			}
			for range 2 {
				err = relaunch()
				if scenario == "success" {
					must(t, err)
				} else if !errors.Is(err, failure) {
					t.Fatalf("missing failure: %v", err)
				}
			}
			wantLaunches := map[string]int{"success": 1, "open fails": 2, "parent does not quit": 0}
			if waits != 1 || launches != wantLaunches[scenario] || sameBundle(app, old) != (scenario != "success") {
				t.Fatalf("wrong result after %d waits, %d launches", waits, launches)
			}
			entries, err := os.ReadDir(parent)
			must(t, err)
			if len(entries) != 1 || entries[0].Name() != bundleName {
				t.Fatalf("stale stage: %v", entries)
			}
		})
	}
}

func TestRejectBeforeSwap(t *testing.T) {
	dir := t.TempDir()
	app := fixture(t, dir, "0.1.0")
	original, err := os.Stat(app)
	must(t, err)
	reject := func(version, archive string) {
		t.Helper()
		relaunch, err := install(filepath.Join(app, helperPath), archive, version, nil, nil)
		if err == nil || relaunch != nil || !sameBundle(app, original) {
			t.Fatalf("failed to reject update: %v", err)
		}
		entries, err := os.ReadDir(dir)
		must(t, err)
		if len(entries) != 1 {
			t.Fatalf("stale stage after rejected update: %v", entries)
		}
	}
	candidate := fixture(t, t.TempDir(), "0.2.0")
	valid := compress(t, candidate)
	reject("0.1.0", valid)
	reject("0.0.9", valid)
	reject("0.3.0", valid)
	helper := filepath.Join(candidate, helperPath)
	must(t, os.WriteFile(helper, []byte("tampered"), 0755))
	reject("0.2.0", compress(t, candidate))
	must(t, os.Remove(helper))
	reject("0.2.0", compress(t, candidate))
	must(t, os.Symlink(filepath.Join(app, helperPath), helper))
	reject("0.2.0", compress(t, candidate))

	other := fixture(t, t.TempDir(), "0.2.0")
	plist := filepath.Join(other, "Contents/Info.plist")
	_, err = tool("plutil", "-replace", "CFBundleIdentifier", "-string", "example.other", plist)
	must(t, err)
	_, err = tool("codesign", "--force", "--sign", "-", "--timestamp=none", other)
	must(t, err)
	reject("0.2.0", compress(t, other))
}

func TestConflictingChangePreservesBackup(t *testing.T) {
	dir := t.TempDir()
	app := fixture(t, dir, "1.0.0")
	old, err := os.Stat(app)
	must(t, err)
	archive := compress(t, fixture(t, t.TempDir(), "1.0.1"))
	relaunch, err := install(filepath.Join(app, helperPath), archive, "1.0.1",
		func() error { return nil }, func(string) error {
			return errors.New("unexpected launch")
		})
	must(t, err)
	must(t, os.Rename(app, filepath.Join(dir, "Moved.app")))
	must(t, os.Mkdir(app, 0755))
	other, err := os.Stat(app)
	must(t, err)
	if err := relaunch(); err == nil || !sameBundle(app, other) {
		t.Fatal("relaunch overwrote a different installation")
	}
	backups, err := filepath.Glob(filepath.Join(dir, ".Mailcatcher-update-*", bundleName))
	must(t, err)
	if len(backups) != 1 || !sameBundle(backups[0], old) {
		t.Fatal("missing recovery copy")
	}
}

func TestRejectUnexpectedArchive(t *testing.T) {
	for _, name := range []string{"../other", bundleName + "/../../other", "Alternate.app/Contents/Info.plist"} {
		dir := t.TempDir()
		archive := filepath.Join(dir, "private.zip")
		f, err := os.Create(archive)
		must(t, err)
		w := zip.NewWriter(f)
		_, err = w.Create(name)
		must(t, err)
		must(t, w.Close())
		must(t, f.Close())
		if err := unpack(archive, t.TempDir()); err == nil {
			t.Fatalf("unexpected entry accepted: %q", name)
		}
	}
}

func TestSigningTeam(t *testing.T) {
	const id = "AA99999999"
	adhoc := "Signature=adhoc\nTeamIdentifier=not set\n"
	for _, details := range []string{adhoc, "", "TeamIdentifier=not set", "TeamIdentifier=BB99999999", "TeamIdentifier=bad"} {
		if _, err := signingTeam(details, id); err == nil {
			t.Errorf("accepted downgrade %q", details)
		}
	}
	for _, current := range []string{"", id} {
		got, err := signingTeam("TeamIdentifier="+id+"\n", current)
		if err != nil || got != id {
			t.Errorf("expected team %q, got %q: %v", id, got, err)
		}
	}
	if got, err := signingTeam(adhoc, ""); err != nil || got != "" {
		t.Fatal("ad hoc development update rejected")
	}
}

func TestLocationAndTimeout(t *testing.T) {
	for _, path := range []string{"mcatch", "/tmp/mcatch", "/tmp/Another.app/" + helperPath, "/tmp/Mailcatcher.app/Contents/MacOS/mcatch"} {
		if _, err := appPath(path); err == nil {
			t.Errorf("accepted non-bundled helper %s", path)
		}
	}
	dir := filepath.Join(t.TempDir(), "AppTranslocation", "UUID", "d")
	must(t, os.MkdirAll(dir, 0755))
	if _, err := appPath(filepath.Join(dir, bundleName, helperPath)); err == nil {
		t.Fatal("accepted translocated app")
	}
	must(t, waitForParent(-1, time.Second))
	if err := waitForParent(os.Getppid(), 0); err == nil || !strings.Contains(err.Error(), "quit") {
		t.Fatalf("expected timeout, got %v", err)
	}
}

func TestDistributionRejectsAdHocApp(t *testing.T) {
	archive := compress(t, fixture(t, t.TempDir(), "0.2.1"))
	for _, team := range []string{"", "AA99999999"} {
		if err := VerifyDistribution(archive, "0.2.1", team); err == nil {
			t.Fatalf("accepted an ad hoc distribution archive for team %q", team)
		}
	}
}

package service

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"mailcatcher/internal/update"
)

// Only use the repository, verification key and architecture pinned in the
// installed image. A different CLI can request an update but cannot choose it.
func (m manager) externalCLI() (bool, error) {
	installed, err := m.executable()
	if err != nil {
		return false, err
	}
	path, err := os.Executable()
	if err != nil {
		return false, err
	}
	if runtime.GOOS == "linux" {
		path = "/proc/self/exe"
	}
	self, err := os.Stat(path)
	if err != nil {
		return false, err
	}
	return !os.SameFile(self, installed), nil
}

func (m manager) delegate(action string) error {
	output, err := m.exec(m.binary, "service", action, "--mode", m.mode)
	if err != nil && action == "enable-management" && strings.Contains(output, "mcatch service install --name") {
		return errors.New("the installed listener predates management, install this version first with mcatch service install")
	}
	if err == nil && output != "" {
		fmt.Fprintln(m.out, output)
	}
	return err
}

func (m manager) checkReinstall() error {
	if _, err := m.executable(); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	installed, err := m.exec(m.binary, "version")
	if err != nil {
		// Releases predating the version command print their usage here.
		if strings.Contains(installed, "mcatch service install --name") {
			return nil
		}
		return err
	}
	if !update.ValidVersion(installed) || !update.ValidVersion(update.Version) || update.Newer(installed, update.Version) {
		return fmt.Errorf("refusing to replace installed version %s with %s", installed, update.Version)
	}
	return nil
}

func (m manager) updateService(upgrade, dry bool) error {
	if dry {
		fmt.Fprintf(m.out, "Check signed GitHub Releases using the version, repository and key in %s.\n", m.binary)
		if upgrade {
			fmt.Fprintln(m.out, "Confirm the running version and mode before replacement.")
			if m.mode == "listener" {
				fmt.Fprintln(m.out, "Defer the update while private test runs are active.")
			}
			fmt.Fprintln(m.out, "Only for a verified newer release, replace the executable and restart the service.")
			if err := m.restart(); err != nil {
				return err
			}
			fmt.Fprintf(m.out, "Verify the running version at http://%s/v1/status. Restore the previous executable and restart if verification fails.\n", m.http)
		}
		return nil
	}
	if !update.Configured() {
		return update.ErrDisabled
	}
	installed, err := m.exec(m.binary, "version")
	if err != nil {
		return err
	}
	if installed != update.Version {
		return errors.New("the installed executable changed, retry the command")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	r, err := update.Check(ctx, update.BinaryName())
	if err != nil {
		return err
	}
	fmt.Fprintf(m.out, "Installed %s. Latest signed release from %s is %s.\n", installed, update.Repository, r.Version)
	if !r.Available {
		fmt.Fprintln(m.out, "No newer release available.")
		m.tell(progress{state: "done", from: installed, to: installed, detail: "Already up to date"})
		return nil
	}
	if !upgrade {
		fmt.Fprintf(m.out, "To update, run sudo mcatch service update --mode %s\n", m.mode)
		return nil
	}
	token, err := m.readOwnerToken()
	if err != nil {
		return err
	}
	before := func() error {
		err := m.preflight(ctx, token, installed)
		if err != nil && !errors.Is(err, errActiveRuns) {
			return fmt.Errorf("%w: %w", errPreflight, err)
		}
		return err
	}
	fetch := func(ctx context.Context, dir string) (string, error) {
		defer m.watchDownload(r, dir)()
		return r.Download(ctx, dir)
	}
	verify := func(version string) error { return m.waitHealthy(token, version) }
	if err := m.upgrade(ctx, installed, r.Version, fetch, before, verify); err != nil {
		if errors.Is(err, errActiveRuns) {
			fmt.Fprintln(m.out, "Update deferred because private test runs are active. Retry when they finish or wait for the next scheduled check.")
			m.tell(progress{state: "waiting"})
			return nil
		}
		return err
	}
	fmt.Fprintln(m.out, "Running", m.unit, "version", r.Version)
	m.tell(progress{state: "done", to: r.Version})
	return nil
}

var errPreflight = errors.New("could not confirm the running service")

// failedRestore means the workstation may be left without a listener.
type failedRestore struct{ error }

// watchDownload reports progress from the size of the staged file.
func (m manager) watchDownload(r *update.Release, dir string) (stop func()) {
	release, ok := any(r).(interface{ Size() int64 })
	if !ok || m.progress == nil {
		return func() {}
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		ticker := time.NewTicker(300 * time.Millisecond)
		defer ticker.Stop()
		last := 0
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
			files, _ := filepath.Glob(filepath.Join(dir, ".mcatch-download-*"))
			if len(files) != 1 {
				continue
			}
			if info, err := os.Lstat(files[0]); err == nil {
				if percent := int(min(100, info.Size()*100/release.Size())); percent > last {
					last = percent
					m.tell(progress{state: "downloading", percent: percent})
				}
			}
		}
	}()
	return func() { cancel(); <-done }
}

func (m manager) restart() error {
	if m.mac {
		_, err := m.exec(launchctl, "kickstart", "-k", "system/"+m.unit)
		return err
	}
	_, err := m.exec(systemctl, "restart", m.unit)
	return err
}

type download func(context.Context, string) (string, error)

// Stage on the executable's filesystem. Keep the prior inode until both the
// service manager and the authenticated local status check confirm success.
func (m manager) upgrade(ctx context.Context, installed, target string, fetch download, before func() error, verify func(string) error) error {
	if !update.Newer(target, installed) {
		return fmt.Errorf("refusing to replace %s with %s", installed, target)
	}
	dir, err := os.MkdirTemp(filepath.Dir(m.binary), ".mcatch-update-")
	if err != nil {
		return err
	}
	keep := false
	defer func() {
		if !keep {
			os.RemoveAll(dir)
		}
	}()
	m.tell(progress{state: "downloading", from: installed, to: target})
	candidate, err := fetch(ctx, dir)
	if err != nil {
		return err
	}
	m.tell(progress{state: "verifying"})
	info, err := os.Lstat(candidate)
	if err != nil {
		return err
	}
	if filepath.Dir(candidate) != dir || !info.Mode().IsRegular() || owner(info) != os.Geteuid() || info.Mode().Perm() != 0600 {
		return errors.New("unsafe staged update")
	}
	if err := os.Chmod(candidate, 0755); err != nil {
		return err
	}
	version, err := m.exec(candidate, "version")
	if err != nil {
		return err
	}
	if version != target {
		return errors.New("staged executable version does not match the signed release")
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	previous := filepath.Join(dir, "previous")
	if err := os.Link(m.binary, previous); err != nil {
		return err
	}
	// Check after downloading and staging so a run started during the
	// download is visible. An idle snapshot cannot reserve the listener.
	if err := before(); err != nil {
		return err
	}
	if m.progress != nil {
		// Telling the listener takes a moment, so look again afterwards.
		m.tell(progress{state: "restarting"})
		if err := before(); err != nil {
			return err
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := os.Rename(candidate, m.binary); err != nil {
		return err
	}

	restart := func(version string) error {
		if err := m.restart(); err != nil {
			return err
		}
		if version == target {
			m.tell(progress{state: "checking"})
		}
		return verify(version)
	}
	if err := restart(target); err != nil {
		m.tell(progress{state: "restoring"})
		if restoreErr := os.Rename(previous, m.binary); restoreErr != nil {
			keep = true
			return &failedRestore{fmt.Errorf("update failed (%w), could not restore %s from %s: %v", err, m.binary, previous, restoreErr)}
		}
		if restoreErr := restart(installed); restoreErr != nil {
			return &failedRestore{fmt.Errorf("update failed (%w), restored %s but its restart or health check failed: %v", err, installed, restoreErr)}
		}
		m.tell(progress{state: "restored", detail: "The new version didn't answer"})
		return fmt.Errorf("update failed, rolled back to %s: %w", installed, err)
	}
	return nil
}

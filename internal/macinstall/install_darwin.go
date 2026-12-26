// Package macinstall replaces the running macOS app with a verified release.
package macinstall

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
	"mailcatcher/internal/update"
)

// Install takes a private, authenticated release ZIP. On success the caller can
// discard the ZIP, report success to the Mac app, then call relaunch. The app
// must quit without waiting for the helper to exit.
func Install(archive, version string) (relaunch func() error, err error) {
	helper, err := os.Executable()
	if err != nil {
		return nil, err
	}
	parent := os.Getppid()
	if parent <= 1 {
		return nil, errors.New("start the update from Mailcatcher")
	}
	return install(helper, archive, version, func() error {
		return waitForParent(parent, 30*time.Second)
	}, func(path string) error {
		_, err := tool("open", path)
		return err
	})
}

// A child is reparented on exit. Tracking our own parent avoids a race with
// another process reusing its PID.
func waitForParent(parent int, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for os.Getppid() == parent {
		if !time.Now().Before(deadline) {
			return errors.New("Mailcatcher did not quit in time")
		}
		time.Sleep(100 * time.Millisecond)
	}
	return nil
}

func appPath(helper string) (string, error) {
	if os.Getuid() == 0 || os.Getuid() != os.Geteuid() {
		return "", errors.New("Mailcatcher cannot update as root or with elevated privileges")
	}
	app, ok := strings.CutSuffix(helper, "/"+helperPath)
	if !ok || !filepath.IsAbs(app) || filepath.Base(app) != bundleName {
		return "", errors.New("updates require Mailcatcher's bundled helper")
	}
	// Resolve aliases above the app, leaving the app and helper themselves
	// for explicit no-symlink layout checks.
	parent, err := filepath.EvalSymlinks(filepath.Dir(app))
	if err != nil {
		return "", err
	}
	app = filepath.Join(parent, bundleName)
	var volume unix.Statfs_t
	if err = unix.Statfs(parent, &volume); err != nil {
		return "", err
	}
	if strings.Contains(app, "/AppTranslocation/") || volume.Flags&(unix.MNT_RDONLY|unix.MNT_NOEXEC) != 0 {
		return "", errors.New("move Mailcatcher to a writable Applications folder before updating")
	}
	if err := unix.Access(parent, unix.W_OK|unix.X_OK); err != nil {
		return "", fmt.Errorf("cannot write to the Applications folder: %w", err)
	}
	return app, nil
}

func ownedBundle(app string) (os.FileInfo, error) {
	info, err := os.Lstat(app)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || int(info.Sys().(*syscall.Stat_t).Uid) != os.Getuid() ||
		unix.Access(app, unix.W_OK|unix.X_OK) != nil {
		return nil, errors.New("Mailcatcher must be a writable app owned by your account")
	}
	return info, nil
}

func install(helper, archive, version string, wait func() error, launch func(string) error) (func() error, error) {
	app, err := appPath(helper)
	if err != nil {
		return nil, err
	}
	oldBundle, err := ownedBundle(app)
	if err != nil {
		return nil, err
	}
	current, team, err := inspectBundle(app, "")
	if err != nil {
		return nil, fmt.Errorf("check installed app: %w", err)
	}
	if !update.Newer(version, current) {
		return nil, fmt.Errorf("release %q must be newer than installed version %q", version, current)
	}

	stage, err := os.MkdirTemp(filepath.Dir(app), ".Mailcatcher-update-")
	if err != nil {
		return nil, err
	}
	swapped := false
	defer func() {
		if !swapped {
			os.RemoveAll(stage)
		}
	}()
	if err := unpack(archive, stage); err != nil {
		return nil, fmt.Errorf("unpack Mailcatcher: %w", err)
	}
	replacement := filepath.Join(stage, bundleName)
	newBundle, err := ownedBundle(replacement)
	if err != nil {
		return nil, err
	}
	found, _, err := inspectBundle(replacement, team)
	if err != nil {
		return nil, fmt.Errorf("check update: %w", err)
	}
	if found != version {
		return nil, fmt.Errorf("expected Mailcatcher %s, found %q in archive", version, found)
	}

	// Both directories are on the same filesystem. There is never a moment
	// when the installed name is absent, including during rollback.
	if err := exchange(app, replacement, oldBundle, newBundle); err != nil {
		return nil, fmt.Errorf("replace Mailcatcher: %w", err)
	}
	swapped = true
	return sync.OnceValue(func() error {
		err := wait()
		exited := err == nil
		if exited {
			if !sameBundle(app, newBundle) {
				return fmt.Errorf("installation changed before launch, previous app preserved at %s", replacement)
			}
			err = launch(app)
		}
		if err == nil {
			return os.RemoveAll(stage)
		}
		if restoreErr := exchange(app, replacement, newBundle, oldBundle); restoreErr != nil {
			return errors.Join(err, fmt.Errorf("restore failed, previous app preserved at %s: %w", replacement, restoreErr))
		}
		if exited {
			err = errors.Join(err, launch(app))
		}
		return errors.Join(err, os.RemoveAll(stage))
	}), nil
}

func sameBundle(path string, expected os.FileInfo) bool {
	found, err := os.Lstat(path)
	return err == nil && os.SameFile(found, expected)
}

func exchange(app, staged string, installed, replacement os.FileInfo) error {
	if !sameBundle(app, installed) || !sameBundle(staged, replacement) {
		return errors.New("app changed during update")
	}
	return unix.RenamexNp(app, staged, unix.RENAME_SWAP)
}

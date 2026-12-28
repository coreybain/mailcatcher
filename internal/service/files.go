package service

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

func owner(info os.FileInfo) int {
	return int(info.Sys().(*syscall.Stat_t).Uid)
}

// The service account must never be able to replace its own executable or unit.
// Check each parent before following the path or creating a missing directory.
func systemDir(path string, create bool) error {
	if path == "/" {
		return nil
	}
	if err := systemDir(filepath.Dir(path), create); err != nil {
		return err
	}
	info, err := os.Lstat(path)
	if os.IsNotExist(err) && create {
		if err := os.Mkdir(path, 0755); !os.IsExist(err) {
			return err
		}
		// Another first-time install may have just created the same parent.
		info, err = os.Lstat(path)
	}
	if err != nil {
		return err
	}
	if !info.IsDir() || owner(info) != 0 || info.Mode().Perm()&0022 != 0 {
		return fmt.Errorf("expected a root-owned directory without group or public write access at %s", path)
	}
	return nil
}

func (c config) installed() (bool, error) {
	header := unitHeader
	if c.mac {
		header = plistHeader
	}
	return c.managedFile(c.file, header)
}

func (c config) managedFile(path, header string) (bool, error) {
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() || owner(info) != c.root || info.Mode().Perm()&0022 != 0 {
		return false, fmt.Errorf("unsafe service definition at %s", path)
	}
	body, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	if !strings.HasPrefix(string(body), header) {
		return false, fmt.Errorf("%s is not managed by mcatch", path)
	}
	return true, nil
}

func (c config) executable() (os.FileInfo, error) {
	info, err := os.Lstat(c.binary)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || owner(info) != 0 || info.Mode().Perm()&0022 != 0 || info.Mode().Perm()&0100 == 0 {
		return nil, fmt.Errorf("expected a root-managed executable at %s", c.binary)
	}
	return info, nil
}

// Use the stable parent directory inode, not the executable which is
// replaced on update. This also serializes account allocation across modes.
func maintenanceLock(dir string) (*os.File, error) {
	f, err := os.Open(dir)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		f.Close()
		return nil, fmt.Errorf("cannot lock %s for service maintenance: %w", dir, err)
	}
	return f, nil
}

// DynamicUser places persistent state under /var/lib/private and links it
// under /var/lib. Don't let systemd adopt an unrelated directory on install.
func (c config) checkStateDir() error {
	target, err := os.Readlink(c.data)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("expected a systemd-managed state link: %w", err)
	}
	if !filepath.IsAbs(target) {
		target = filepath.Join(filepath.Dir(c.data), target)
	}
	if filepath.Clean(target) != filepath.Join(filepath.Dir(c.data), "private", c.user) {
		return fmt.Errorf("unexpected state link %s -> %s", c.data, target)
	}
	return nil
}

func (m manager) installFiles(body string, installed bool) error {
	if !installed {
		if _, err := os.Lstat(m.binary); err == nil {
			return fmt.Errorf("refusing to overwrite %s without a managed unit", m.binary)
		} else if !os.IsNotExist(err) {
			return err
		}
	}
	path, err := os.Executable()
	if err != nil {
		return err
	}
	src, err := os.Open(path)
	if err != nil {
		return err
	}
	defer src.Close()

	if m.mac {
		if err := m.prepareMacData(); err != nil {
			return err
		}
	}
	if err := replace(m.binary, src, 0755); err != nil {
		return err
	}
	if err := replace(m.file, strings.NewReader(body), 0644); err != nil {
		if !installed {
			os.Remove(m.binary)
		}
		return err
	}
	return nil
}

// Stage beside the destination so rename works while an old binary is in use.
func replace(path string, src io.Reader, mode os.FileMode) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".mcatch-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = io.Copy(f, src)
	if err == nil {
		err = f.Chmod(mode)
	}
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

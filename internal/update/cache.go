package update

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

// Cache stores one authenticated Mac release across launches. Only the bundled
// helper accesses this directory, and only one helper can modify it at a time.
type Cache struct {
	dir  string
	lock *os.File
}

func OpenCache(dir string) (*Cache, error) {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 || int(info.Sys().(*syscall.Stat_t).Uid) != os.Geteuid() {
		return nil, errors.New("the update cache must be a private directory")
	}
	lock, err := os.Open(dir)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lock.Close()
		return nil, errors.New("another update is in progress")
	}
	return &Cache{dir, lock}, nil
}

func (c *Cache) Close() { c.lock.Close() }

func (c *Cache) file(name string) (*os.File, error) {
	f, err := os.OpenFile(filepath.Join(c.dir, name), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	if info, err := f.Stat(); err != nil || !info.Mode().IsRegular() {
		f.Close()
		return nil, errors.New("invalid update cache file")
	}
	return f, nil
}

const installedMetadata = "installed-release.json"

// Only display highlights from the signed record for this exact installation.
func (c *Cache) InstalledHighlights() []Highlight {
	r, err := c.cached(installedMetadata)
	if err != nil || r.Version != Version {
		return nil
	}
	return r.Highlights
}

func (c *Cache) cached(name string) (*Release, error) {
	f, err := c.file(name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, maxManifest+1))
	if err != nil {
		return nil, err
	}
	return verify(b, MacAsset)
}

func (c *Cache) has(r *Release) bool {
	f, err := c.file(MacAsset)
	if err != nil {
		return false
	}
	defer f.Close()
	got, err := Digest(io.LimitReader(f, r.asset.Size+1))
	return err == nil && got == r.asset
}

// Ready is deliberately local. A partial, stale or tampered download is
// never offered, and a later Prepare can repair it.
func (c *Cache) Ready() *Release {
	r, err := c.cached(Metadata)
	if err != nil {
		return nil
	}
	if !r.Available {
		// After restart the staged release is now installed. Retain its notes
		// even if the next check is offline or automatic downloads are off.
		if r.Version == Version {
			os.Rename(filepath.Join(c.dir, Metadata), filepath.Join(c.dir, installedMetadata))
		}
		c.clear()
		return nil
	}
	if !c.has(r) {
		return nil
	}
	return r
}

func (c *Cache) clear() {
	os.Remove(filepath.Join(c.dir, Metadata))
	os.Remove(filepath.Join(c.dir, MacAsset))
}

func (c *Cache) Prepare(ctx context.Context) (*Release, error) {
	r, err := Check(ctx, MacAsset)
	if err != nil {
		return nil, err
	}
	if !r.Available {
		c.clear()
		if r.Version == Version {
			// A manual installation has no staged download to promote.
			return nil, c.saveManifest(installedMetadata, r)
		}
		return nil, nil
	}
	if !c.has(r) {
		path, err := r.Download(ctx, c.dir)
		if err != nil {
			return nil, err
		}
		defer os.Remove(path)
		if err := os.Rename(path, filepath.Join(c.dir, MacAsset)); err != nil {
			return nil, err
		}
	}
	// Publish the signed record last. A crash between renames leaves no
	// matching pair and Ready will suppress the action.
	if err := c.saveManifest(Metadata, r); err != nil {
		return nil, err
	}
	return r, nil
}

func (c *Cache) saveManifest(name string, r *Release) error {
	tmp, err := os.CreateTemp(c.dir, ".manifest-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(r.envelope)
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), filepath.Join(c.dir, name))
	}
	return err
}

// ForInstall re-verifies into a fresh private file. Installation never uses
// the mutable cache path or a version other than the one the user selected.
func (c *Cache) ForInstall(version string) (string, error) {
	r, err := c.cached(Metadata)
	if err != nil || !r.Available || r.Version != version {
		return "", errors.New("that version is no longer ready, check for updates again")
	}
	f, err := c.file(MacAsset)
	if err != nil {
		return "", err
	}
	defer f.Close()
	return r.stage(c.dir, f)
}

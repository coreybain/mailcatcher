package agent

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

const maxPrivateFile = 4096

var errNotPrivate = errors.New("the file must be a regular file that only you can read (mode 0600)")

// readPrivate checks the file it opened, so nobody can swap it in between.
func readPrivate(path string, target any) error {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, syscall.ELOOP) {
		return errNotPrivate
	}
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() > maxPrivateFile {
		return errNotPrivate
	}
	// Root administers a service account's files, so accept those as well.
	if uid := int(info.Sys().(*syscall.Stat_t).Uid); uid != os.Geteuid() && os.Geteuid() != 0 {
		return errNotPrivate
	}
	if json.NewDecoder(io.LimitReader(file, maxPrivateFile)).Decode(target) != nil {
		return errors.New("the file is not valid JSON")
	}
	return nil
}

// writePrivate replaces the file in one step. Run as root, it gives the file to
// the owner of the directory, which is the service account that must read it.
func writePrivate(path string, value any) error {
	dir := filepath.Dir(path)
	state, err := os.Stat(dir)
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(dir, ".mcatch-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if os.Geteuid() == 0 {
		owner := state.Sys().(*syscall.Stat_t)
		if err := file.Chown(int(owner.Uid), int(owner.Gid)); err != nil {
			return err
		}
	}
	if err := json.NewEncoder(file).Encode(value); err != nil {
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

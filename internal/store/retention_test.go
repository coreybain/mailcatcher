package store

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"mailcatcher/internal/model"
)

func filled(t *testing.T, ages ...time.Duration) (*Store, []string) {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "data"), 72*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	var ids []string
	for _, age := range ages {
		at := time.Now().Add(-age)
		m := &model.Message{ID: NewID(at), CapturedAt: at, Project: "Harbour", Source: strings.Repeat("x", 1<<20)}
		if err := s.Insert(m, "", 1, true); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, m.ID)
	}
	return s, ids
}

func TestCompactReturnsSpace(t *testing.T) {
	s, ids := filled(t, 60*time.Hour, 50*time.Hour, 40*time.Hour, 30*time.Hour, time.Hour)
	if !s.CanCompact() {
		if _, err := s.Compact(); !errors.Is(err, errFixedFile) {
			t.Fatal(err)
		}
		t.Skip("needs go-fleet-patch.sh")
	}
	path := s.db.Path()
	size := func() int64 {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		return info.Size()
	}
	before := size()
	if s.PendingOlder(24*time.Hour) != 4 || s.CapturedSince(time.Now().Add(-45*time.Hour)) != 3 {
		t.Fatal(s.PendingOlder(24*time.Hour), s.CapturedSince(time.Now().Add(-45*time.Hour)))
	}
	if err := s.SetRetention(24 * time.Hour); err != nil {
		t.Fatal(err)
	}
	if err := s.Prune(); err != nil {
		t.Fatal(err)
	}
	if size() < before {
		t.Fatal("deleting mail alone was not expected to shrink the file")
	}

	// Readers and writers carry on while the file is swapped, more than once.
	var wg sync.WaitGroup
	stop := make(chan struct{})
	for range 4 {
		wg.Go(func() {
			for {
				select {
				case <-stop:
					return
				default:
				}
				if _, err := s.Detail(ids[4], ""); err != nil {
					t.Error(err)
					return
				}
				if err := s.Save("busy", 1); err != nil {
					t.Error(err)
					return
				}
			}
		})
	}
	var freed int64
	for range 3 {
		n, err := s.Compact()
		if err != nil {
			t.Fatal(err)
		}
		freed += n
	}
	close(stop)
	wg.Wait()
	if freed < 3<<20 || size() > before-3<<20 {
		t.Fatal("space was not returned", before, size(), freed)
	}
	dir := filepath.Dir(path)
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path + ".compact"); !os.IsNotExist(err) {
		t.Fatal("left a copy of the inbox behind", err)
	}
	if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0600 {
		t.Fatal(info, err)
	}
	again, err := Open(dir, 72*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	defer again.Close()
	if m, err := again.Detail(ids[4], ""); err != nil || len(m.Source) != 1<<20 {
		t.Fatal(err)
	}
}

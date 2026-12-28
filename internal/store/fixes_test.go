package store

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

func fixStore(t *testing.T) (*Store, *time.Time) {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "data"), time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	now := time.Now()
	s.now = func() time.Time { now = now.Add(time.Millisecond); return now }
	return s, &now
}

func addFix(t *testing.T, s *Store, comment string) Fix {
	t.Helper()
	f, err := s.AddFix(Fix{FixRequest: model.FixRequest{Comment: comment, Status: "fixed", Reply: "forged", Picture: []byte("png")}, Search: []string{"Your cabin"}})
	if err != nil {
		t.Fatal(err)
	}
	return f
}

func TestFixLifecycle(t *testing.T) {
	s, now := fixStore(t)
	f := addFix(t, s, "first")
	if f.Status != "open" || f.Reply != "" || f.Picture != nil {
		t.Fatal("a new request kept the caller's status, reply or picture echo")
	}
	got, err := s.Fix(f.ID)
	if err != nil || string(got.Picture) != "png" || got.Search[0] != "Your cabin" {
		t.Fatal("lost part of the request", err)
	}
	if _, err := s.Fix(f.ID + pictureSuffix); !errors.Is(err, ErrMissing) {
		t.Fatal("a picture key opened as a request")
	}
	list, err := s.Fixes()
	if err != nil || len(list) != 1 || list[0].Picture != nil {
		t.Fatal("unexpected list", err)
	}
	if got, err = s.UpdateFix(f.ID, func(r *model.FixRequest) { r.Status = "working" }); err != nil || !got.UpdatedAt.After(got.CreatedAt) {
		t.Fatal("update did not advance the time", err)
	}
	if got, _ = s.Fix(f.ID); got.Status != "working" || string(got.Picture) != "png" {
		t.Fatal("update lost the status or the picture")
	}
	*now = now.Add(fixLife)
	if _, err := s.Fix(f.ID); !errors.Is(err, ErrMissing) {
		t.Fatal("expired request is still readable")
	}
	if list, _ = s.Fixes(); len(list) != 0 {
		t.Fatal("expired request is still listed")
	}
	s.db.View(func(tx *bolt.Tx) error {
		if key, _ := tx.Bucket([]byte(fixes)).Cursor().First(); key != nil {
			t.Error("expired request or picture was kept on disk")
		}
		return nil
	})
}

func TestFixLimitDropsFinishedFirst(t *testing.T) {
	s, _ := fixStore(t)
	first := addFix(t, s, "still open")
	second := addFix(t, s, "done")
	for range MaxFixes - 2 {
		addFix(t, s, "open")
	}
	if _, err := s.AddFix(Fix{}); !errors.Is(err, ErrTooManyFixes) {
		t.Fatal("expected a full store to refuse", err)
	}
	if _, err := s.UpdateFix(second.ID, func(r *model.FixRequest) { r.Status = "fixed" }); err != nil {
		t.Fatal(err)
	}
	addFix(t, s, "newest")
	if _, err := s.Fix(second.ID); !errors.Is(err, ErrMissing) {
		t.Fatal("finished request should have made room")
	}
	if _, err := s.Fix(first.ID); err != nil {
		t.Fatal("dropped an open request")
	}
	if err := s.DeleteFix(first.ID); err != nil {
		t.Fatal(err)
	}
	if err := s.DeleteFix(first.ID); !errors.Is(err, ErrMissing) {
		t.Fatal("deleted twice")
	}
}

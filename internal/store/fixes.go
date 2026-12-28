package store

import (
	"bytes"
	"errors"
	"strings"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

const (
	MaxFixes = 200
	fixLife  = 30 * 24 * time.Hour
	// Pictures sit beside the facts, so a list never decrypts them.
	pictureSuffix = "/picture"
)

var ErrTooManyFixes = errors.New("200 fix requests are still open. Finish or delete one first.")

// Fix is a stored fix request. Search holds fixed text from the email that is
// likely to appear in its template. It is worked out while the email exists.
type Fix struct {
	model.FixRequest
	Search []string `json:"search,omitempty"`
}

func finished(status string) bool { return status == "fixed" || status == "declined" }

// AddFix makes room by dropping the oldest finished request. It never drops
// one that somebody is still waiting on.
func (s *Store) AddFix(f Fix) (Fix, error) {
	now := s.now().UTC()
	f.ID, f.CreatedAt, f.UpdatedAt = NewID(now), now, now
	f.Status, f.Reply = "open", ""
	picture := f.Picture
	f.Picture = nil
	err := s.db.Update(func(tx *bolt.Tx) error {
		if err := s.pruneFixes(tx); err != nil {
			return err
		}
		count, oldest := 0, ""
		err := s.eachFix(tx, func(old Fix) {
			count++
			if finished(old.Status) {
				oldest = old.ID
			}
		})
		if err != nil {
			return err
		}
		if count >= MaxFixes {
			if oldest == "" {
				return ErrTooManyFixes
			}
			if err := dropFix(tx, oldest); err != nil {
				return err
			}
		}
		if err := s.put(tx, fixes, f.ID, f); err != nil || len(picture) == 0 {
			return err
		}
		return s.put(tx, fixes, f.ID+pictureSuffix, picture)
	})
	return f, err
}

// eachFix visits unexpired requests, newest first, without their pictures.
func (s *Store) eachFix(tx *bolt.Tx, visit func(Fix)) error {
	cutoff := s.cutoff(fixLife)
	cur := tx.Bucket([]byte(fixes)).Cursor()
	for key, _ := cur.Last(); key != nil && bytes.Compare(key, cutoff) >= 0; key, _ = cur.Prev() {
		if strings.HasSuffix(string(key), pictureSuffix) {
			continue
		}
		var f Fix
		if err := s.get(tx, fixes, string(key), &f); err != nil {
			return err
		}
		visit(f)
	}
	return nil
}

func (s *Store) Fixes() ([]Fix, error) {
	list, stale := []Fix{}, false
	err := s.db.View(func(tx *bolt.Tx) error {
		first, _ := tx.Bucket([]byte(fixes)).Cursor().First()
		stale = first != nil && bytes.Compare(first, s.cutoff(fixLife)) < 0
		return s.eachFix(tx, func(f Fix) { list = append(list, f) })
	})
	if err == nil && stale {
		err = s.db.Update(s.pruneFixes)
	}
	return list, err
}

func (s *Store) fix(tx *bolt.Tx, id string) (f Fix, err error) {
	if strings.HasSuffix(id, pictureSuffix) || bytes.Compare([]byte(id), s.cutoff(fixLife)) < 0 {
		return f, ErrMissing
	}
	err = s.get(tx, fixes, id, &f)
	return f, err
}

func (s *Store) Fix(id string) (f Fix, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		if f, err = s.fix(tx, id); err != nil {
			return err
		}
		if err := s.get(tx, fixes, id+pictureSuffix, &f.Picture); !errors.Is(err, ErrMissing) {
			return err
		}
		return nil
	})
	return f, err
}

// UpdateFix changes the facts in one transaction and returns them without the
// picture.
func (s *Store) UpdateFix(id string, edit func(*model.FixRequest)) (f Fix, err error) {
	err = s.db.Update(func(tx *bolt.Tx) error {
		if f, err = s.fix(tx, id); err != nil {
			return err
		}
		edit(&f.FixRequest)
		f.UpdatedAt = s.now().UTC()
		return s.put(tx, fixes, id, f)
	})
	return f, err
}

func (s *Store) DeleteFix(id string) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		if _, err := s.fix(tx, id); err != nil {
			return err
		}
		return dropFix(tx, id)
	})
}

func dropFix(tx *bolt.Tx, id string) error {
	if err := tx.Bucket([]byte(fixes)).Delete([]byte(id)); err != nil {
		return err
	}
	return tx.Bucket([]byte(fixes)).Delete([]byte(id + pictureSuffix))
}

func (s *Store) pruneFixes(tx *bolt.Tx) error {
	cutoff := s.cutoff(fixLife)
	cur := tx.Bucket([]byte(fixes)).Cursor()
	for key, _ := cur.First(); key != nil && bytes.Compare(key, cutoff) < 0; key, _ = cur.First() {
		if err := tx.Bucket([]byte(fixes)).Delete(key); err != nil {
			return err
		}
	}
	return nil
}

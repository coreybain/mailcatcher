package store

import (
	"errors"
	"fmt"
	"os"
	"sync"
	"sync/atomic"
	"time"

	bolt "go.etcd.io/bbolt"
)

// Retention can change while the service runs. Every read goes through here.
func (s *Store) Retention() time.Duration {
	return time.Duration(atomic.LoadInt64((*int64)(&s.retention)))
}

// SetRetention applies to the next read. Call Prune to remove what it expires.
func (s *Store) SetRetention(keep time.Duration) error {
	if keep <= 0 {
		return errors.New("retention must be positive")
	}
	atomic.StoreInt64((*int64)(&s.retention), int64(keep))
	return nil
}

// Forget removes one private state record.
func (s *Store) Forget(key string) error {
	return s.db.Update(func(tx *bolt.Tx) error { return tx.Bucket([]byte(state)).Delete([]byte(key)) })
}

// CapturedSince counts captures by ID, so it never decrypts a message.
func (s *Store) CapturedSince(at time.Time) (count int) {
	_ = s.db.View(func(tx *bolt.Tx) error {
		cur := tx.Bucket([]byte(summaries)).Cursor()
		for id, _ := cur.Seek(fmt.Appendf(nil, "%019d", at.UnixNano())); id != nil; id, _ = cur.Next() {
			count++
		}
		return nil
	})
	return
}

// PendingOlder counts captures that would expire unsent at this retention.
func (s *Store) PendingOlder(keep time.Duration) (count int) {
	_ = s.db.View(func(tx *bolt.Tx) error {
		limit := string(s.cutoff(keep))
		cur := tx.Bucket([]byte(queue)).Cursor()
		for id, _ := cur.First(); id != nil && string(id) < limit; id, _ = cur.Next() {
			if !withheld(tx, id) {
				count++
			}
		}
		return nil
	})
	return
}

// Usage says how much of the database file each age limit would give back.
// Only sizes are read, so this is cheap on a large inbox.
type Usage struct {
	File  int64   // bytes on disk now
	Older []int64 // bytes held by captures past each age
	Spare int64   // bytes already free inside the file
}

func (s *Store) Usage(ages ...time.Duration) (u Usage, err error) {
	u.Older = make([]int64, len(ages))
	limits := make([]string, len(ages))
	for i, age := range ages {
		limits[i] = string(s.cutoff(age))
	}
	err = s.db.View(func(tx *bolt.Tx) error {
		u.File = tx.Size()
		stats := tx.DB().Stats()
		u.Spare = int64(stats.FreePageN+stats.PendingPageN) * int64(tx.DB().Info().PageSize)
		for _, name := range []string{bodies, summaries} {
			cur := tx.Bucket([]byte(name)).Cursor()
			for id, value := cur.First(); id != nil; id, value = cur.Next() {
				if name == bodies && tx.Bucket([]byte(versions)).Get([]byte(livePrefix+string(id))) != nil {
					continue // Template history keeps a copy of this one.
				}
				for i := range limits {
					if string(id) < limits[i] {
						u.Older[i] += int64(len(id) + len(value))
					}
				}
			}
		}
		return nil
	})
	return u, err
}

// handle lets Compact swap the open file. Transactions hold it shared.
type handle struct {
	mu   sync.RWMutex
	path string
	*bolt.DB
}

func (h *handle) View(fn func(*bolt.Tx) error) error {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.DB.View(fn)
}

func (h *handle) Update(fn func(*bolt.Tx) error) error {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.DB.Update(fn)
}

// CanCompact reports whether deleted mail can go back to the disk.
func (s *Store) CanCompact() bool {
	_, ok := any(s.db).(*handle)
	return ok
}

var errFixedFile = errors.New("this store cannot replace its open file")

// Compact returns deleted mail's space to the disk. A database file never
// shrinks by itself. Reads and writes wait while the smaller copy is made.
// The old file stays open and in place until the copy is complete.
func (s *Store) Compact() (freed int64, err error) {
	h, ok := any(s.db).(*handle)
	if !ok {
		return 0, errFixedFile
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.path == "" {
		h.path = h.DB.Path() // A compacted file reports its temporary name.
	}
	path := h.path
	before, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	next := path + ".compact"
	if err := os.Remove(next); err != nil && !os.IsNotExist(err) {
		return 0, err
	}
	db, err := bolt.Open(next, 0600, &bolt.Options{Timeout: time.Second})
	if err != nil {
		return 0, err
	}
	// Each step rewrites the last page it filled, so small steps waste space.
	err = bolt.Compact(db, h.DB, 32<<20)
	if err == nil {
		err = db.Sync()
	}
	if err == nil {
		err = os.Rename(next, path)
	}
	if err != nil {
		db.Close()
		os.Remove(next)
		return 0, err
	}
	old := h.DB
	h.DB = db
	old.Close()
	after, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	return max(0, before.Size()-after.Size()), nil
}

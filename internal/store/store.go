// Package store keeps the local inbox, relay outbox and device grants in one
// transactional database. Only message IDs, timestamps and indices are clear.
package store

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

const (
	bodies    = "bodies"
	summaries = "summaries"
	queue     = "queue"
	state     = "state"
	versions  = "versions"
	library   = "library"
	fixes     = "fixes"
)

var ErrMissing = errors.New("not found")
var ErrConflict = errors.New("message already exists")

type Store struct {
	db        *handle
	box       cipher.AEAD
	blindKey  []byte
	retention time.Duration
	copyLimit int64
	now       func() time.Time
}
type Query struct {
	Project, Run, Experiment string
	Tags                     []string
	Limit                    int
	// Cleared includes mail someone cleared from the inbox. A private run
	// always sees its own captures, so a clear cannot break a test.
	Cleared bool
}
type record struct {
	Message  *model.Message
	Sender   string
	Origin   string
	Device   string
	Revision uint64
}
type Pending struct {
	Origin   string         `json:"-"`
	History  bool           `json:"-"`
	Message  *model.Message `json:"message"`
	Revision uint64         `json:"revision"`
}

func Random(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// Secret creates a private file exactly once. A failed or partial write must
// never silently replace an existing database key.
func Secret(path string) (string, error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		key := Random(32)
		file, e := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if e != nil {
			return "", e
		}
		_, e = file.WriteString(key + "\n")
		if e == nil {
			e = file.Sync()
		}
		if closeErr := file.Close(); e == nil {
			e = closeErr
		}
		return key, e
	}
	if err != nil {
		return "", err
	}
	key := strings.TrimSpace(string(raw))
	if b, e := base64.RawURLEncoding.DecodeString(key); e != nil || len(b) != 32 {
		return "", fmt.Errorf("invalid key in %s", path)
	}
	return key, nil
}
func Open(dir string, retention time.Duration) (*Store, error) {
	if retention <= 0 {
		return nil, errors.New("retention must be positive")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	info, err := os.Stat(dir)
	if err != nil {
		return nil, err
	}
	if info.Mode().Perm()&0077 != 0 {
		return nil, fmt.Errorf("private data directory required (mode 0700): %s", dir)
	}
	path := filepath.Join(dir, "inbox.db")
	keyPath := filepath.Join(dir, "store.key")
	if info, e := os.Stat(path); e == nil && info.Size() > 0 {
		if _, e = os.Stat(keyPath); e != nil {
			return nil, fmt.Errorf("restore existing store.key: %w", e)
		}
	}
	db, err := bolt.Open(path, 0600, &bolt.Options{Timeout: time.Second})
	if err != nil {
		return nil, err
	}
	key, err := Secret(keyPath)
	if err != nil {
		db.Close()
		return nil, err
	}
	raw, _ := base64.RawURLEncoding.DecodeString(key)
	block, err := aes.NewCipher(raw)
	if err != nil {
		db.Close()
		return nil, err
	}
	box, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		db.Close()
		return nil, err
	}
	derive := hmac.New(sha256.New, raw)
	derive.Write([]byte("mailcatcher-lookup-v1"))
	s := &Store{db: &handle{DB: db}, box: box, blindKey: derive.Sum(nil), retention: retention, copyLimit: maxCopyBytes, now: time.Now}
	err = db.Update(func(tx *bolt.Tx) error {
		for _, name := range []string{bodies, summaries, queue, state, tagEdits, marks, markEdits, versions, library, fixes} {
			if _, e := tx.CreateBucketIfNotExists([]byte(name)); e != nil {
				return e
			}
		}
		var check string
		e := s.get(tx, state, "key-check", &check)
		if errors.Is(e, ErrMissing) {
			return s.put(tx, state, "key-check", "mailcatcher-v1")
		}
		return e
	})
	if err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}
func (s *Store) Close() error { return s.db.Close() }
func (s *Store) put(tx *bolt.Tx, bucket, key string, value any) error {
	b, err := json.Marshal(value)
	if err != nil {
		return err
	}
	sealed := s.box.Seal(nil, nil, b, []byte(bucket+":"+key))
	return tx.Bucket([]byte(bucket)).Put([]byte(key), sealed)
}
func (s *Store) get(tx *bolt.Tx, bucket, key string, value any) error {
	b := tx.Bucket([]byte(bucket)).Get([]byte(key))
	if b == nil {
		return ErrMissing
	}
	plain, err := s.box.Open(nil, nil, b, []byte(bucket+":"+key))
	if err != nil {
		return fmt.Errorf("cannot open %s record: %w", bucket, err)
	}
	return json.Unmarshal(plain, value)
}

// blind turns private words into a bucket key. The same words always give the
// same key, and the database alone does not reveal them.
func (s *Store) blind(words ...string) string {
	mac := hmac.New(sha256.New, s.blindKey)
	for _, word := range words {
		fmt.Fprintf(mac, "%d:%s", len(word), word)
	}
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}
func (s *Store) Load(key string, value any) error {
	return s.db.View(func(tx *bolt.Tx) error { return s.get(tx, state, key, value) })
}
func (s *Store) Save(key string, value any) error {
	return s.db.Update(func(tx *bolt.Tx) error { return s.put(tx, state, key, value) })
}

// SaveAccess removes a revoked device and its notification subscriptions in
// one commit, including across restarts.
func (s *Store) SaveAccess(devices, subscriptions any) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		if err := s.put(tx, state, "devices", devices); err != nil {
			return err
		}
		return s.put(tx, state, "subscriptions", subscriptions)
	})
}
func NewID(at time.Time) string { return fmt.Sprintf("%019d_%s", at.UnixNano(), Random(16)) }
func summary(m *model.Message) *model.Message {
	copy := *m
	copy.HTML, copy.Source, copy.Text = "", "", ""
	copy.Headers = nil
	copy.SourceBytes = nil
	copy.ImageHosts = nil
	copy.Parts = nil
	copy.Attachments = slices.Clone(m.Attachments)
	for i := range copy.Attachments {
		copy.Attachments[i].Data = nil
	}
	return &copy
}
func (s *Store) write(tx *bolt.Tx, r record, enqueue bool) error {
	id := r.Message.ID
	if err := s.put(tx, bodies, id, r); err != nil {
		return err
	}
	if err := s.put(tx, summaries, id, listed{*summary(r.Message), &r.Device}); err != nil {
		return err
	}
	if enqueue && tx.Bucket([]byte(queue)).Get([]byte(id)) == nil {
		return tx.Bucket([]byte(queue)).Put([]byte(id), []byte{1})
	}
	return nil
}

// Insert never overwrites message contents on retries. A later edit from the
// originating device can change tags, but a duplicate upload cannot.
func (s *Store) Insert(m *model.Message, sender string, revision uint64, enqueue bool) error {
	_, err := s.insert(m, sender, revision, enqueue, "")
	return err
}

func (s *Store) insert(m *model.Message, sender string, revision uint64, enqueue bool, device string) (bool, error) {
	if m.ID == "" || m.CapturedAt.IsZero() {
		return false, errors.New("missing message id or capture time")
	}
	created := false
	err := s.db.Update(func(tx *bolt.Tx) error {
		var prev record
		err := s.get(tx, bodies, m.ID, &prev)
		if err == nil {
			if sender == "" || prev.Sender != sender {
				return ErrConflict
			}
			switch {
			case revision > prev.Revision:
				// A newer local edit supersedes any outstanding reader edit.
				if err := tx.Bucket([]byte(tagEdits)).Delete([]byte(m.ID)); err != nil {
					return err
				}
				prev.Revision = revision
				prev.Message.Tags = m.Tags
			case revision == prev.Revision && device != "" && device != prev.Device:
				if err := s.moveTagEdit(tx, m.ID, device); err != nil {
					return err
				}
			default:
				return nil
			}
			if device != "" && device != prev.Device {
				if err := s.moveMarkEdit(tx, m.ID, device); err != nil {
					return err
				}
				prev.Device = device
			}
			return s.write(tx, prev, false)
		}
		if !errors.Is(err, ErrMissing) {
			return err
		}
		r := record{Message: m, Sender: sender, Revision: revision, Device: device}
		// This private, per-capture identifier survives a new device grant.
		// It is never included in a reader's Message or in inbox summaries.
		if sender == "" {
			r.Origin = Random(32)
		}
		created = true
		if err := s.write(tx, r, enqueue); err != nil {
			return err
		}
		if err := s.recordVersion(tx, m); err != nil || device == "" {
			return err
		}
		return s.ageArrival(tx, r)
	})
	return created && err == nil, err
}
func (s *Store) lookup(tx *bolt.Tx, id, run string) (record, error) {
	var r record
	if err := s.get(tx, bodies, id, &r); err != nil {
		return r, err
	}
	if run != "" && r.Message.Run != run || !r.Message.CapturedAt.After(s.now().Add(-s.Retention())) {
		return record{}, ErrMissing
	}
	return r, nil
}
func (s *Store) Detail(id, run string) (m *model.Message, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		r, e := s.lookup(tx, id, run)
		if e != nil {
			return e
		}
		m = r.Message
		return s.assignProject(tx, m)
	})
	return
}
func (s *Store) Tags(id, run string, tags []string, enqueue bool) (*model.Message, error) {
	labels, err := model.NormalizeTags(tags)
	if err != nil {
		return nil, err
	}
	var m *model.Message
	err = s.db.Update(func(tx *bolt.Tx) error {
		r, e := s.lookup(tx, id, run)
		if e != nil {
			return e
		}
		m = r.Message
		if m.Tags, e = s.withoutAutomatic(tx, m, labels); e != nil {
			return e
		}
		if r.Sender == "" {
			r.Revision++
		} else {
			if err := s.queueTagEdit(tx, r); err != nil {
				return err
			}
			enqueue = false
		}
		if err := s.write(tx, r, enqueue); err != nil {
			return err
		}
		return s.assignProject(tx, m)
	})
	return m, err
}
func (s *Store) List(q Query) ([]*model.Message, error) {
	out := make([]*model.Message, 0)
	if q.Limit <= 0 {
		q.Limit = 100
	}
	cutoff := s.now().Add(-s.Retention())
	err := s.db.View(func(tx *bolt.Tx) error {
		rules, err := s.rules(tx)
		if err != nil {
			return err
		}
		cur := tx.Bucket([]byte(summaries)).Cursor()
		for id, _ := cur.Last(); id != nil && len(out) < q.Limit; id, _ = cur.Prev() {
			if !q.Cleared && hidden(markOf(tx, id)) {
				continue
			}
			var m model.Message
			if err := s.get(tx, summaries, string(id), &m); err != nil {
				return err
			}
			if !m.CapturedAt.After(cutoff) {
				break
			}
			rules.assign(&m)
			if q.Run != "" && q.Run != m.Run || q.Project != "" && q.Project != m.Project || q.Experiment != "" && q.Experiment != m.Experiment {
				continue
			}
			if slices.ContainsFunc(q.Tags, func(t string) bool { return !slices.Contains(m.Tags, t) }) {
				continue
			}
			out = append(out, &m)
		}
		return nil
	})
	return out, err
}
func (s *Store) ExpiredUploads() int {
	var n int
	_ = s.Load("expired-uploads", &n)
	return n
}
func (s *Store) countExpiry(tx *bolt.Tx) error {
	var n int
	if err := s.get(tx, state, "expired-uploads", &n); err != nil && !errors.Is(err, ErrMissing) {
		return err
	}
	return s.put(tx, state, "expired-uploads", n+1)
}
func (s *Store) Prune() error {
	cutoff := []byte(fmt.Sprintf("%019d~", s.now().Add(-s.Retention()).UnixNano()))
	return s.db.Update(func(tx *bolt.Tx) error {
		// Sort templates while manual assignments still name this mail.
		if err := s.editTemplates(tx, func(*templates) error { return nil }); err != nil {
			return err
		}
		copied := false
		cur := tx.Bucket([]byte(summaries)).Cursor()
		for id, _ := cur.First(); id != nil && bytes.Compare(id, cutoff) < 0; id, _ = cur.First() {
			kept, err := s.keepVersion(tx, string(id))
			if err != nil {
				return err
			}
			copied = copied || kept
			if tx.Bucket([]byte(queue)).Get(id) != nil && !withheld(tx, id) {
				if err := s.countExpiry(tx); err != nil {
					return err
				}
			}
			for _, name := range []string{queue, tagEdits, bodies, summaries} {
				if err := tx.Bucket([]byte(name)).Delete(id); err != nil {
					return err
				}
			}
		}
		if err := s.forgetAssignments(tx, ""); err != nil {
			return err
		}
		if err := s.pruneMarks(tx); err != nil {
			return err
		}
		if err := s.pruneFixes(tx); err != nil {
			return err
		}
		if err := s.editTemplates(tx, func(t *templates) error { return t.prune(copied) }); err != nil {
			return err
		}
		return s.age(tx)
	})
}

// The original queue marker is 1. A separate marker keeps recent backfills
// silent on a newly paired relay, even if tags change before the upload.
const historyUpload byte = 2

func (s *Store) QueueAll(config any) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		if err := s.put(tx, state, "upstream", config); err != nil {
			return err
		}
		return tx.Bucket([]byte(summaries)).ForEach(func(id, _ []byte) error {
			return tx.Bucket([]byte(queue)).Put(id, []byte{historyUpload})
		})
	})
}

func (s *Store) Next() (Pending, error) { return s.NextAfter("") }
func (s *Store) NextAfter(after string) (p Pending, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		cutoff := []byte(fmt.Sprintf("%019d~", s.now().Add(-s.Retention()).UnixNano()))
		if after != "" && bytes.Compare([]byte(after), cutoff) >= 0 {
			cutoff = append([]byte(after), 0)
		}
		cur := tx.Bucket([]byte(queue)).Cursor()
		id, marker := cur.Seek(cutoff)
		for id != nil && withheld(tx, id) {
			id, marker = cur.Next()
		}
		if id == nil {
			return ErrMissing
		}
		r, e := s.lookup(tx, string(id), "")
		p = Pending{Message: r.Message, Revision: r.Revision, Origin: r.Origin, History: len(marker) > 0 && marker[0] == historyUpload}
		return e
	})
	return
}
func (s *Store) Ack(p Pending) error { return s.Finish(p, false) }
func (s *Store) Finish(p Pending, expired bool) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		var r record
		err := s.get(tx, bodies, p.Message.ID, &r)
		if errors.Is(err, ErrMissing) {
			return nil
		}
		if err != nil {
			return err
		}
		if r.Revision != p.Revision || tx.Bucket([]byte(queue)).Get([]byte(p.Message.ID)) == nil {
			return nil
		}
		if expired {
			if err := s.countExpiry(tx); err != nil {
				return err
			}
		}
		return tx.Bucket([]byte(queue)).Delete([]byte(p.Message.ID))
	})
}
func (s *Store) Pending() int {
	count := 0
	s.db.View(func(tx *bolt.Tx) error {
		return tx.Bucket([]byte(queue)).ForEach(func(id, _ []byte) error {
			if !withheld(tx, id) {
				count++
			}
			return nil
		})
	})
	return count
}

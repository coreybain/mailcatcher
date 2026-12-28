package store

import (
	"bytes"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

// A mark saves or hides a capture without rewriting it. The bucket holds the
// state in clear, like the upload queue, so status never decrypts messages.
const (
	marks     = "marks"
	markEdits = "mark-edits"
)

const (
	unmarked = ""
	saved    = "saved"   // Shared example. Exempt from clearing.
	cleared  = "cleared" // Someone cleared it. Never upload it afterwards.
	aged     = "aged"    // Older than the project's own retention.
	kept     = "kept"    // Restored. Exempt from automatic cleanup only.
)

const (
	// MaxActionIDs bounds one project action and each shared ID list.
	MaxActionIDs = 10_000
	markBatch    = 256
	// A workstation can keep mail longer than its relay. Hold undelivered
	// changes past the relay's own expiry so that a clear still reaches it.
	markGrace = 7 * 24 * time.Hour
)

var (
	ErrInvalidAction = errors.New("invalid project action")
	ErrStaleAction   = errors.New("These messages changed since you selected them. Refresh the inbox and try again.")
	ErrTooMany       = fmt.Errorf("This action covers more than %d messages, so nothing changed.", MaxActionIDs)
)

func hidden(mark string) bool { return mark == cleared || mark == aged }

func markOf(tx *bolt.Tx, id []byte) string { return string(tx.Bucket([]byte(marks)).Get(id)) }

func (s *Store) cutoff(age time.Duration) []byte {
	return fmt.Appendf(nil, "%019d~", s.now().Add(-age).UnixNano())
}

func (s *Store) marked(tx *bolt.Tx) (protected, trashed []string) {
	protected, trashed = []string{}, []string{}
	cur := tx.Bucket([]byte(marks)).Cursor()
	for id, mark := cur.Seek(s.cutoff(s.Retention())); id != nil; id, mark = cur.Next() {
		if string(mark) == saved {
			protected = append(protected, string(id))
		} else if hidden(string(mark)) {
			trashed = append(trashed, string(id))
		}
	}
	return
}

// listed is the stored summary. Uploader lets bulk actions address the
// originating workstation without decrypting every message body.
type listed struct {
	model.Message
	Uploader *string `json:"uploader,omitempty"`
}

func (s *Store) uploader(tx *bolt.Tx, m *listed) (string, error) {
	if m.Uploader != nil {
		return *m.Uploader, nil
	}
	// This summary predates the uploader field.
	var r record
	err := s.get(tx, bodies, m.ID, &r)
	return r.Device, err
}

// MarkEdit carries a shared state to the workstation that captured the mail.
type MarkEdit struct {
	ID      string `json:"id"`
	State   string `json:"state"`
	Version string `json:"version"`
}

type queuedMarkEdit struct {
	MarkEdit
	Device string
}

func setMark(tx *bolt.Tx, id, mark string) error {
	if mark == unmarked {
		return tx.Bucket([]byte(marks)).Delete([]byte(id))
	}
	return tx.Bucket([]byte(marks)).Put([]byte(id), []byte(mark))
}

func (s *Store) mark(tx *bolt.Tx, m *listed, mark string) error {
	if err := setMark(tx, m.ID, mark); err != nil {
		return err
	}
	device, err := s.uploader(tx, m)
	if err != nil || device == "" {
		return err
	}
	return s.put(tx, markEdits, m.ID, queuedMarkEdit{MarkEdit{m.ID, mark, Random(16)}, device})
}

func (s *Store) moveMarkEdit(tx *bolt.Tx, id, device string) error {
	var pending queuedMarkEdit
	if err := s.get(tx, markEdits, id, &pending); errors.Is(err, ErrMissing) {
		return nil
	} else if err != nil {
		return err
	}
	pending.Device = device
	return s.put(tx, markEdits, id, pending)
}

// ProjectAction saves, clears or lists captures in one project. It returns
// the requested IDs that now have the requested state, so a retry after a
// lost response gives the same answer.
func (s *Store) ProjectAction(name, action string, ids []string) ([]string, error) {
	name = strings.TrimSpace(name)
	if name == "" || len(name) > 128 {
		return nil, fmt.Errorf("%w: name a project", ErrInvalidAction)
	}
	switch action {
	case "preview", "list", "hidden":
		return s.projectIDs(name, action)
	case "save", "unsave", "trash", "restore":
	default:
		return nil, fmt.Errorf("%w: use save, unsave, trash, restore, preview, hidden or list", ErrInvalidAction)
	}
	if len(ids) > MaxActionIDs {
		return nil, ErrTooMany
	}
	ids = slices.Compact(slices.Sorted(slices.Values(ids)))
	affected := []string{}
	err := s.db.Update(func(tx *bolt.Tx) error {
		rules, err := s.rules(tx)
		if err != nil {
			return err
		}
		protected, trashed := s.marked(tx)
		savedCount, trashCount := len(protected), len(trashed)
		cutoff := s.now().Add(-s.Retention())
		for _, id := range ids {
			var m listed
			if err := s.get(tx, summaries, id, &m); errors.Is(err, ErrMissing) {
				continue
			} else if err != nil {
				return err
			}
			if !m.CapturedAt.After(cutoff) {
				continue
			}
			current := markOf(tx, []byte(id))
			next := current
			// Someone may have sorted this mail elsewhere since the caller
			// looked. Reject the whole request instead of clearing part of it.
			// A restore only brings mail back, so it works from any project.
			if action != "restore" {
				view := m.Message
				if rules.route(&view); view.Project != name {
					return ErrStaleAction
				}
			}
			switch action {
			case "save":
				if hidden(current) {
					return ErrStaleAction
				}
				if next = saved; current != saved {
					savedCount++
				}
			case "unsave":
				if current == saved {
					next = unmarked
				}
			case "trash":
				if current == saved {
					continue
				}
				if !hidden(current) {
					next = cleared
					trashCount++
				}
			case "restore":
				if hidden(current) {
					next = kept
				}
			}
			if savedCount > MaxActionIDs || trashCount > MaxActionIDs {
				return ErrTooMany
			}
			if next != current {
				if err := s.mark(tx, &m, next); err != nil {
					return err
				}
			}
			affected = append(affected, id)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return affected, nil
}

func (s *Store) projectIDs(name, action string) ([]string, error) {
	ids := []string{}
	err := s.db.View(func(tx *bolt.Tx) error {
		rules, err := s.rules(tx)
		if err != nil {
			return err
		}
		cur := tx.Bucket([]byte(summaries)).Cursor()
		for id, _ := cur.Seek(s.cutoff(s.Retention())); id != nil; id, _ = cur.Next() {
			if mark := markOf(tx, id); hidden(mark) != (action == "hidden") || action == "preview" && mark == saved {
				continue
			}
			var m model.Message
			if err := s.get(tx, summaries, string(id), &m); err != nil {
				return err
			}
			if rules.route(&m); m.Project != name {
				continue
			}
			if len(ids) == MaxActionIDs {
				return ErrTooMany
			}
			ids = append(ids, string(id))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return ids, nil
}

// expired reports whether the project keeps mail for less time than the
// service and this capture is past that window.
func (r rules) expired(m *model.Message, now time.Time) bool {
	view := *m
	r.route(&view)
	hours := r.settings[view.Project].RetentionHours
	return hours > 0 && !m.CapturedAt.After(now.Add(-time.Duration(hours)*time.Hour))
}

// age hides mail past its project's retention. It stays restorable until the
// service's own expiry, in case the setting or a rule was a mistake.
func (s *Store) age(tx *bolt.Tx) error {
	rules, err := s.rules(tx)
	if err != nil {
		return err
	}
	shortest := 0
	for _, p := range rules.settings {
		if p.RetentionHours > 0 && (shortest == 0 || p.RetentionHours < shortest) {
			shortest = p.RetentionHours
		}
	}
	if shortest == 0 {
		return nil
	}
	_, trashed := s.marked(tx)
	count := len(trashed)
	until := s.cutoff(time.Duration(shortest) * time.Hour)
	cur := tx.Bucket([]byte(summaries)).Cursor()
	// At the limit, leave mail visible until the service expires it.
	for id, _ := cur.First(); id != nil && bytes.Compare(id, until) < 0 && count < MaxActionIDs; id, _ = cur.Next() {
		if markOf(tx, id) != unmarked {
			continue
		}
		var m listed
		if err := s.get(tx, summaries, string(id), &m); err != nil {
			return err
		}
		if rules.expired(&m.Message, s.now()) {
			if err := s.mark(tx, &m, aged); err != nil {
				return err
			}
			count++
		}
	}
	return nil
}

// ageArrival applies the project's retention as an upload lands. A
// workstation that was offline must not briefly bring back old mail.
func (s *Store) ageArrival(tx *bolt.Tx, r record) error {
	rules, err := s.rules(tx)
	if err != nil || !rules.expired(r.Message, s.now()) {
		return err
	}
	if _, trashed := s.marked(tx); len(trashed) >= MaxActionIDs {
		return nil
	}
	return s.mark(tx, &listed{*r.Message, &r.Device}, aged)
}

// MarkEdits removes acknowledged versions and returns the next batch for one
// uploader. A receipt for a previous version cannot remove a newer change.
func (s *Store) MarkEdits(device string, receipts map[string]string) ([]MarkEdit, error) {
	if device == "" {
		return nil, errors.New("missing uploader")
	}
	read := s.db.View
	if len(receipts) != 0 {
		read = s.db.Update
	}
	edits := make([]MarkEdit, 0)
	err := read(func(tx *bolt.Tx) error {
		bucket := tx.Bucket([]byte(markEdits))
		for id, version := range receipts {
			var pending queuedMarkEdit
			if err := s.get(tx, markEdits, id, &pending); errors.Is(err, ErrMissing) {
				continue
			} else if err != nil {
				return err
			}
			if pending.Device == device && pending.Version == version {
				if err := bucket.Delete([]byte(id)); err != nil {
					return err
				}
			}
		}
		cur := bucket.Cursor()
		for id, _ := cur.First(); id != nil && len(edits) < markBatch; id, _ = cur.Next() {
			var pending queuedMarkEdit
			if err := s.get(tx, markEdits, string(id), &pending); err != nil {
				return err
			}
			if pending.Device == device {
				edits = append(edits, pending.MarkEdit)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return edits, nil
}

// ApplyMarks copies the relay's states onto local captures. The relay is
// authoritative while paired, and only a committed transaction gets receipts.
func (s *Store) ApplyMarks(edits []MarkEdit) (map[string]string, error) {
	receipts := make(map[string]string, len(edits))
	if len(edits) == 0 {
		return receipts, nil
	}
	err := s.db.Update(func(tx *bolt.Tx) error {
		for _, edit := range edits {
			if edit.ID == "" || edit.Version == "" {
				return errors.New("missing mark identifier or version")
			}
			switch edit.State {
			case unmarked, saved, cleared, aged, kept:
			default:
				continue // A newer relay may know states this listener does not.
			}
			if tx.Bucket([]byte(summaries)).Get([]byte(edit.ID)) != nil {
				if err := setMark(tx, edit.ID, edit.State); err != nil {
					return err
				}
			}
			receipts[edit.ID] = edit.Version
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return receipts, nil
}

// withheld keeps mail cleared on this workstation out of the next upload.
// Aged mail still uploads, as the relay applies its own project retention.
func withheld(tx *bolt.Tx, id []byte) bool { return markOf(tx, id) == cleared }

func (s *Store) pruneMarks(tx *bolt.Tx) error {
	for _, old := range []struct {
		bucket string
		cutoff []byte
	}{{marks, s.cutoff(s.Retention())}, {markEdits, s.cutoff(s.Retention() + markGrace)}} {
		cur := tx.Bucket([]byte(old.bucket)).Cursor()
		for id, _ := cur.First(); id != nil && bytes.Compare(id, old.cutoff) < 0; id, _ = cur.First() {
			if err := tx.Bucket([]byte(old.bucket)).Delete(id); err != nil {
				return err
			}
		}
	}
	return nil
}

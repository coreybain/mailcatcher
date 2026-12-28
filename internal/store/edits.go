package store

import (
	"errors"
	"slices"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

const tagEdits = "tag-edits"

// TagEdit carries only the reader's labels and the identifiers needed to
// apply and acknowledge them. Revision belongs to the originating listener.
type TagEdit struct {
	ID       string   `json:"id"`
	Revision uint64   `json:"revision"`
	Version  string   `json:"version"`
	Tags     []string `json:"tags"`
}

type queuedTagEdit struct {
	TagEdit
	Device     string
	CapturedAt time.Time
}

// Receive binds a capture to the grant that uploaded it. The sender identifies
// the same capture independently of that grant when a workstation pairs again.
func (s *Store) Receive(m *model.Message, sender string, revision uint64, device string) error {
	_, err := s.ReceiveNew(m, sender, revision, device)
	return err
}

// ReceiveNew reports a first capture from the same transaction that stores
// it, so even concurrent upload retries only trigger one notification.
func (s *Store) ReceiveNew(m *model.Message, sender string, revision uint64, device string) (bool, error) {
	if sender == "" || device == "" || revision == 0 {
		return false, errors.New("missing upload identity or revision")
	}
	return s.insert(m, sender, revision, false, device)
}

func (s *Store) queueTagEdit(tx *bolt.Tx, r record) error {
	m := r.Message
	return s.put(tx, tagEdits, m.ID, queuedTagEdit{
		TagEdit: TagEdit{ID: m.ID, Revision: r.Revision, Version: Random(16), Tags: m.Tags},
		Device:  r.Device, CapturedAt: m.CapturedAt,
	})
}

func (s *Store) moveTagEdit(tx *bolt.Tx, id, device string) error {
	var pending queuedTagEdit
	if err := s.get(tx, tagEdits, id, &pending); errors.Is(err, ErrMissing) {
		return nil
	} else if err != nil {
		return err
	}
	pending.Device = device
	return s.put(tx, tagEdits, id, pending)
}

// Edits removes acknowledged versions and returns the next batch for one
// uploader. A receipt for a previous version cannot remove a newer edit.
func (s *Store) Edits(device string, receipts map[string]string) ([]TagEdit, error) {
	if device == "" {
		return nil, errors.New("missing uploader")
	}
	read := s.db.View
	if len(receipts) != 0 {
		read = s.db.Update
	}
	edits := make([]TagEdit, 0)
	err := read(func(tx *bolt.Tx) error {
		bucket := tx.Bucket([]byte(tagEdits))
		for id, version := range receipts {
			var pending queuedTagEdit
			if err := s.get(tx, tagEdits, id, &pending); errors.Is(err, ErrMissing) {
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
		cutoff := s.now().Add(-s.Retention())
		cur := bucket.Cursor()
		for id, _ := cur.First(); id != nil && len(edits) < 32; id, _ = cur.Next() {
			var pending queuedTagEdit
			if err := s.get(tx, tagEdits, string(id), &pending); err != nil {
				return err
			}
			if pending.Device == device && pending.CapturedAt.After(cutoff) {
				edits = append(edits, pending.TagEdit)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return edits, nil
}

// ApplyEdits writes reader edits without advancing the listener revision or
// echoing changes back to the relay. Only a committed transaction gets receipts.
func (s *Store) ApplyEdits(edits []TagEdit) (map[string]string, error) {
	receipts := make(map[string]string, len(edits))
	if len(edits) == 0 {
		return receipts, nil
	}
	err := s.db.Update(func(tx *bolt.Tx) error {
		for _, edit := range edits {
			if edit.ID == "" || edit.Version == "" || edit.Revision == 0 {
				return errors.New("missing tag edit identifier or revision")
			}
			tags, err := model.NormalizeTags(edit.Tags)
			if err != nil {
				return err
			}
			r, err := s.lookup(tx, edit.ID, "")
			if errors.Is(err, ErrMissing) {
				receipts[edit.ID] = edit.Version
				continue
			}
			if err != nil {
				return err
			}
			if r.Sender != "" || r.Revision < edit.Revision {
				continue
			}
			if r.Revision == edit.Revision && !slices.Equal(r.Message.Tags, tags) {
				r.Message.Tags = tags
				if err := s.write(tx, r, false); err != nil {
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

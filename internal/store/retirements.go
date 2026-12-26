package store

import (
	"errors"

	bolt "go.etcd.io/bbolt"
)

// Retirement is an old uploader grant awaiting removal from its own relay.
// It can only be used by the retirement worker, never for uploads.
type Retirement struct{ URL, Token string }

const retirements = "retirements"

func (s *Store) retired(tx *bolt.Tx) (map[string]Retirement, error) {
	grants := map[string]Retirement{}
	err := s.get(tx, state, retirements, &grants)
	if errors.Is(err, ErrMissing) {
		return grants, nil
	}
	return grants, err
}

func (s *Store) Retirements() (map[string]Retirement, error) {
	var grants map[string]Retirement
	err := s.db.View(func(tx *bolt.Tx) error {
		var err error
		grants, err = s.retired(tx)
		return err
	})
	return grants, err
}

func (s *Store) Retired(id string) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		grants, err := s.retired(tx)
		if err != nil {
			return err
		}
		delete(grants, id)
		return s.put(tx, state, retirements, grants)
	})
}

func (s *Store) queueRetirement(tx *bolt.Tx, old Retirement) error {
	if old.Token == "" {
		return nil
	}
	grants, err := s.retired(tx)
	if err != nil {
		return err
	}
	grants[Random(16)] = old
	return s.put(tx, state, retirements, grants)
}
func (s *Store) QueueRetirement(old Retirement) error {
	return s.db.Update(func(tx *bolt.Tx) error { return s.queueRetirement(tx, old) })
}

// Atomically stop uploads and schedule removal of the old grant. Local mail
// stays readable even if the service exits before it can contact the relay.
func (s *Store) Disconnect() error {
	return s.db.Update(func(tx *bolt.Tx) error {
		var old Retirement
		if err := s.get(tx, state, "upstream", &old); err != nil && !errors.Is(err, ErrMissing) {
			return err
		}
		if err := s.queueRetirement(tx, old); err != nil {
			return err
		}
		for _, key := range []string{"upstream", "expired-uploads"} {
			if err := tx.Bucket([]byte(state)).Delete([]byte(key)); err != nil {
				return err
			}
		}
		if err := tx.DeleteBucket([]byte(queue)); err != nil {
			return err
		}
		_, err := tx.CreateBucket([]byte(queue))
		return err
	})
}

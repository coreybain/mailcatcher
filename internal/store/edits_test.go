package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/model"
)

func editStore(t *testing.T, at time.Time) *Store {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "private"), time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	s.now = func() time.Time { return at }
	t.Cleanup(func() { s.Close() })
	return s
}

func pollEdits(t *testing.T, s *Store, device string, receipts map[string]string, want int) []TagEdit {
	t.Helper()
	got, err := s.Edits(device, receipts)
	if err != nil || len(got) != want {
		t.Fatalf("wanted %d edits for %s, got %d, err %v", want, device, len(got), err)
	}
	return got
}

func TestTagEditDeliveryAndIsolation(t *testing.T) {
	at := time.Now().UTC()
	relay, listener := editStore(t, at), editStore(t, at)
	const device, sender = "grant-id-private", "sender-private"
	m := &model.Message{ID: NewID(at), CapturedAt: at, Run: "run1", Subject: "private-email-subject"}
	if err := listener.Insert(m, "", 1, false); err != nil {
		t.Fatal(err)
	}
	if err := relay.Receive(m, sender, 1, device); err != nil {
		t.Fatal(err)
	}
	if _, err := relay.Tags(m.ID, "", []string{"first"}, false); err != nil {
		t.Fatal(err)
	}
	first := pollEdits(t, relay, device, nil, 1)[0]
	if first.ID != m.ID || first.Revision != 1 || first.Version == "" || !slices.Equal(first.Tags, []string{"first"}) {
		t.Fatalf("wrong edit: %+v", first)
	}
	if _, err := relay.Tags(m.ID, "", []string{" Review-Private ", "review-private"}, false); err != nil {
		t.Fatal(err)
	}
	second := pollEdits(t, relay, device, map[string]string{m.ID: first.Version}, 1)
	if second[0].Version == first.Version || !slices.Equal(second[0].Tags, []string{"review-private"}) {
		t.Fatalf("stale receipt affected latest edit: %+v", second)
	}
	pollEdits(t, relay, "other", map[string]string{m.ID: second[0].Version}, 0)
	pollEdits(t, relay, device, nil, 1)
	raw, err := os.ReadFile(relay.db.Path())
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{device, sender, second[0].Version, "review-private"} {
		if bytes.Contains(raw, []byte(value)) {
			t.Fatal("unencrypted tag edit in storage")
		}
	}
	payload, err := json.Marshal(second[0])
	if err != nil {
		t.Fatal(err)
	}
	var fields map[string]any
	if err := json.Unmarshal(payload, &fields); err != nil || len(fields) != 4 ||
		fields["id"] != m.ID || fields["version"] != second[0].Version || fields["revision"] != float64(1) || fields["tags"] == nil {
		t.Fatalf("unexpected edit fields: %s", payload)
	}
	second[0].Tags = []string{" REVIEW-private ", "review-private"}
	receipts, err := listener.ApplyEdits(second)
	if err != nil || receipts[m.ID] != second[0].Version || listener.Pending() != 0 {
		t.Fatal("missing receipt or edit echoed to relay", receipts, err)
	}
	matches, err := listener.List(Query{Run: "run1", Tags: []string{"review-private"}})
	if err != nil || len(matches) != 1 || matches[0].ID != m.ID || len(matches[0].Tags) != 1 {
		t.Fatal("private run cannot find tagged capture", matches, err)
	}
	pollEdits(t, relay, device, receipts, 0)
	pollEdits(t, relay, device, receipts, 0)
}

func TestRePairAndConcurrentLocalEdit(t *testing.T) {
	at := time.Now().UTC()
	relay, listener := editStore(t, at), editStore(t, at)
	m := &model.Message{ID: NewID(at), CapturedAt: at, Run: "run1"}
	if err := listener.Insert(m, "", 1, false); err != nil {
		t.Fatal(err)
	}
	if err := relay.Receive(m, "sender", 1, "old"); err != nil {
		t.Fatal(err)
	}
	if _, err := relay.Tags(m.ID, "", []string{"phone"}, false); err != nil {
		t.Fatal(err)
	}
	if err := relay.Receive(m, "other", 1, "new"); !errors.Is(err, ErrConflict) {
		t.Fatal("unverified workstation claimed an edit")
	}
	pollEdits(t, relay, "new", nil, 0)
	old := pollEdits(t, relay, "old", nil, 1)
	if err := relay.Receive(m, "sender", 1, "new"); err != nil {
		t.Fatal(err)
	}
	pollEdits(t, relay, "old", map[string]string{m.ID: old[0].Version}, 0)
	moved := pollEdits(t, relay, "new", nil, 1)
	if !slices.Equal(moved[0].Tags, []string{"phone"}) {
		t.Fatal("re-pair lost pending labels")
	}

	// Either commit order must preserve the newer workstation revision.
	start := make(chan struct{})
	results := make(chan error, 2)
	go func() {
		<-start
		_, err := listener.ApplyEdits(moved)
		results <- err
	}()
	go func() {
		<-start
		_, err := listener.Tags(m.ID, "run1", []string{"local"}, true)
		results <- err
	}()
	close(start)
	for range 2 {
		if err := <-results; err != nil {
			t.Fatal(err)
		}
	}
	if receipts, err := listener.ApplyEdits(moved); err != nil || receipts[m.ID] != moved[0].Version {
		t.Fatal("obsolete edit was not acknowledged", receipts, err)
	}
	next, err := listener.Next()
	if err != nil || next.Revision != 2 || !slices.Equal(next.Message.Tags, []string{"local"}) {
		t.Fatal("listener edit lost or revision changed", next, err)
	}
	if err := relay.Receive(next.Message, "sender", next.Revision, "new"); err != nil {
		t.Fatal(err)
	}
	pollEdits(t, relay, "new", nil, 0)
	if _, err := relay.Tags(m.ID, "", nil, false); err != nil {
		t.Fatal(err)
	}
	if err := relay.Receive(m, "sender", 1, "old"); err != nil {
		t.Fatal(err)
	}
	pollEdits(t, relay, "old", nil, 0)
	clear := pollEdits(t, relay, "new", nil, 1)
	if clear[0].Revision != 2 || len(clear[0].Tags) != 0 {
		t.Fatal("stale upload superseded a pending clear")
	}
}

func TestApplyEditsRollbackAndExpiry(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	m := &model.Message{ID: NewID(at), CapturedAt: at, Tags: []string{"before"}}
	if err := s.Insert(m, "", 1, false); err != nil {
		t.Fatal(err)
	}
	first := TagEdit{ID: m.ID, Revision: 1, Version: "one", Tags: []string{"after"}}
	bad := TagEdit{ID: NewID(at), Revision: 1, Version: "two", Tags: []string{strings.Repeat("x", 65)}}
	if receipts, err := s.ApplyEdits([]TagEdit{first, bad}); err == nil || len(receipts) != 0 {
		t.Fatal("invalid batch committed")
	}
	detail, err := s.Detail(m.ID, "")
	if err != nil || !slices.Equal(detail.Tags, []string{"before"}) {
		t.Fatal("part of the rejected batch was applied")
	}
	bad.Tags = nil
	s.now = func() time.Time { return at.Add(time.Hour) }
	receipts, err := s.ApplyEdits([]TagEdit{first, bad})
	if err != nil || receipts[first.ID] != first.Version || receipts[bad.ID] != bad.Version {
		t.Fatal("expired and missing messages should be acknowledged", receipts, err)
	}
}

func TestTagEditBatchAndPruning(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	for range 33 {
		m := &model.Message{ID: NewID(at), CapturedAt: at}
		if err := s.Receive(m, Random(16), 1, "device"); err != nil {
			t.Fatal(err)
		}
		if _, err := s.Tags(m.ID, "", []string{"phone"}, false); err != nil {
			t.Fatal(err)
		}
	}
	receipts := make(map[string]string)
	for _, edit := range pollEdits(t, s, "device", nil, 32) {
		receipts[edit.ID] = edit.Version
	}
	pollEdits(t, s, "device", receipts, 1)
	s.now = func() time.Time { return at.Add(time.Hour) }
	pollEdits(t, s, "device", nil, 0)
	if err := s.Prune(); err != nil {
		t.Fatal(err)
	}
	s.now = func() time.Time { return at }
	pollEdits(t, s, "device", nil, 0)
}

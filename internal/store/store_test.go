package store

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"mailcatcher/internal/model"
)

func TestEncryptedHistoryAndExpiry(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "private")
	db, err := Open(dir, 24*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	at := time.Now().UTC()
	m := &model.Message{ID: NewID(at), Subject: "private-subject-marker", Workstation: "Machine 8", CapturedAt: at, Run: "run1", Project: "Harbour", Text: "private-body-marker", Headers: map[string][]string{"To": {"hi@example.test"}}, Attachments: []model.Attachment{{Name: "private-invoice.png", Data: []byte{1, 2, 3}}}}
	if err := db.Insert(m, "", 1, false); err != nil {
		t.Fatal(err)
	}
	if err := db.QueueAll("private-token-marker"); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(dir, "inbox.db"))
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{m.Subject, m.Text, m.Workstation, "private-invoice.png", "private-token-marker", "hi@example.test"} {
		if bytes.Contains(b, []byte(secret)) {
			t.Errorf("data visible in database: %q", secret)
		}
	}
	db, err = Open(dir, 24*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	db.now = func() time.Time { return at.Add(23 * time.Hour) }
	var token string
	if err = db.Load("upstream", &token); err != nil || token != "private-token-marker" {
		t.Fatal("lost pairing", err)
	}
	results, err := db.List(Query{Project: "Harbour"})
	if err != nil || len(results) != 1 || results[0].Text != "" || results[0].Headers != nil || results[0].Attachments[0].Data != nil {
		t.Fatal("incorrect summary", results, err)
	}
	detail, err := db.Detail(m.ID, m.Run)
	if err != nil || detail.Subject != m.Subject || !bytes.Equal(detail.Attachments[0].Data, []byte{1, 2, 3}) {
		t.Fatal("incorrect detail", detail, err)
	}
	if _, err = db.Detail(m.ID, "run2"); !errors.Is(err, ErrMissing) {
		t.Fatal("wrong run returned data")
	}
	db.now = func() time.Time { return at.Add(24 * time.Hour) }
	if _, err = db.Detail(m.ID, m.Run); !errors.Is(err, ErrMissing) {
		t.Fatal("expired detail")
	}
	if _, err = db.Next(); !errors.Is(err, ErrMissing) {
		t.Fatal("expired upload")
	}
	if results, err = db.List(Query{}); err != nil || len(results) != 0 {
		t.Fatal("expired list", err)
	}
	if err = db.Prune(); err != nil || db.Pending() != 0 || db.ExpiredUploads() != 1 {
		t.Fatal("did not prune", err)
	}
	db.now = func() time.Time { return at }
	if _, err = db.Detail(m.ID, m.Run); !errors.Is(err, ErrMissing) {
		t.Fatal("message remained after pruning")
	}
}

func TestUploadRaceAndRepeatedDelivery(t *testing.T) {
	db, err := Open(filepath.Join(t.TempDir(), "private"), time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	at := time.Now()
	m := &model.Message{ID: NewID(at), CapturedAt: at, Project: "A", Run: "r1", Experiment: "winter"}
	if err = db.Insert(m, "", 1, true); err != nil {
		t.Fatal(err)
	}
	first, err := db.Next()
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Tags(m.ID, "r2", nil, true); !errors.Is(err, ErrMissing) {
		t.Fatal("cross-run write")
	}
	if _, err = db.Tags(m.ID, "r1", []string{" Booking ", "booking", "A"}, true); err != nil {
		t.Fatal(err)
	}
	if err = db.Ack(first); err != nil {
		t.Fatal(err)
	}
	next, err := db.Next()
	if err != nil || next.Revision != 2 || !slices.Equal(next.Message.Tags, []string{"booking", "a"}) {
		t.Fatal("inflight edit lost", next, err)
	}
	if err = db.Ack(next); err != nil || db.Pending() != 0 {
		t.Fatal("edit still queued")
	}
	list, err := db.List(Query{Tags: []string{"booking", "a"}, Experiment: "winter"})
	if err != nil || len(list) != 1 {
		t.Fatal("missing match")
	}
	list, err = db.List(Query{Tags: []string{"booking", "b"}})
	if err != nil || len(list) != 0 {
		t.Fatal("tag filter should require every tag")
	}
	m.ID = NewID(at)
	if err = db.Insert(m, "station1", 1, false); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Tags(m.ID, "", []string{"phone"}, false); err != nil {
		t.Fatal(err)
	}
	if err = db.Insert(m, "station1", 1, false); err != nil {
		t.Fatal(err)
	}
	if err = db.Insert(m, "station2", 2, false); !errors.Is(err, ErrConflict) {
		t.Fatal("accepted unrelated update")
	}
	if detail, err := db.Detail(m.ID, ""); err != nil || !slices.Equal(detail.Tags, []string{"phone"}) {
		t.Fatal("duplicate changed edited tags")
	}
}

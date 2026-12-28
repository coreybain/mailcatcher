package store

import (
	"testing"
	"time"

	"mailcatcher/internal/model"
)

func TestAssignmentBeyondFirstPage(t *testing.T) {
	now := time.Now().UTC()
	s := editStore(t, now)
	edit(t, s, ProjectEdit{Name: "Orders"}, nil)
	first := capture(t, s, now.Add(-time.Minute), model.Message{From: "help@example.test"})
	for i := range 500 {
		capture(t, s, now.Add(-time.Duration(i)*time.Millisecond), model.Message{From: "orders@example.test"})
	}
	input := Assignment{Name: "Orders", IDs: []string{first}}
	plan, err := s.Assign("reader", input)
	if err != nil || len(plan.Messages) != 501 || len(plan.Choices) != 4 {
		t.Fatal(err, len(plan.Messages))
	}
	choice := plan.Choices[2]
	if choice.Scope != "domain" || len(choice.IDs) != 501 {
		t.Fatal(choice.Scope, len(choice.IDs))
	}
	input.Scope, input.Snapshot = "domain", choice.Snapshot
	if _, err = s.Assign("reader", input); err != nil {
		t.Fatal(err)
	}
	extra := capture(t, s, now, model.Message{From: "orders@example.test"})
	msg, err := s.Detail(extra, "")
	if err != nil || msg.Project != "Unsorted" {
		t.Fatal("one-time assignment created a future rule", err)
	}
	mail, err := s.List(Query{Project: "Orders", Limit: 550})
	if err != nil || len(mail) != 501 {
		t.Fatal("missing retained messages", err, len(mail))
	}
	original, err := s.Next()
	if err != nil || original.Message.Project != "" {
		t.Fatal("modified upload", err)
	}
	s.now = func() time.Time { return now.Add(2 * time.Hour) }
	if err = s.Prune(); err != nil {
		t.Fatal(err)
	}
	catalog, err := s.Catalog()
	if err != nil || len(catalog.Assignments) > 0 {
		t.Fatal("expired assignments retained", err)
	}
}

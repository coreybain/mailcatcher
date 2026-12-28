package server

import (
	"slices"
	"testing"

	"mailcatcher/internal/store"
)

const assignPath = "projects/assign"

func previewDrop(t *testing.T, h *instance, reader, project string, ids ...string) store.AssignmentPreview {
	t.Helper()
	var p store.AssignmentPreview
	h.request(t, "POST", assignPath, reader, store.Assignment{Name: project, IDs: ids}, 200, &p)
	return p
}

func TestAssignmentAcrossReaders(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	reader := relay.pair(t, "reader").Token
	other := relay.pair(t, "reader").Token
	local := start(t, Config{Name: "Laptop"})
	const project = "Quotes"
	relay.request(t, "PUT", "projects", reader, store.ProjectEdit{Name: project, Senders: []string{}}, 200, nil)
	var p challenge
	local.request(t, "POST", "listener/pair", local.owner, object{"url": relay.url}, 200, &p)
	relay.request(t, "POST", "pair/"+p.ID+"/approve", reader, object{}, 200, nil)
	send := func(addr string) { projectMail(t, local.SMTPAddress(), "From: Team <"+addr+">\r\n") }
	send("login@quote.co.uk")
	send("login@quote.co.uk")
	send("help@quote.co.uk")
	send("news@updates.quote.co.uk")
	send("lookalike@notquote.co.uk")
	eventually(t, func() bool { return len(relay.messages(t, reader)) == 5 })
	mail := relay.messages(t, reader)
	id := mail[4].ID
	plan := previewDrop(t, relay, reader, project, id)
	if len(plan.Choices) != 4 || len(plan.Messages) != 4 {
		t.Fatal(plan)
	}
	for i, want := range []int{1, 2, 3, 4} {
		if len(plan.Choices[i].IDs) != want {
			t.Fatal(plan)
		}
	}
	if plan.Choices[3].Value != "quote.co.uk" {
		t.Fatal(plan)
	}
	req := store.Assignment{Name: project, IDs: []string{id}, Scope: "provider", Snapshot: plan.Choices[3].Snapshot, Future: true}
	relay.request(t, "POST", assignPath, "", req, 401, nil)
	relay.request(t, "POST", assignPath, relay.pair(t, "uploader").Token, req, 403, nil)
	send("late@quote.co.uk")
	eventually(t, func() bool { return len(relay.messages(t, reader)) == 6 })
	relay.request(t, "POST", assignPath, reader, req, 409, nil)
	req.Snapshot = previewDrop(t, relay, reader, project, id).Choices[3].Snapshot
	var result store.AssignmentPreview
	relay.request(t, "POST", assignPath, reader, req, 200, &result)
	if result.Undo == "" {
		t.Fatal("missing undo")
	}
	send("new@another.quote.co.uk")
	eventually(t, func() bool { return len(relay.messages(t, other)) == 7 })
	for _, m := range relay.messages(t, other) {
		if (m.ID == mail[0].ID) != (m.Project == "Unsorted") {
			t.Fatal(m.From, m.Project)
		}
	}
	var catalog struct{ ProjectSettings store.Settings }
	relay.request(t, "GET", "status?projects=1", other, nil, 200, &catalog)
	if !slices.Equal(catalog.ProjectSettings[project].Domains, []string{"*.quote.co.uk"}) {
		t.Fatal(catalog)
	}
	relay.request(t, "POST", assignPath, other, store.Assignment{Undo: result.Undo}, 409, nil)
	relay.request(t, "POST", assignPath, reader, store.Assignment{Undo: result.Undo}, 200, nil)
	for _, m := range relay.messages(t, other) {
		if m.Project != "Unsorted" {
			t.Fatal("rule not undone")
		}
	}
	ids := []string{id, mail[2].ID}
	batch := previewDrop(t, relay, reader, project, ids...)
	if len(batch.Choices) != 3 || batch.Choices[1].Scope != "domain" {
		t.Fatal(batch)
	}
	relay.request(t, "POST", assignPath, reader, store.Assignment{Name: project, IDs: ids, Scope: "selected", Snapshot: batch.Choices[0].Snapshot}, 200, &result)
	relay.stop()
	relay = start(t, relay.cfg)
	for _, m := range relay.messages(t, other) {
		if slices.Contains(ids, m.ID) != (m.Project == project) {
			t.Fatal("manual assignment not persisted")
		}
	}
	relay.request(t, "POST", assignPath, reader, store.Assignment{Undo: result.Undo}, 200, nil)
	for _, m := range relay.messages(t, other) {
		if m.Project != "Unsorted" {
			t.Fatal("batch not undone")
		}
	}
}

func TestAssignmentProtections(t *testing.T) {
	h := start(t, Config{Name: "Mac"})
	r := h.pair(t, "reader").Token
	h.request(t, "PUT", "projects", r, store.ProjectEdit{Name: "Old", Senders: []string{"a@example.test"}}, 200, nil)
	h.request(t, "PUT", "projects", r, store.ProjectEdit{Name: "New", Senders: []string{}}, 200, nil)
	for _, host := range []string{"gmail.com", "outlook.com", "hotmail.co.uk", "co.uk", "mail.yahoo.com"} {
		projectMail(t, h.SMTPAddress(), "From: foo@"+host+"\r\n")
		id := h.messages(t, r)[0].ID
		p := previewDrop(t, h, r, "New", id)
		if len(p.Choices) != 2 || p.Notice == "" {
			t.Fatal(p)
		}
		h.request(t, "POST", assignPath, r, store.Assignment{Name: "New", IDs: []string{id}, Scope: "provider", Future: true}, 400, nil)
	}
	projectMail(t, h.SMTPAddress(), "From: a@example.test\r\nX-Mailcatcher-Project: Explicit\r\n")
	fixed := h.messages(t, r)[0].ID
	h.request(t, "POST", assignPath, r, store.Assignment{Name: "New", IDs: []string{fixed}}, 400, nil)
	projectMail(t, h.SMTPAddress(), "From: a@example.test\r\n")
	id := h.messages(t, r)[0].ID
	p := previewDrop(t, h, r, "New", id)
	if len(p.Messages) != 1 || p.Messages[0].Project != "Old" {
		t.Fatal(p)
	}
	for _, c := range p.Choices[1:] {
		if c.Conflict != "Old" {
			t.Fatal(c)
		}
		h.request(t, "POST", assignPath, r, store.Assignment{Name: "New", IDs: []string{id}, Scope: c.Scope, Future: true, Snapshot: c.Snapshot}, 400, nil)
	}
	req := store.Assignment{Name: "New", IDs: []string{id}, Scope: "selected", Snapshot: p.Choices[0].Snapshot}
	var result store.AssignmentPreview
	h.request(t, "POST", assignPath, r, req, 200, &result)
	if h.messages(t, r)[0].Project != "New" {
		t.Fatal("rule overwrote manual move")
	}
	h.request(t, "POST", assignPath, r, req, 409, nil)
	h.request(t, "PUT", "projects", r, store.ProjectEdit{Name: "New", Senders: []string{}, Previous: []string{}, Remove: true}, 200, nil)
	h.request(t, "POST", assignPath, r, store.Assignment{Undo: result.Undo}, 409, nil)
	h.request(t, "PUT", "projects", r, store.ProjectEdit{Name: "New", Senders: []string{}}, 200, nil)
	if h.messages(t, r)[0].Project != "Old" {
		t.Fatal("deleted project kept a manual move")
	}
}

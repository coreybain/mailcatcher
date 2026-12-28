package store

import (
	"errors"
	"fmt"
	"math/rand/v2"
	"slices"
	"strings"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

// designed captures one email with a known design. An empty template leaves
// out the header.
func designed(t *testing.T, s *Store, at time.Time, template, layout, from string) string {
	t.Helper()
	return capture(t, s, at, model.Message{Template: template, Layout: layout, From: from, Subject: "About " + layout, Text: "x", Size: int64(len(layout))})
}

// shown describes the listed templates, for example "Unsorted/welcome 1:a 2:b".
// A suggestion has a question mark, and a removed version has a minus.
func shown(t *testing.T, s *Store) []string {
	t.Helper()
	list, err := s.Templates()
	if err != nil {
		t.Fatal(err)
	}
	out := []string{}
	for _, item := range list {
		line := item.Project + "/" + item.Name
		if item.Suggested {
			line = item.Project + "/?"
		}
		total := 0
		for _, v := range slices.Backward(item.Versions) {
			m, err := s.TemplateVersion(item.ID, v.Number)
			if err != nil || m.ID != v.MessageID || m.Project != item.Project {
				t.Fatalf("%s version %d opens %+v, want %s, err %v", line, v.Number, m, v.MessageID, err)
			}
			mark := " "
			if v.Excluded {
				mark = " -"
			} else {
				total++
			}
			line += fmt.Sprintf("%s%d:%s", mark, v.Number, m.Layout)
		}
		if total != item.Total {
			t.Fatalf("%s has total %d, want %d", line, item.Total, total)
		}
		out = append(out, line)
	}
	return out
}

func expect(t *testing.T, s *Store, why string, want ...string) {
	t.Helper()
	if got := shown(t, s); !slices.Equal(got, want) {
		t.Fatalf("%s\n got %q\nwant %q", why, got, want)
	}
}

func templateID(t *testing.T, s *Store, project, name string) string {
	t.Helper()
	list, err := s.Templates()
	if err != nil {
		t.Fatal(err)
	}
	for _, item := range list {
		if item.Project == project && (item.Name == name || name == "" && item.Suggested) {
			return item.ID
		}
	}
	t.Fatalf("no template %s/%s", project, name)
	return ""
}

func prune(t *testing.T, s *Store) {
	t.Helper()
	if err := s.Prune(); err != nil {
		t.Fatal(err)
	}
}

func TestVersionNumbersStayWithTheirDesign(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	const from = "a@one.test"
	edit(t, s, ProjectEdit{Name: "Harbour", Senders: []string{from}}, nil)
	designed(t, s, at.Add(-9*time.Minute), "welcome", "a", from)
	designed(t, s, at.Add(-8*time.Minute), "welcome", "b", from)
	designed(t, s, at.Add(-7*time.Minute), "welcome", "a", from)
	designed(t, s, at.Add(-6*time.Minute), "welcome", "", from) // no design yet, so no history
	expect(t, s, "a repeated design is not a new version", "Harbour/welcome 1:a 2:b")
	id := templateID(t, s, "Harbour", "welcome")

	if _, err := s.ExcludeVersion(id, 2, true); err != nil {
		t.Fatal(err)
	}
	designed(t, s, at.Add(-5*time.Minute), "welcome", "b", from)
	designed(t, s, at.Add(-4*time.Minute), "welcome", "c", from)
	expect(t, s, "a removed version keeps its number", "Harbour/welcome 1:a -2:b 3:c")
	designed(t, s, at.Add(-3*time.Minute), "", "b", from)
	expect(t, s, "a removed design can be suggested again", "Harbour/welcome 1:a -2:b 3:c", "Harbour/? 1:b")
	if out, err := s.ExcludeVersion(id, 2, false); err != nil || out.Versions[1].Captures != 3 {
		t.Fatal("lost captures seen while the version was removed", out, err)
	}
	expect(t, s, "putting it back takes the suggestion with it", "Harbour/welcome 1:a 2:b 3:c")

	// Two named templates share a design. When one goes, the other has it.
	designed(t, s, at.Add(-2*time.Minute), "copy", "a", from)
	if err := s.DeleteTemplate(id); err != nil {
		t.Fatal(err)
	}
	designed(t, s, at.Add(-time.Minute), "copy", "a", from)
	designed(t, s, at, "", "a", from)
	expect(t, s, "a shared design finds the template that is left", "Harbour/copy 1:a")
	id = templateID(t, s, "Harbour", "copy")
	if _, err := s.ExcludeVersion(id, 9, true); !errors.Is(err, ErrMissing) {
		t.Fatal(err)
	}
}

func TestVersionsFromWorkstationsOutOfOrder(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	receive := func(ago time.Duration, layout, device string, warnings int) *model.Message {
		m := &model.Message{ID: NewID(at.Add(-ago)), CapturedAt: at.Add(-ago), Template: "welcome", Layout: layout, From: "a@one.test", Size: int64(ago), Findings: []model.Finding{{Severity: "passed"}, {Severity: "unchecked"}}}
		for i := range warnings {
			m.Findings = append(m.Findings, model.Finding{Severity: []string{"warning", "error"}[i%2]})
		}
		if err := s.Receive(m, "sender-"+device, 1, device); err != nil {
			t.Fatal(err)
		}
		return m
	}
	newest := receive(time.Minute, "a", "one", 3)
	receive(2*time.Minute, "b", "one", 0)
	// This workstation was asleep. Its captures are older than both.
	oldest := receive(30*time.Minute, "a", "two", 1)
	receive(20*time.Minute, "c", "two", 0)
	if err := s.Receive(oldest, "sender-two", 1, "two"); err != nil { // a retried upload
		t.Fatal(err)
	}
	expect(t, s, "numbers follow arrival and stay", "Unsorted/welcome 1:a 2:b 3:c")
	list, _ := s.Templates()
	v := list[0].Versions[2]
	if v.Captures != 2 || v.MessageID != newest.ID || v.Warnings != 3 || v.Size != newest.Size || v.PlainText || !v.FirstSeen.Equal(oldest.CapturedAt) || !v.LastSeen.Equal(newest.CapturedAt) {
		t.Fatalf("wrong capture behind the version: %+v", v)
	}
}

func TestSuggestionsAndNames(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	const from = "a@one.test"
	edit(t, s, ProjectEdit{Name: "Harbour", Senders: []string{from}}, nil)
	name := func(id, name string, merged bool, want error) {
		t.Helper()
		out, got, err := s.NameTemplate(id, name)
		if !errors.Is(err, want) || want == nil && (err != nil || got != merged || out.Suggested) {
			t.Fatal("name", name, out, got, err)
		}
	}
	designed(t, s, at.Add(-9*time.Minute), "", "a", from)
	list, _ := s.Templates()
	if len(list) != 1 || !list[0].Suggested || list[0].Name != "About a" {
		t.Fatalf("%+v", list)
	}
	first := list[0].ID
	name(first, " ", false, ErrInvalidTemplate)
	name(first, strings.Repeat("x", 129), false, ErrInvalidTemplate)
	name(first, " welcome ", false, nil)
	designed(t, s, at.Add(-8*time.Minute), "", "a", from)
	designed(t, s, at.Add(-7*time.Minute), "", "b", from)
	expect(t, s, "later mail joins the name", "Harbour/welcome 1:a", "Harbour/? 1:b")
	name(templateID(t, s, "Harbour", ""), "welcome", true, nil)
	designed(t, s, at.Add(-6*time.Minute), "", "b", from)
	expect(t, s, "a second design becomes the next version", "Harbour/welcome 1:a 2:b")
	if templateID(t, s, "Harbour", "welcome") != first {
		t.Fatal("a merge changed the ID people already have")
	}
	name(first, "hello", false, nil)

	// A header names a design that was only suggested.
	designed(t, s, at.Add(-5*time.Minute), "", "c", from)
	designed(t, s, at.Add(-4*time.Minute), "receipt", "c", from)
	designed(t, s, at.Add(-3*time.Minute), "", "c", from)
	expect(t, s, "the header takes over the suggestion", "Harbour/hello 1:a 2:b", "Harbour/receipt 1:c")
	name(templateID(t, s, "Harbour", "receipt"), "other", false, ErrInvalidTemplate)
	name(first, "receipt", true, nil)
	expect(t, s, "renaming to a known name merges", "Harbour/receipt 1:c 2:a 3:b")

	// Someone removes a design, then names it the same again.
	id := templateID(t, s, "Harbour", "receipt")
	if _, err := s.ExcludeVersion(id, 2, true); err != nil {
		t.Fatal(err)
	}
	designed(t, s, at.Add(-2*time.Minute), "", "a", from)
	name(templateID(t, s, "Harbour", ""), "receipt", true, nil)
	expect(t, s, "naming puts it back", "Harbour/receipt 1:c 2:a 3:b")

	// Removing the only version of a suggestion dismisses it.
	designed(t, s, at.Add(-time.Minute), "", "d", from)
	if _, err := s.ExcludeVersion(templateID(t, s, "Harbour", ""), 1, true); err != nil {
		t.Fatal(err)
	}
	designed(t, s, at, "", "d", from)
	expect(t, s, "a dismissed suggestion stays dismissed", "Harbour/receipt 1:c 2:a 3:b", "Harbour/? -1:d")
}

func TestUnsortedSuggestionsWaitForAProject(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	s.db.NoSync = true
	const from = "a@one.test"
	capture(t, s, at.Add(-59*time.Minute), model.Message{Project: "Pier", ProjectHeader: true, Layout: "p"})
	designed(t, s, at.Add(-9*time.Minute), "", "a", from)
	designed(t, s, at.Add(-8*time.Minute), "", "a", from)
	designed(t, s, at.Add(-8*time.Minute), "named", "b", from)
	expect(t, s, "only a header shows unsorted mail", "Unsorted/named 1:b", "Pier/? 1:p")
	for i := range maxSuggestions - 1 {
		designed(t, s, at.Add(time.Duration(i-400)*time.Second), "", fmt.Sprint("note", i), "noise@two.test")
	}
	edit(t, s, ProjectEdit{Name: "Harbour", Senders: []string{from}}, nil)
	expect(t, s, "a project brings the history", "Harbour/named 1:b", "Harbour/? 1:a", "Pier/? 1:p")
	if list, _ := s.Templates(); list[1].Versions[0].Captures != 2 {
		t.Fatal("lost captures from before the project", list[1])
	}
	for i := range maxSuggestions + 5 {
		designed(t, s, at.Add(time.Duration(i-300)*time.Second), "", fmt.Sprint("late", i), "noise@two.test")
	}
	expect(t, s, "unsorted mail has its own share", "Harbour/named 1:b", "Harbour/? 1:a", "Pier/? 1:p")
}

func TestTemplatesFollowProjects(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	designed(t, s, at.Add(-9*time.Minute), "welcome", "a", "a@one.test")
	designed(t, s, at.Add(-8*time.Minute), "welcome", "b", "a@one.test")
	id := templateID(t, s, "Unsorted", "welcome")
	edit(t, s, ProjectEdit{Name: "Harbour", Senders: []string{"a@one.test"}}, nil)
	expect(t, s, "a sender rule moves the whole template", "Harbour/welcome 1:a 2:b")
	if templateID(t, s, "Harbour", "welcome") != id {
		t.Fatal("a move changed the ID")
	}
	// The project is renamed: the old one goes, then a new one gets its rules.
	edit(t, s, ProjectEdit{Name: "Harbour", Previous: []string{"a@one.test"}, Remove: true}, nil)
	expect(t, s, "a deleted project returns its templates", "Unsorted/welcome 1:a 2:b")
	edit(t, s, ProjectEdit{Name: "Pier", Senders: []string{"a@one.test"}}, nil)
	expect(t, s, "the new name takes them", "Pier/welcome 1:a 2:b")

	// A second sender has its own history, then moves into the same project.
	designed(t, s, at.Add(-7*time.Minute), "welcome", "c", "b@two.test")
	moved := designed(t, s, at.Add(-6*time.Minute), "welcome", "d", "b@two.test")
	expect(t, s, "same name, two projects", "Pier/welcome 1:a 2:b", "Unsorted/welcome 1:c 2:d")
	input := Assignment{Name: "Pier", IDs: []string{moved}}
	plan, err := s.Assign("reader", input)
	if err != nil {
		t.Fatal(err)
	}
	input.Scope, input.Snapshot = "sender", plan.Choices[1].Snapshot
	done, err := s.Assign("reader", input)
	if err != nil {
		t.Fatal(err)
	}
	expect(t, s, "existing numbers win", "Pier/welcome 1:a 2:b 3:c 4:d")
	if _, err := s.Assign("reader", Assignment{Undo: done.Undo}); err != nil {
		t.Fatal(err)
	}
	expect(t, s, "undo restores both", "Pier/welcome 1:a 2:b", "Unsorted/welcome 1:c 2:d")

	// One email moves by hand. Its version goes with it and keeps its number.
	input.Scope, input.SelectedOnly = "", true
	if plan, err = s.Assign("reader", input); err != nil {
		t.Fatal(err)
	}
	edit(t, s, ProjectEdit{Name: "Quay"}, nil)
	input.Name = "Quay"
	if plan, err = s.Assign("reader", input); err != nil {
		t.Fatal(err)
	}
	input.Scope, input.Snapshot = "selected", plan.Choices[0].Snapshot
	if _, err = s.Assign("reader", input); err != nil {
		t.Fatal(err)
	}
	split := []string{"Pier/welcome 1:a 2:b", "Quay/welcome 2:d", "Unsorted/welcome 1:c"}
	expect(t, s, "a single email", split...)

	// Expiry forgets the assignment, but the history stays where it was put.
	s.now = func() time.Time { return at.Add(2 * time.Hour) }
	prune(t, s)
	prune(t, s)
	if c, err := s.Catalog(); err != nil || len(c.Assignments) != 0 {
		t.Fatal("assignment outlived its mail", err)
	}
	expect(t, s, "after expiry", split...)
	edit(t, s, ProjectEdit{Name: "Quay", Previous: []string{}, Remove: true}, nil)
	expect(t, s, "and leaves with the project", "Pier/welcome 1:a 2:b", "Unsorted/welcome 1:c 2:d")
}

func TestFixedProjectsAndRunsKeepTheirTemplates(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	capture(t, s, at.Add(-3*time.Minute), model.Message{Project: "Harbour", ProjectHeader: true, Template: "welcome", Layout: "a", From: "a@one.test"})
	capture(t, s, at.Add(-2*time.Minute), model.Message{Project: "Harbour", Run: "r1", Template: "welcome", Layout: "b", From: "a@one.test"})
	capture(t, s, at.Add(-time.Minute), model.Message{Project: strings.Repeat("x", 200), ProjectHeader: true, Template: "welcome", Layout: "b"})
	capture(t, s, at, model.Message{Template: strings.Repeat("x", 200), Layout: "c", From: "a@one.test"})
	edit(t, s, ProjectEdit{Name: "Pier", Senders: []string{"a@one.test"}}, nil)
	expect(t, s, "headers and runs win over rules", "Harbour/welcome 1:a 2:b", "Pier/? 1:c")
}

func TestHistoryOutlivesMail(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	first := designed(t, s, at.Add(-9*time.Minute), "welcome", "a", "a@one.test")
	designed(t, s, at.Add(-8*time.Minute), "welcome", "b", "a@one.test")
	act(t, s, "Unsorted", "trash", []string{first}, first)
	expect(t, s, "a cleared message still opens as a version", "Unsorted/welcome 1:a 2:b")
	copies := func() (n int) {
		s.db.View(func(tx *bolt.Tx) error { n = countPrefix(tx, versions, copyPrefix); return nil })
		return n
	}
	if copies() != 0 {
		t.Fatal("copied mail that is still in the inbox")
	}
	s.now = func() time.Time { return at.Add(2 * time.Hour) }
	prune(t, s)
	if mail, err := s.List(Query{Cleared: true}); err != nil || len(mail) != 0 || copies() != 2 {
		t.Fatal("wrong mail left after expiry", len(mail), copies(), err)
	}
	expect(t, s, "expired mail still opens", "Unsorted/welcome 1:a 2:b")
	if _, err := s.Detail(first, ""); !errors.Is(err, ErrMissing) {
		t.Fatal("history brought expired mail back to the inbox")
	}
	// A newer capture of the same design replaces the kept copy.
	at = at.Add(2 * time.Hour)
	designed(t, s, at, "welcome", "a", "a@one.test")
	if copies() != 1 {
		t.Fatal("kept two copies of one version", copies())
	}
	setting := `{"ids":["text:total"]}`
	id := templateID(t, s, "Unsorted", "welcome")
	putSetting(t, s, "ignored", id, setting, "", nil)

	s.now = func() time.Time { return at.Add(historyAge - time.Hour) }
	prune(t, s)
	expect(t, s, "only the older design has expired", "Unsorted/welcome 1:a")
	designed(t, s, s.now(), "welcome", "b", "a@one.test")
	expect(t, s, "an old design gets its number back", "Unsorted/welcome 1:a 2:b")
	if err := s.DeleteTemplate(id); err != nil {
		t.Fatal(err)
	}
	expect(t, s, "deleted")
	if err := s.DeleteTemplate(id); !errors.Is(err, ErrMissing) || copies() != 0 {
		t.Fatal("deleting left copies", copies(), err)
	}
	if l, err := s.Library(); err != nil || len(l.Items["ignored"]) != 0 {
		t.Fatal("deleting left ignored changes", err)
	}
	if mail, err := s.List(Query{}); err != nil || len(mail) != 1 {
		t.Fatal("deleting history removed mail", len(mail), err)
	}
}

func TestHistoryLimits(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	s.db.NoSync = true
	s.now = func() time.Time { return at.Add(-50 * time.Minute) }
	for i := range maxVersions + 2 {
		designed(t, s, at.Add(time.Duration(i-3000)*time.Second), "many", fmt.Sprintf("v%d", i+1), "a@one.test")
	}
	list, err := s.Templates()
	if err != nil || len(list) != 1 || list[0].Total != maxVersions || list[0].Versions[0].Number != 42 || list[0].Versions[maxVersions-1].Number != 3 {
		t.Fatalf("%+v %v", list, err)
	}
	for i := range maxSuggestions + 5 {
		capture(t, s, at.Add(time.Duration(i-2000)*time.Second), model.Message{Project: "Harbour", Run: fmt.Sprint(i), Layout: fmt.Sprintf("s%d", i), Subject: fmt.Sprint(i)})
	}
	if list, err = s.Templates(); err != nil || len(list) != maxSuggestions+1 || list[0].Name != "many" || list[1].Name != "34" || list[maxSuggestions].Name != "5" {
		t.Fatal("wrong suggestions", len(list), err)
	}
	for i := range maxTemplates {
		designed(t, s, at.Add(time.Duration(i-1000)*time.Second), fmt.Sprintf("t%03d", i), "x", "a@one.test")
	}
	if list, err = s.Templates(); err != nil || len(list) != maxTemplates || list[0].Name != "t000" {
		t.Fatal("wrong templates", len(list), err)
	}
	// Nothing may be left behind for templates that made room.
	s.db.View(func(tx *bolt.Tx) error {
		for prefix, want := range map[string]int{templatePrefix: maxTemplates, livePrefix: maxTemplates, copyPrefix: 0} {
			if n := countPrefix(tx, versions, prefix); n != want {
				t.Errorf("%d %s records, want %d", n, prefix, want)
			}
		}
		return nil
	})
}

func TestCopiesFitTheirSpace(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	for i, name := range []string{"old", "new"} {
		capture(t, s, at.Add(time.Duration(i-9)*time.Minute), model.Message{Template: name, Layout: name, From: "a@one.test", Source: strings.Repeat(name, 10_000)})
	}
	s.copyLimit = 40_000
	s.now = func() time.Time { return at.Add(2 * time.Hour) }
	prune(t, s)
	expect(t, s, "the version seen longest ago makes room", "Unsorted/new 1:new")
}

// Projects, names, removals and expiry can combine in any order. After every
// step the records must agree and no design may change its number.
func TestHistoryStaysConsistent(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	s.now = func() time.Time { return at }
	s.db.NoSync = true
	r := rand.New(rand.NewPCG(1, 2))
	pick := func(list ...string) string { return list[r.IntN(len(list))] }
	numbers := map[string]int{}
	check := func(step int, what string) {
		t.Helper()
		shown(t, s) // opens every version
		err := s.db.View(func(tx *bolt.Tx) error {
			h, err := s.openTemplates(tx)
			if err != nil {
				return err
			}
			newest := map[string]bool{}
			claims := map[string]bool{}
			for id := range h.shelf.Templates {
				item, err := h.load(id)
				if err != nil {
					return err
				}
				used := map[int]bool{}
				for _, v := range item.Versions {
					key := id + v.Layout
					if n := numbers[key]; used[v.Number] || v.Number > item.Last || n != 0 && n != v.Number || newest[v.Newest.ID] {
						return fmt.Errorf("version %d was %d, last %d", v.Number, n, item.Last)
					}
					numbers[key], used[v.Number], newest[v.Newest.ID] = v.Number, true, true
				}
				for _, claim := range item.claimed {
					owner, err := h.owner(claim)
					if err != nil || owner == "" && claim == h.nameClaim(item.Project, item.Name) {
						return fmt.Errorf("unclaimed name: %v", err)
					}
					// A shared design is claimed again with the next capture.
					if owner != "" {
						claims[claim] = true
					}
				}
			}
			if n := countPrefix(tx, versions, claimPrefix); n != len(claims) {
				return fmt.Errorf("%d claims, want %d", n, len(claims))
			}
			if n := countPrefix(tx, versions, livePrefix) + countPrefix(tx, versions, copyPrefix); n != len(newest) {
				return fmt.Errorf("%d captures kept, want %d", n, len(newest))
			}
			return nil
		})
		if err != nil {
			t.Fatalf("step %d, %s: %v", step, what, err)
		}
	}
	for step := range 500 {
		what := ""
		switch n := r.IntN(20); {
		case n < 11:
			what = "capture"
			designed(t, s, at.Add(-time.Duration(r.IntN(3000))*time.Second), pick("", "", "one", "two"), pick("a", "b", "c", "d", "e"), pick("a@one.test", "b@two.test", "c@three.test"))
		case n < 14:
			what = "project"
			name := pick("Pier", "Quay")
			c, err := s.Catalog()
			if err != nil {
				t.Fatal(err)
			}
			previous, exists := c.Projects[name]
			e := ProjectEdit{Name: name, Senders: []string{pick("a@one.test", "b@two.test")}, Previous: previous}
			if e.Remove = exists && r.IntN(3) == 0; e.Remove {
				e.Senders = []string{}
			}
			if _, _, err := s.EditProject(e); err != nil && !errors.Is(err, ErrInvalidProject) {
				t.Fatal(err)
			}
		case n < 16:
			mail, err := s.List(Query{})
			if err != nil || len(mail) == 0 {
				continue
			}
			what = "assign"
			in := Assignment{Name: pick("Pier", "Quay"), IDs: []string{mail[r.IntN(len(mail))].ID}, SelectedOnly: true}
			if plan, err := s.Assign("x", in); err == nil && len(plan.Choices[0].IDs) > 0 {
				in.Scope, in.Snapshot = "selected", plan.Choices[0].Snapshot
				done, err := s.Assign("x", in)
				if err == nil && r.IntN(2) == 0 {
					check(step, what)
					_, err = s.Assign("x", Assignment{Undo: done.Undo})
				}
				if err != nil {
					t.Fatal(err)
				}
			}
		case n < 19:
			list, err := s.Templates()
			if err != nil || len(list) == 0 {
				continue
			}
			item := list[r.IntN(len(list))]
			switch r.IntN(8) {
			case 0:
				what, err = "delete", s.DeleteTemplate(item.ID)
			case 1, 2, 3:
				what = "name"
				if _, _, err = s.NameTemplate(item.ID, pick("one", "two", "three")); errors.Is(err, ErrInvalidTemplate) {
					err = nil
				}
			default:
				what = "exclude"
				_, err = s.ExcludeVersion(item.ID, item.Versions[r.IntN(len(item.Versions))].Number, r.IntN(2) == 0)
			}
			if err != nil {
				t.Fatal(err)
			}
		default:
			what = "expiry"
			at = at.Add(time.Duration(r.IntN(1+int(historyAge/time.Hour)/4)) * time.Hour)
			prune(t, s)
		}
		check(step, what)
	}
}

func BenchmarkInsertWithFullHistory(b *testing.B) {
	for _, history := range []bool{false, true} {
		b.Run(fmt.Sprint("history=", history), func(b *testing.B) {
			s, err := Open(b.TempDir()+"/private", time.Hour)
			if err != nil {
				b.Fatal(err)
			}
			defer s.Close()
			at := time.Now().UTC()
			insert := func(i int, template, layout string) {
				m := &model.Message{ID: NewID(at.Add(time.Duration(i) * time.Microsecond)), CapturedAt: at, Template: template, Layout: layout, From: "a@one.test", Source: strings.Repeat("x", 20_000)}
				if err := s.Insert(m, "", 1, true); err != nil {
					b.Fatal(err)
				}
			}
			s.db.NoSync = true
			if history {
				for i := range maxTemplates {
					for v := range maxVersions {
						insert(i*maxVersions+v, fmt.Sprint("t", i), strings.Repeat("0", 60)+fmt.Sprint(v))
					}
				}
			}
			b.ResetTimer()
			for i := range b.N {
				layout := ""
				if history {
					layout = strings.Repeat("0", 60) + fmt.Sprint(i%maxVersions)
				}
				insert(10_000+i, fmt.Sprint("t", i%maxTemplates), layout)
			}
		})
	}
}

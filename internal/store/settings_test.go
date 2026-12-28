package store

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/gif"
	"image/png"
	"slices"
	"strings"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

func edit(t *testing.T, s *Store, e ProjectEdit, want error) (Projects, Settings) {
	t.Helper()
	if e.Senders == nil {
		e.Senders = []string{}
	}
	p, settings, err := s.EditProject(e)
	if !errors.Is(err, want) || want == nil && err != nil {
		t.Fatalf("edit %q got %v want %v", e.Name, err, want)
	}
	return p, settings
}

func capture(t *testing.T, s *Store, at time.Time, m model.Message) string {
	t.Helper()
	m.ID, m.CapturedAt = NewID(at), at
	if err := s.Insert(&m, "", 1, true); err != nil {
		t.Fatal(err)
	}
	return m.ID
}

func act(t *testing.T, s *Store, name, action string, ids []string, want ...string) {
	t.Helper()
	got, err := s.ProjectAction(name, action, ids)
	slices.Sort(want)
	if err != nil || !slices.Equal(got, want) {
		t.Fatalf("%s %s got %v want %v, err %v", action, name, got, want, err)
	}
}

func TestProjectRulePriority(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	set := func(name string, senders []string, p ProjectSettings) {
		edit(t, s, ProjectEdit{Name: name, Senders: senders, Settings: &p}, nil)
	}
	set("Sender", []string{"a@one.test"}, ProjectSettings{})
	set("Domain", nil, ProjectSettings{Domains: []string{" @ONE.test "}})
	set("Recipient", nil, ProjectSettings{Recipients: []string{"QA@example.test"}})
	set("Zed", nil, ProjectSettings{Keywords: []string{"invoice"}})
	set("Beta", nil, ProjectSettings{Keywords: []string{"unpaid", "Invoice"}})
	for _, test := range []struct {
		want string
		m    model.Message
	}{
		{"Header", model.Message{Project: "Header", ProjectHeader: true, From: "a@one.test"}},
		{"Unsorted", model.Message{Project: "Unsorted", ProjectHeader: true, From: "a@one.test"}},
		{"Private", model.Message{Project: "Private", Run: "r1", From: "a@one.test"}},
		{"Sender", model.Message{From: "A <A@One.Test>", RcptTo: []string{"qa@example.test"}, Subject: "invoice"}},
		{"Domain", model.Message{From: "b@one.test", RcptTo: []string{"qa@example.test"}, Subject: "invoice"}},
		{"Unsorted", model.Message{From: "b@sub.one.test"}},
		{"Recipient", model.Message{From: "b@two.test", RcptTo: []string{"x@example.test", "Qa@example.test"}, Subject: "invoice"}},
		{"Beta", model.Message{From: "b@two.test", Subject: "Your INVOICES"}},
		{"Beta", model.Message{From: "not an address", Subject: "invoice"}},
		{"Unsorted", model.Message{From: "b@two.test", Subject: "receipt"}},
	} {
		id := capture(t, s, at, test.m)
		m, err := s.Detail(id, "")
		if err != nil || m.Project != test.want {
			t.Errorf("%+v sorted into %q, want %q, err %v", test.m, m.Project, test.want, err)
		}
	}
	// A shared rule would make the destination depend on map order.
	edit(t, s, ProjectEdit{Name: "Copy", Senders: []string{}, Settings: &ProjectSettings{Domains: []string{"one.test"}}}, ErrInvalidProject)
	edit(t, s, ProjectEdit{Name: "Copy", Senders: []string{}, Settings: &ProjectSettings{Recipients: []string{"qa@example.test"}}}, ErrInvalidProject)
}

func TestAutomaticTagsStayOutOfCaptures(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	id := capture(t, s, at, model.Message{From: "a@one.test", Tags: []string{"own"}})
	settings := ProjectSettings{AutoTags: []string{" Staging ", "own"}}
	edit(t, s, ProjectEdit{Name: "One", Senders: []string{"a@one.test"}, Settings: &settings}, nil)
	matches, err := s.List(Query{Tags: []string{"staging"}})
	if err != nil || len(matches) != 1 || !slices.Equal(matches[0].Tags, []string{"own", "staging"}) {
		t.Fatal("automatic tag missing from summary", matches, err)
	}
	// A client sends back every tag it was shown.
	m, err := s.Tags(id, "", []string{"own", "staging", "new"}, true)
	if err != nil || !slices.Equal(m.Tags, []string{"own", "new", "staging"}) {
		t.Fatal(m.Tags, err)
	}
	if p, err := s.Next(); err != nil || !slices.Equal(p.Message.Tags, []string{"own", "new"}) || p.Revision != 2 {
		t.Fatal("automatic tag stored or uploaded", p, err)
	}
	edit(t, s, ProjectEdit{Name: "One", Senders: []string{}, Previous: []string{"a@one.test"}}, nil)
	if m, err = s.Detail(id, ""); err != nil || !slices.Equal(m.Tags, []string{"own", "new"}) || m.Project != "Unsorted" {
		t.Fatal("automatic tag outlived its rule", m, err)
	}
}

func encoded(t *testing.T, side int, encode func(*bytes.Buffer, image.Image) error) string {
	t.Helper()
	var b bytes.Buffer
	if err := encode(&b, image.NewGray(image.Rect(0, 0, side, side))); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(b.Bytes())
}

func TestSettingsStaleWritesAndOldClients(t *testing.T) {
	s := editStore(t, time.Now().UTC())
	asPNG := func(b *bytes.Buffer, m image.Image) error { return png.Encode(b, m) }
	logo := encoded(t, 8, asPNG)
	first := ProjectSettings{DisplayName: " Harbour bookings ", Logo: logo, Color: "#12abEF", Icon: "ferry.fill", Domains: []string{}}
	edit(t, s, ProjectEdit{Name: "Harbour", Settings: &first}, nil)
	c, err := s.Catalog()
	saved := c.Settings["Harbour"]
	if err != nil || saved.DisplayName != "Harbour bookings" || saved.Logo != logo {
		t.Fatal(saved, err)
	}
	if b, _ := json.Marshal(saved); strings.Contains(string(b), "domains") || strings.Contains(string(b), "smtpPort") {
		t.Fatal("empty settings in response", string(b))
	}

	next := saved
	next.Archived = true
	edit(t, s, ProjectEdit{Name: "Harbour", Previous: []string{}, Settings: &next}, ErrProjectChanged)
	stale := saved
	stale.DisplayName = "Old"
	edit(t, s, ProjectEdit{Name: "Harbour", Previous: []string{}, Settings: &next, PreviousSettings: &stale}, ErrProjectChanged)
	stale = saved
	stale.Keywords = []string{} // Clients may send an empty list for a missing one.
	_, all := edit(t, s, ProjectEdit{Name: "Harbour", Previous: []string{}, Settings: &next, PreviousSettings: &stale}, nil)
	if !all["Harbour"].Archived || all["Harbour"].Logo != logo {
		t.Fatal(all)
	}

	// An older client only knows about senders.
	_, all = edit(t, s, ProjectEdit{Name: "Harbour", Senders: []string{"a@one.test"}, Previous: []string{}}, nil)
	if !all["Harbour"].same(next) {
		t.Fatal("sender edit erased settings", all)
	}
	// Another project's edit must not drop this logo.
	edit(t, s, ProjectEdit{Name: "Other", Settings: &ProjectSettings{Environment: "staging"}}, nil)
	if c, _ = s.Catalog(); !c.Settings["Harbour"].same(next) {
		t.Fatal("other edit changed settings")
	}
	edit(t, s, ProjectEdit{Name: "Harbour", Previous: []string{"a@one.test"}, Remove: true, PreviousSettings: &saved}, ErrProjectChanged)
	_, all = edit(t, s, ProjectEdit{Name: "Harbour", Previous: []string{"a@one.test"}, Remove: true, PreviousSettings: &next}, nil)
	if _, found := all["Harbour"]; found {
		t.Fatal("removed project kept its settings")
	}

	asGIF := func(b *bytes.Buffer, m image.Image) error { return gif.Encode(b, m, nil) }
	for _, bad := range []ProjectSettings{
		{Logo: encoded(t, 8, asGIF)}, {Logo: encoded(t, maxLogoSide+1, asPNG)}, {Logo: "not base64"},
		{Logo: base64.StdEncoding.EncodeToString(make([]byte, maxLogoBytes+1))},
		{Color: "red"}, {Icon: "../icon"}, {DisplayName: "a\nb"}, {DisplayName: strings.Repeat("x", 129)},
		{Domains: []string{"one test"}}, {Domains: []string{"a@one.test"}}, {Recipients: []string{"one.test"}},
		{Keywords: []string{strings.Repeat("x", 129)}}, {AutoTags: []string{strings.Repeat("x", 65)}},
		{ExpectedSender: "nobody"}, {ExpectedLinkHost: "https://one.test"},
		{RetentionHours: -1}, {RetentionHours: 2}, {SMTPPort: 80}, {SMTPPort: 65536},
	} {
		edit(t, s, ProjectEdit{Name: "Bad", Settings: &bad}, ErrInvalidProject)
	}
	many := make([]string, maxRules+1)
	for i := range many {
		many[i] = fmt.Sprintf("d%d.test", i)
	}
	edit(t, s, ProjectEdit{Name: "Bad", Settings: &ProjectSettings{Domains: many}}, ErrInvalidProject)
	edit(t, s, ProjectEdit{Name: "Port", Settings: &ProjectSettings{SMTPPort: 2525}}, nil)
	edit(t, s, ProjectEdit{Name: "Bad", Settings: &ProjectSettings{SMTPPort: 2525}}, ErrInvalidProject)
}

func TestProjectActions(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	edit(t, s, ProjectEdit{Name: "One", Senders: []string{"a@one.test"}}, nil)
	a := capture(t, s, at.Add(-3*time.Minute), model.Message{From: "a@one.test"})
	b := capture(t, s, at.Add(-2*time.Minute), model.Message{From: "a@one.test"})
	other := capture(t, s, at.Add(-time.Minute), model.Message{From: "b@two.test"})
	missing := NewID(at)

	act(t, s, "One", "save", []string{a, a}, a)
	act(t, s, "One", "preview", nil, b)
	act(t, s, "One", "list", nil, a, b)
	// One stray message rejects the whole clear.
	if _, err := s.ProjectAction("One", "trash", []string{b, other}); !errors.Is(err, ErrStaleAction) {
		t.Fatal("cleared mail from another project", err)
	}
	act(t, s, "One", "preview", nil, b)
	act(t, s, "One", "trash", []string{a, b, missing}, b)
	act(t, s, "One", "trash", []string{b}, b)
	if c, _ := s.Catalog(); !slices.Equal(c.Saved, []string{a}) || !slices.Equal(c.Trashed, []string{b}) {
		t.Fatal(c)
	}
	act(t, s, "One", "list", nil, a)
	if list, _ := s.List(Query{}); len(list) != 2 {
		t.Fatal("cleared mail listed")
	}
	if list, _ := s.List(Query{Cleared: true}); len(list) != 3 {
		t.Fatal("private run lost its capture")
	}
	if _, err := s.ProjectAction("One", "save", []string{b}); !errors.Is(err, ErrStaleAction) {
		t.Fatal("saved a cleared message", err)
	}
	// Restore works after the rule that sorted the message has gone.
	edit(t, s, ProjectEdit{Name: "One", Previous: []string{"a@one.test"}, Remove: true}, nil)
	act(t, s, "One", "restore", []string{b}, b)
	act(t, s, "Unsorted", "unsave", []string{a}, a)
	act(t, s, "Unsorted", "preview", nil, a, b, other)
	for _, bad := range [][2]string{{"", "trash"}, {"One", "delete"}} {
		if _, err := s.ProjectAction(bad[0], bad[1], nil); !errors.Is(err, ErrInvalidAction) {
			t.Fatal(bad, err)
		}
	}
	s.now = func() time.Time { return at.Add(time.Hour) }
	act(t, s, "Unsorted", "trash", []string{a, b})
}

func TestProjectActionsFailClosedOnOverflow(t *testing.T) {
	at := time.Now().UTC()
	s := editStore(t, at)
	ids := make([]string, MaxActionIDs+1)
	err := s.db.Update(func(tx *bolt.Tx) error {
		for i := range ids {
			when := at.Add(-time.Duration(i) * time.Millisecond)
			ids[i] = NewID(when)
			if err := s.write(tx, record{Message: &model.Message{ID: ids[i], CapturedAt: when}}, false); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, action := range []string{"preview", "list", "trash", "save"} {
		if got, err := s.ProjectAction("Unsorted", action, ids); !errors.Is(err, ErrTooMany) || got != nil {
			t.Fatal(action, len(got), err)
		}
	}
	if got, err := s.ProjectAction("Unsorted", "trash", ids[:MaxActionIDs]); err != nil || len(got) != MaxActionIDs {
		t.Fatal(len(got), err)
	}
	if _, err := s.ProjectAction("Unsorted", "trash", ids[MaxActionIDs:]); !errors.Is(err, ErrTooMany) {
		t.Fatal("cleared more than status can report", err)
	}
	act(t, s, "Unsorted", "preview", nil, ids[MaxActionIDs])
}

func retentionStore(t *testing.T, at time.Time) *Store {
	t.Helper()
	s := editStore(t, at)
	s.retention = 24 * time.Hour
	edit(t, s, ProjectEdit{Name: "Short", Senders: []string{"a@one.test"}, Settings: &ProjectSettings{RetentionHours: 1}}, nil)
	return s
}

func TestProjectRetention(t *testing.T) {
	at := time.Now().UTC()
	s := retentionStore(t, at)
	old := capture(t, s, at.Add(-2*time.Hour), model.Message{From: "a@one.test"})
	example := capture(t, s, at.Add(-2*time.Hour), model.Message{From: "a@one.test"})
	recent := capture(t, s, at.Add(-time.Minute), model.Message{From: "a@one.test"})
	other := capture(t, s, at.Add(-2*time.Hour), model.Message{From: "b@two.test"})
	act(t, s, "Short", "save", []string{example}, example)
	prune := func() Catalog {
		t.Helper()
		if err := s.Prune(); err != nil {
			t.Fatal(err)
		}
		c, err := s.Catalog()
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	if c := prune(); !slices.Equal(c.Trashed, []string{old}) {
		t.Fatal(c)
	}
	act(t, s, "Short", "list", nil, example, recent)
	act(t, s, "Unsorted", "list", nil, other)
	// A restored message must survive the next cleanup.
	act(t, s, "Short", "restore", []string{old}, old)
	if c := prune(); len(c.Trashed) != 0 {
		t.Fatal("cleanup undid a restore", c)
	}
	act(t, s, "Short", "trash", []string{old}, old)
	// Saving never extends the service's own retention.
	s.now = func() time.Time { return at.Add(22 * time.Hour) }
	if c, _ := s.Catalog(); len(c.Saved) != 0 || len(c.Trashed) != 0 {
		t.Fatal("status lists expired mail", c)
	}
	if c := prune(); !slices.Equal(c.Trashed, []string{recent}) {
		t.Fatal(c)
	}
	if _, err := s.Detail(example, ""); !errors.Is(err, ErrMissing) {
		t.Fatal("saved mail outlived the service retention")
	}
	// The service restarted with a shorter window than the saved value.
	s.retention = 30 * time.Minute
	c, _ := s.Catalog()
	previous := c.Settings["Short"]
	next := previous
	next.DisplayName = "Renamed"
	edit(t, s, ProjectEdit{Name: "Short", Senders: []string{"a@one.test"}, Previous: []string{"a@one.test"}, Settings: &next, PreviousSettings: &previous}, nil)
}

func pollMarks(t *testing.T, s *Store, device string, receipts map[string]string, want ...string) []MarkEdit {
	t.Helper()
	got, err := s.MarkEdits(device, receipts)
	states := []string{}
	for _, e := range got {
		states = append(states, e.State)
	}
	if err != nil || !slices.Equal(states, want) && len(states)+len(want) > 0 {
		t.Fatalf("%s got %v want %v, err %v", device, states, want, err)
	}
	return got
}

func TestClearReachesOfflineWorkstation(t *testing.T) {
	at := time.Now().UTC()
	relay, listener := editStore(t, at), editStore(t, at)
	listener.retention = 24 * time.Hour
	id := capture(t, listener, at, model.Message{From: "a@one.test"})
	p, err := listener.Next()
	if err != nil {
		t.Fatal(err)
	}
	if err := relay.Receive(p.Message, "sender", 1, "old"); err != nil {
		t.Fatal(err)
	}
	act(t, relay, "Unsorted", "trash", []string{id}, id)
	stale := pollMarks(t, relay, "old", nil, cleared)
	act(t, relay, "Unsorted", "restore", []string{id}, id)
	pollMarks(t, relay, "old", map[string]string{id: stale[0].Version}, kept)
	act(t, relay, "Unsorted", "trash", []string{id}, id)

	// The workstation pairs again and uploads a newer label revision. The
	// capture stays cleared and the change follows the new grant.
	if err := relay.Receive(p.Message, "sender", 2, "new"); err != nil {
		t.Fatal(err)
	}
	if list, _ := relay.List(Query{}); len(list) != 0 {
		t.Fatal("upload brought back cleared mail")
	}
	pollMarks(t, relay, "old", nil)

	// It then sleeps until after the relay has expired the capture.
	relay.now = func() time.Time { return at.Add(2 * time.Hour) }
	if err := relay.Prune(); err != nil {
		t.Fatal(err)
	}
	receipts, err := listener.ApplyMarks(pollMarks(t, relay, "new", nil, cleared))
	if err != nil {
		t.Fatal(err)
	}
	if list, _ := listener.List(Query{}); len(list) != 0 {
		t.Fatal("workstation still lists cleared mail")
	}
	pollMarks(t, relay, "new", receipts)

	receipts, err = listener.ApplyMarks([]MarkEdit{{id, "future", "v1"}, {NewID(at), cleared, "v2"}})
	if err != nil || len(receipts) != 1 {
		t.Fatal("unknown state acknowledged, or missing capture not", receipts, err)
	}

	// An undelivered change is not kept forever.
	relay.now = func() time.Time { return at }
	m := &model.Message{ID: NewID(at), CapturedAt: at}
	if err := relay.Receive(m, "sender", 1, "lost"); err != nil {
		t.Fatal(err)
	}
	act(t, relay, "Unsorted", "trash", []string{m.ID}, m.ID)
	pollMarks(t, relay, "lost", nil, cleared)
	relay.now = func() time.Time { return at.Add(time.Hour + markGrace) }
	if err := relay.Prune(); err != nil {
		t.Fatal(err)
	}
	pollMarks(t, relay, "lost", nil)
}

func TestLocalClearIsNeverUploaded(t *testing.T) {
	at := time.Now().UTC()
	s := retentionStore(t, at)
	first := capture(t, s, at.Add(-3*time.Hour), model.Message{})
	old := capture(t, s, at.Add(-2*time.Hour), model.Message{From: "a@one.test"})
	act(t, s, "Unsorted", "trash", []string{first}, first)
	if err := s.Prune(); err != nil {
		t.Fatal(err)
	}
	// The relay decides about aged mail. Only a deliberate clear holds it back.
	if p, err := s.Next(); err != nil || p.Message.ID != old || s.Pending() != 1 {
		t.Fatal(p, s.Pending(), err)
	}
	if err := s.QueueAll("pairing"); err != nil || s.Pending() != 1 {
		t.Fatal("pairing queued cleared mail", err)
	}
	act(t, s, "Unsorted", "restore", []string{first}, first)
	if p, err := s.Next(); err != nil || p.Message.ID != first || s.Pending() != 2 {
		t.Fatal("restored mail not queued", err)
	}
	act(t, s, "Unsorted", "trash", []string{first}, first)
	s.now = func() time.Time { return at.Add(24 * time.Hour) }
	if err := s.Prune(); err != nil || s.ExpiredUploads() != 1 {
		t.Fatal("cleared mail counted as a lost upload", s.ExpiredUploads(), err)
	}
}

func TestOldUploadArrivesAged(t *testing.T) {
	at := time.Now().UTC()
	s := retentionStore(t, at)
	when := at.Add(-2 * time.Hour)
	m := &model.Message{ID: NewID(when), CapturedAt: when, From: "a@one.test"}
	if err := s.Receive(m, "sender", 1, "device"); err != nil {
		t.Fatal(err)
	}
	if list, _ := s.List(Query{}); len(list) != 0 {
		t.Fatal("expired project mail appeared on reconnect")
	}
	edits := pollMarks(t, s, "device", nil, aged)
	pollMarks(t, s, "device", map[string]string{m.ID: edits[0].Version})

	// Summaries written before this field existed still find the uploader.
	err := s.db.Update(func(tx *bolt.Tx) error { return s.put(tx, summaries, m.ID, m) })
	if err != nil {
		t.Fatal(err)
	}
	act(t, s, "Short", "restore", []string{m.ID}, m.ID)
	pollMarks(t, s, "device", nil, kept)
}

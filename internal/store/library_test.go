package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func putSetting(t *testing.T, s *Store, kind, key, value, previous string, want error) string {
	t.Helper()
	revision, _, err := s.EditLibrary(kind, key, json.RawMessage(value), json.RawMessage(previous))
	if !errors.Is(err, want) || want == nil && err != nil {
		t.Fatalf("edit %s %q got %v want %v", kind, key, err, want)
	}
	return revision
}

func TestLibraryRevisionsAndConflicts(t *testing.T) {
	s := editStore(t, time.Now())
	if r, err := s.LibraryRevision(); err != nil || r != "" {
		t.Fatal("a new service has a revision", r, err)
	}
	first := putSetting(t, s, "ignored", "t1", `{"ids":["text:total"]}`, `null`, nil)
	// Two readers opened the same value. Only the first may save.
	putSetting(t, s, "ignored", "t1", `{"ids":["a"]}`, ``, ErrSettingChanged)
	putSetting(t, s, "ignored", "t1", `null`, `{"ids":["other"]}`, ErrSettingChanged)
	if r, _ := s.LibraryRevision(); r != first {
		t.Fatal("a rejected edit changed the revision")
	}
	// Clients space and escape JSON in their own way.
	second := putSetting(t, s, "ignored", "t1", `{"ids":["text:total","a<b"]}`, "{ \"ids\" : [\"text\\u003atotal\"] }", nil)
	if second == first || second == "" {
		t.Fatal("revision did not change")
	}
	putSetting(t, s, "ignored", "missing", `null`, `null`, nil)
	if r, _ := s.LibraryRevision(); r != second {
		t.Fatal("deleting nothing changed the revision")
	}
	putSetting(t, s, "ignored", "t1", `null`, `{"ids":["text:total","a<b"]}`, nil)
	putSetting(t, s, "ignored", "t1", `{"ids":["b"]}`, `{"ids":["text:total","a<b"]}`, ErrSettingChanged)
	all, err := s.Library()
	if err != nil || all.Revision == second || len(all.Items) != 3 || len(all.Items["ignored"]) != 0 {
		t.Fatalf("%+v %v", all, err)
	}
}

func TestLibraryShapesAndLimits(t *testing.T) {
	s := editStore(t, time.Now())
	s.db.NoSync = true
	step := `{"title":"Receipt","template":"receipt","times":1,"within":30}`
	good := `{"name":"Quote to acceptance","project":"quotecloud","order":0,"steps":[` + step + `]}`
	putSetting(t, s, "journeys", "j-1", good, "", nil)
	putSetting(t, s, "environments", "colors", `{"Production":"#cc2f2a"}`, "", nil)
	putSetting(t, s, "environments", "Größe/1\nMac \U0001F4BB", `{"environment":"Staging"}`, "", nil)
	for _, bad := range []struct{ kind, key, value string }{
		{"journeys", "a/b", good},
		{"journeys", "j2", strings.Replace(good, `"order":0,`, "", 1)},
		{"journeys", "j2", strings.Replace(good, `"order"`, `"Order"`, 1)},
		{"journeys", "j2", strings.Replace(good, `"order":0`, `"order":0,"color":"red"`, 1)},
		{"journeys", "j2", strings.Replace(good, `"times":1`, `"times":-1`, 1)},
		{"journeys", "j2", strings.Replace(good, `"within":30`, `"within":"30"`, 1)},
		{"journeys", "j2", strings.Replace(good, step, "", 1)},
		{"journeys", "j2", strings.Replace(good, step, strings.Repeat(step+",", 100)+step, 1)},
		{"ignored", "t1", `{"ids":null}`},
		{"ignored", "t1", `{}`},
		{"ignored", "t1", `{"ids":["a","a"]}`},
		{"ignored", "t1", `["a"]`},
		{"ignored", "t1", `{"ids":["` + strings.Repeat("x", 513) + `"]}`},
		{"environments", "colors", `{"Production":"red"}`},
		{"environments", "colors", `{"environment":null}`},
		{"environments", "one line", `{"environment":"Staging"}`},
		{"environments", "a\nb\nc", `{"environment":"Staging"}`},
		{"environments", "a\nb", `{"environment":""}`},
		{"environments", "a\n\xff", `{"environment":"Staging"}`},
		{"environments", "a\n" + strings.Repeat("b", 512), `{"environment":"Staging"}`},
	} {
		putSetting(t, s, bad.kind, bad.key, bad.value, "", ErrInvalidSetting)
	}
	putSetting(t, s, "colors", "x", `{}`, "", ErrMissing)

	ids := make([]string, 70)
	for i := range ids {
		ids[i] = fmt.Sprintf("%03d%s", i, strings.Repeat("x", 500))
	}
	large, _ := json.Marshal(map[string]any{"ids": ids})
	putSetting(t, s, "ignored", "big", string(large), "", ErrInvalidSetting)
	for i := range maxSettings {
		putSetting(t, s, "ignored", fmt.Sprint(i), `{"ids":["a"]}`, "", nil)
	}
	putSetting(t, s, "ignored", "extra", `{"ids":["a"]}`, "", ErrInvalidSetting)
	putSetting(t, s, "ignored", "7", `{"ids":["b"]}`, `{"ids":["a"]}`, nil) // An edit still fits.
	putSetting(t, s, "environments", "a\nb", `{"environment":"Staging"}`, "", nil)
}

func TestHistoryAndSettingsStayEncrypted(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "private")
	s, err := Open(dir, time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	putSetting(t, s, "environments", "private-project\nprivate-machine", `{"environment":"private-stage"}`, "", nil)
	at := time.Now().UTC()
	designed(t, s, at, "private-template", "private-layout", "a@private-sender.test")
	s.now = func() time.Time { return at.Add(2 * time.Hour) }
	if err := s.Prune(); err != nil {
		t.Fatal(err)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "inbox.db"))
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(raw, []byte("private-")) {
		t.Fatal("history or settings are readable in the database")
	}
}

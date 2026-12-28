package server

import (
	"errors"
	"fmt"
	"net/url"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func TestLibraryRoutes(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	reader, up := relay.pair(t, "reader"), relay.pair(t, "uploader")
	revision := func() string {
		var status struct{ LibraryRevision *string }
		relay.request(t, "GET", "status", reader.Token, nil, 200, &status)
		if status.LibraryRevision == nil {
			t.Fatal("status has no library revision")
		}
		return *status.LibraryRevision
	}
	if revision() != "" {
		t.Fatal("unexpected revision")
	}
	path := func(kind, key string) string { return "library/" + kind + "/" + url.PathEscape(key) }
	staging := object{"environment": "Staging"}
	keys := []string{"Harbour\nLinux 01", "a/b\n../c", "50%2F\nx?y#z", "Größe\nMac \U0001F4BB"}
	var saved struct{ Revision string }
	for _, key := range keys {
		relay.request(t, "PUT", path("environments", key), reader.Token, object{"value": staging}, 200, &saved)
	}
	relay.request(t, "PUT", path("environments", "colors"), relay.owner, object{"value": object{"Production": "#cc2f2a"}, "previous": nil}, 200, &saved)
	if saved.Revision == "" || revision() != saved.Revision {
		t.Fatal("status does not follow the library")
	}
	var library struct {
		Revision string
		Items    map[string]map[string]map[string]any
	}
	relay.request(t, "GET", "library", reader.Token, nil, 200, &library)
	for _, key := range keys {
		if library.Items["environments"][key]["environment"] != "Staging" {
			t.Errorf("key %q did not survive the URL", key)
		}
	}
	if library.Revision != saved.Revision || len(library.Items["environments"]) != len(keys)+1 || library.Items["journeys"] == nil || library.Items["ignored"] == nil {
		t.Fatalf("%+v", library)
	}

	first := path("environments", keys[0])
	relay.request(t, "PUT", first, reader.Token, object{"value": object{"environment": "Production"}}, 409, nil)
	relay.request(t, "PUT", first, reader.Token, object{"previous": staging}, 400, nil) // no value
	relay.request(t, "PUT", first, reader.Token, object{"value": object{"environment": 1}, "previous": staging}, 400, nil)
	relay.request(t, "PUT", first, reader.Token, object{"value": staging, "extra": 1}, 400, nil)
	relay.request(t, "PUT", first+"%FF", reader.Token, object{"value": staging}, 400, nil)
	relay.request(t, "PUT", "library/other/key", reader.Token, object{"value": staging}, 404, nil)
	relay.request(t, "PUT", path("ignored", "t1"), reader.Token, object{"value": object{"ids": []string{strings.Repeat("x", 200<<10)}}}, 400, nil)
	relay.request(t, "PUT", first, up.Token, object{"value": staging}, 403, nil)
	relay.request(t, "GET", "library", up.Token, nil, 403, nil)
	relay.request(t, "GET", "library", "", nil, 401, nil)
	if revision() != saved.Revision {
		t.Fatal("a rejected edit changed the revision")
	}
	relay.request(t, "PUT", first, reader.Token, object{"value": nil, "previous": staging}, 200, nil)
	relay.request(t, "PUT", first, reader.Token, object{"value": nil, "previous": staging}, 409, nil)
}

func TestTemplateRoutes(t *testing.T) {
	host := start(t, Config{Name: "Mac"})
	reader := host.pair(t, "reader")
	insert := func(template, layout string) *model.Message {
		at := time.Now().UTC()
		m := &model.Message{ID: store.NewID(at), CapturedAt: at, Template: template, Layout: layout, Project: "Harbour", ProjectHeader: true, From: "a@one.test", Subject: "Your quote", HTML: "<b>" + layout + "</b>"}
		if err := host.db.Insert(m, "", 1, false); err != nil {
			t.Fatal(err)
		}
		return m
	}
	insert("quote-ready", "a")
	insert("quote-ready", "b")
	insert("", "c")
	var page struct{ Templates []model.Template }
	host.request(t, "GET", "templates", reader.Token, nil, 200, &page)
	if len(page.Templates) != 2 || page.Templates[0].Total != 2 || !page.Templates[1].Suggested || page.Templates[1].Name != "Your quote" {
		t.Fatalf("%+v", page.Templates)
	}
	quote, guess := page.Templates[0], page.Templates[1]
	var reply struct {
		Template model.Template
		Merged   bool
	}
	host.request(t, "PUT", "templates/"+quote.ID, reader.Token, object{"exclude": 1}, 200, &reply)
	if reply.Template.Total != 1 || !reply.Template.Versions[1].Excluded {
		t.Fatalf("%+v", reply)
	}
	host.request(t, "PUT", "templates/"+quote.ID, reader.Token, object{"include": 1}, 200, nil)
	for _, bad := range []object{{}, {"name": "x", "include": 1}, {"name": " "}, {"other": 1}, {"name": "renamed"}} {
		host.request(t, "PUT", "templates/"+quote.ID, reader.Token, bad, 400, nil)
	}
	host.request(t, "PUT", "templates/"+quote.ID, reader.Token, object{"exclude": 7}, 404, nil)
	host.request(t, "PUT", "templates/"+guess.ID, reader.Token, object{"name": "quote-ready"}, 200, &reply)
	if !reply.Merged || reply.Template.ID != quote.ID || reply.Template.Total != 3 {
		t.Fatalf("%+v", reply)
	}
	var m model.Message
	version := fmt.Sprintf("templates/%s/versions/3", quote.ID)
	host.request(t, "GET", version, reader.Token, nil, 200, &m)
	if m.ID != reply.Template.Versions[0].MessageID || m.HTML != "<b>c</b>" || m.Project != "Harbour" {
		t.Fatalf("%+v", m)
	}
	host.request(t, "GET", "templates/"+quote.ID+"/versions/9", reader.Token, nil, 404, nil)
	host.request(t, "GET", "templates/"+quote.ID+"/versions/x", reader.Token, nil, 400, nil)
	host.request(t, "GET", "templates/"+guess.ID+"/versions/1", reader.Token, nil, 404, nil)
	if _, err := host.templateVersion(quote.ID, 0); !errors.Is(err, store.ErrMissing) {
		t.Fatal(err)
	}

	var run struct{ ID, Token string }
	host.request(t, "POST", "runs", "", object{"project": "Harbour", "name": "a"}, 201, &run)
	host.request(t, "GET", "templates", run.Token, nil, 403, nil)
	host.request(t, "GET", version, run.Token, nil, 403, nil)
	host.stop()
	host = start(t, host.cfg)
	host.request(t, "GET", version, reader.Token, nil, 200, nil)
	host.request(t, "DELETE", "templates/"+quote.ID, reader.Token, nil, 200, nil)
	host.request(t, "DELETE", "templates/"+quote.ID, reader.Token, nil, 404, nil)
	host.request(t, "GET", "templates", reader.Token, nil, 200, &page)
	if len(page.Templates) != 0 || len(host.messages(t, reader.Token)) != 3 {
		t.Fatal("deleting history changed the inbox")
	}
}

package server

import (
	"fmt"
	"net/smtp"
	"slices"
	"testing"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func projectMail(t *testing.T, addr, headers string) {
	t.Helper()
	data := []byte(headers + "To: dev@example.test\r\nSubject: test\r\n\r\nOriginal body\r\n")
	if err := smtp.SendMail(addr, nil, "bounce@example.test", []string{"dev@example.test"}, data); err != nil {
		t.Fatal(err)
	}
}

func TestProjectRules(t *testing.T) {
	host := start(t, Config{Name: "Mac"})
	reader := host.pair(t, "reader")
	const from = "From: Studio <Hello+Sales@Example.Test>\r\n"
	const address = "hello+sales@example.test"
	projectMail(t, host.SMTPAddress(), from)
	first := host.messages(t, reader.Token)[0]
	if first.ProjectSender != address || first.Project != "Unsorted" {
		t.Fatal("missing sender suggestion")
	}
	var before, after model.Message
	host.request(t, "GET", "messages/"+first.ID, reader.Token, nil, 200, &before)
	var result struct{ Projects store.Projects }
	edit := store.ProjectEdit{Name: " Harbour ", Senders: []string{" Hello+Sales@example.test ", address}}
	host.request(t, "PUT", "projects", reader.Token, edit, 200, &result)
	if !slices.Equal(result.Projects["Harbour"], []string{address}) {
		t.Fatal(result.Projects)
	}
	host.request(t, "PUT", "projects", reader.Token, edit, 409, nil)
	host.request(t, "PUT", "projects", reader.Token, store.ProjectEdit{Name: "Other", Senders: []string{address}}, 400, nil)
	for _, invalid := range []object{
		{"name": "Unsorted", "senders": []string{}}, {"name": " ", "senders": []string{}},
		{"name": "missing"}, {"name": "invalid", "senders": []string{"not an address"}},
	} {
		host.request(t, "PUT", "projects", reader.Token, invalid, 400, nil)
	}
	host.request(t, "PUT", "projects", reader.Token, store.ProjectEdit{Name: "Empty", Senders: []string{}}, 200, nil)
	host.stop()
	host = start(t, host.cfg)
	result.Projects = nil
	host.request(t, "GET", "status?projects=1", reader.Token, nil, 200, &result)
	if result.Projects["Empty"] == nil || len(result.Projects) != 2 {
		t.Fatal(result.Projects)
	}
	host.request(t, "GET", "messages/"+first.ID, reader.Token, nil, 200, &after)
	if after.Project != "Harbour" || after.Source != before.Source {
		t.Fatal("retained message changed")
	}
	host.request(t, "PATCH", "messages/"+first.ID, reader.Token, object{"tags": []string{"done"}}, 200, &after)
	if after.Project != "Harbour" {
		t.Fatal("tag update lost project")
	}
	projectMail(t, host.SMTPAddress(), from)
	projectMail(t, host.SMTPAddress(), "From: hello@example.test\r\n")
	projectMail(t, host.SMTPAddress(), from+"X-Mailcatcher-Project: Explicit\r\n")
	projectMail(t, host.SMTPAddress(), from+"X-Mailcatcher-Project: Unsorted\r\n")
	var run struct {
		Token, SMTPHost string
		SMTPPort        int
	}
	host.request(t, "POST", "runs", "", object{"project": "Private", "name": "test"}, 201, &run)
	host.request(t, "PUT", "projects", run.Token, edit, 403, nil)
	host.request(t, "GET", "status?projects=1", run.Token, nil, 403, nil)
	projectMail(t, fmt.Sprintf("%s:%d", run.SMTPHost, run.SMTPPort), from)
	messages := host.messages(t, reader.Token)
	for i, want := range []string{"Private", "Unsorted", "Explicit", "Unsorted", "Harbour", "Harbour"} {
		if messages[i].Project != want {
			t.Fatalf("row %d got %q want %q", i, messages[i].Project, want)
		}
	}
	var page struct{ Messages []model.Message }
	host.request(t, "GET", "messages?project=Harbour&limit=2", reader.Token, nil, 200, &page)
	if len(page.Messages) != 2 || page.Messages[1].ID != first.ID {
		t.Fatal("filtered after limit")
	}
	edit.Previous = []string{address}
	edit.Senders = []string{}
	host.request(t, "PUT", "projects", reader.Token, edit, 200, nil)
	host.request(t, "GET", "messages/"+first.ID, reader.Token, nil, 200, &after)
	if after.Project != "Unsorted" || !slices.Equal(after.Tags, []string{"done"}) {
		t.Fatal("edit persisted over original")
	}
	edit.Previous, edit.Remove = []string{}, true
	result.Projects = nil
	host.request(t, "PUT", "projects", reader.Token, edit, 200, &result)
	if _, ok := result.Projects["Harbour"]; ok {
		t.Fatal("project survived removal")
	}
}

func TestRelayProjects(t *testing.T) {
	relay := start(t, Config{Name: "Fleet", Relay: true})
	reader, other := relay.pair(t, "reader"), relay.pair(t, "reader")
	workstation := start(t, Config{Name: "Workstation"})
	edit := store.ProjectEdit{Name: "Fleet inbox", Senders: []string{"bounce@example.test"}}
	relay.request(t, "PUT", "projects", relay.pair(t, "uploader").Token, edit, 403, nil)
	relay.request(t, "PUT", "projects", reader.Token, edit, 200, nil)
	edit.Name = "Standalone inbox"
	workstation.request(t, "PUT", "projects", workstation.owner, edit, 200, nil)
	projectMail(t, workstation.SMTPAddress(), "")
	if workstation.messages(t, workstation.owner)[0].Project != edit.Name {
		t.Fatal("missing envelope fallback")
	}
	var p challenge
	workstation.request(t, "POST", "listener/pair", workstation.owner, object{"url": relay.url}, 200, &p)
	relay.request(t, "POST", "pair/"+p.ID+"/approve", reader.Token, object{}, 200, nil)
	eventually(t, func() bool { return len(relay.messages(t, other.Token)) == 1 })
	if relay.messages(t, other.Token)[0].Project != "Fleet inbox" {
		t.Fatal("local rule overwrote fleet rule")
	}
}

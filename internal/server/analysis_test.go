package server

import (
	"fmt"
	"net/smtp"
	"strings"
	"testing"

	"mailcatcher/internal/model"
)

func sendTotal(t *testing.T, addr, total string) {
	t.Helper()
	data := strings.Join([]string{"From: Quotes <quotes@example.test>", "To: Priya <priya@example.test>", "Date: Tue, 1 Dec 2026 02:05:06 +0000", "Message-ID: <" + total + "@example.test>", "Subject: Your quote", "Content-Type: text/html; charset=utf-8", "",
		"<p>Hi Priya</p><p>Total " + total + "</p><p style=\"color:#bbbbbb\">Thanks</p>", ""}, "\r\n")
	if err := smtp.SendMail(addr, nil, "quotes@example.test", []string{"priya@example.test"}, []byte(data)); err != nil {
		t.Fatal(err)
	}
}

type changeList struct {
	Since   struct{ ID string }
	Changes []model.Change
}

func TestChanges(t *testing.T) {
	host := start(t, Config{Name: "Mac"})
	sendTotal(t, host.SMTPAddress(), "$40.00")
	sendTotal(t, host.SMTPAddress(), "$45.00")
	list := host.messages(t, host.owner)
	newer, older := list[0], list[1]
	if newer.Layout == "" || newer.Layout != older.Layout || newer.Digest == older.Digest || newer.MessageID != "$45.00@example.test" || newer.Preheader == nil {
		t.Fatalf("summaries lack the new fields: %+v", newer)
	}
	var got changeList
	host.request(t, "GET", "messages/"+newer.ID+"/changes?since="+older.ID, host.owner, nil, 200, &got)
	if got.Since.ID != older.ID || len(got.Changes) != 1 || got.Changes[0].ID != "text:total" || got.Changes[0].Before != "$40.00" || got.Changes[0].After != "$45.00" || got.Changes[0].Path != "1" {
		t.Errorf("%+v", got)
	}
	host.request(t, "GET", "messages/"+newer.ID+"/changes?since="+newer.ID, host.owner, nil, 200, &got)
	if got.Changes == nil || len(got.Changes) != 0 {
		t.Errorf("same email: %+v", got)
	}
	for query, status := range map[string]int{
		"":                               400,
		"?since=missing":                 404,
		"?since=version:abc":             400,
		"?since=version:abc:0":           400,
		"?since=version::3":              400,
		"?since=version:no-such-thing:3": 404,
	} {
		host.request(t, "GET", "messages/"+newer.ID+"/changes"+query, host.owner, nil, status, nil)
	}
	host.request(t, "GET", "messages/missing/changes?since="+older.ID, host.owner, nil, 404, nil)
	host.request(t, "GET", "messages/"+newer.ID+"/changes?since="+older.ID, "", nil, 401, nil)
}

func TestAgentsCompareTheirOwnRun(t *testing.T) {
	host := start(t, Config{Name: "Mac"})
	var a, b struct {
		ID, Token string
		SMTPPort  int
	}
	host.request(t, "POST", "runs", "", object{"project": "Harbour"}, 201, &a)
	host.request(t, "POST", "runs", "", object{"project": "Harbour"}, 201, &b)
	sendTotal(t, fmt.Sprintf("127.0.0.1:%d", a.SMTPPort), "$40.00")
	sendTotal(t, fmt.Sprintf("127.0.0.1:%d", a.SMTPPort), "$45.00")
	sendTotal(t, fmt.Sprintf("127.0.0.1:%d", b.SMTPPort), "$50.00")
	mine, other := host.messages(t, a.Token), host.messages(t, b.Token)
	host.request(t, "GET", "messages/"+mine[0].ID+"/changes?since="+mine[1].ID, a.Token, nil, 200, nil)
	host.request(t, "GET", "messages/"+mine[0].ID+"/changes?since="+other[0].ID, a.Token, nil, 404, nil)
	host.request(t, "GET", "messages/"+other[0].ID+"/changes?since="+mine[0].ID, a.Token, nil, 404, nil)
	host.request(t, "GET", "messages/"+mine[0].ID+"/changes?since=version:quote:1", a.Token, nil, 403, nil)
}

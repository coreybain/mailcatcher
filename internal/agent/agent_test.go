package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"mailcatcher/internal/model"
)

const token = "private-test-token"

func testRun(t *testing.T, handler http.HandlerFunc) run {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		auth := "Bearer " + token
		if req.Method == "POST" && req.URL.Path == "/v1/runs" {
			auth = ""
		}
		if req.Header.Get("Authorization") != auth {
			t.Error("incorrect authorization")
			http.Error(w, "bad credentials", 403)
			return
		}
		handler(w, req)
	}))
	t.Cleanup(server.Close)
	t.Setenv("MCATCH_URL", server.URL)
	t.Setenv("MCATCH_RUN_ID", "r1")
	t.Setenv("MCATCH_RUN_TOKEN", token)
	l, err := newListener(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	return run{l, "r1", token}
}

func invoke(t *testing.T, code int, args ...string) string {
	t.Helper()
	var stdout, stderr bytes.Buffer
	got := cli(t.Context(), args, nil, &stdout, &stderr)
	all := stdout.String() + stderr.String()
	if got != code {
		t.Fatalf("got exit %d, expected %d: %s", got, code, all)
	}
	assertPrivate(t, all)
	return all
}

func assertPrivate(t *testing.T, out string) {
	t.Helper()
	for _, secret := range []string{token, "one-time-link", "private-subject", "private-body", "private-address", "private-assertion", "private-source"} {
		if strings.Contains(out, secret) {
			t.Fatalf("exposed private data %q", secret)
		}
	}
}

func TestListener(t *testing.T) {
	for _, addr := range []string{"", "http://[::1]:1234", "http://localhost", "http://127.0.0.2", "https://mail.example.test/"} {
		if _, err := newListener(addr); err != nil {
			t.Errorf("%s: %v", addr, err)
		}
	}
	for _, addr := range []string{"http://0.0.0.0", "http://::1", "http://localhost.example.test", "http://127.0.0.1@elsewhere.test", "http://[::]", "file://localhost", "https://user:password@example.test", "http://localhost?a=b", "http://localhost/a"} {
		if _, err := newListener(addr); err == nil {
			t.Errorf("accepted %s", addr)
		}
	}
	l, _ := newListener("https://remote.example.test")
	if _, _, err := l.start(t.Context(), "p", "n"); err == nil {
		t.Fatal("started remote run")
	}
}

func TestRefuseRedirectsAndForeignRuns(t *testing.T) {
	var calls atomic.Int32
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		calls.Add(1)
		switch req.URL.Path {
		case "/v1/messages":
			io.WriteString(w, `{"messages":[{"id":"other","run":"r2"}]}`)
		case "/v1/messages/foreign":
			io.WriteString(w, `{"id":"foreign","run":"r2"}`)
		case "/v1/messages/wrong":
			io.WriteString(w, `{"id":"other","run":"r1"}`)
		case "/v1/messages/redirect":
			http.Redirect(w, req, "/one-time-link", 307)
		case "/v1/messages/forbidden":
			http.Error(w, token, 403)
		default:
			t.Error("unexpected request")
		}
	})
	invoke(t, 1, "list", "--run", "r2")
	invoke(t, 1, "check", "..", "--links", "0")
	t.Setenv("MCATCH_RUN_TOKEN", "")
	invoke(t, 1, "list")
	t.Setenv("MCATCH_RUN_TOKEN", token)
	t.Setenv("MCATCH_RUN_ID", "")
	invoke(t, 1, "list", "--run", "r1")
	if calls.Load() != 0 {
		t.Fatal("sent an unauthorized request")
	}
	t.Setenv("MCATCH_RUN_ID", "r1")
	invoke(t, 1, "list", "--json")
	for _, id := range []string{"foreign", "wrong", "redirect", "forbidden"} {
		invoke(t, 1, "check", id, "--links", "0", "--json")
	}
	if calls.Load() != 5 {
		t.Fatal("unexpected number of requests")
	}
}

func TestChildAndCleanup(t *testing.T) {
	var starts, closes atomic.Int32
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		switch req.Method + " " + req.URL.Path {
		case "POST /v1/runs":
			var body map[string]string
			if json.NewDecoder(req.Body).Decode(&body) != nil || len(body) != 2 || body["project"] != "demo" || body["name"] != "checkout" {
				t.Error("invalid start request")
			}
			starts.Add(1)
			fmt.Fprintf(w, `{"id":"r2","token":%q,"smtpHost":"127.0.0.1","smtpPort":3000}`, token)
		case "DELETE /v1/runs/r2":
			closes.Add(1)
		default:
			t.Error("wrong request")
		}
	})
	t.Setenv("MCATCH_RUN_TOKEN", "stale")
	t.Setenv("SMTP_PORT", "20")
	invoke(t, 23, "run", "--project", "demo", "--name", "checkout", "--", "sh", "-c", `
		test "$SMTP_HOST" = 127.0.0.1 && test "$SMTP_PORT" = 3000 &&
		test "$SMTP_URL" = smtp://127.0.0.1:3000 && test "$MCATCH_RUN_ID" = r2 &&
		test "$MCATCH_RUN_TOKEN" = private-test-token && exit 23
		exit 1`)
	invoke(t, 1, "run", "--project", "demo", "--name", "checkout", "--", "./no-such-command")
	if starts.Load() != 2 || closes.Load() != 2 {
		t.Fatal("run was not closed")
	}
}

func booking(id, variant string) model.Message {
	m := model.Message{
		ID: id, Run: "r1", Subject: "private-subject", Experiment: "cabin & booking", Tags: []string{"booking", variant},
		Text: "private-body", HTML: "<p>HL-2841 &amp; guests</p>", Source: "private-source",
		To: "private-address", Size: 45200, SMTPMillis: 34,
		Links:    []string{"https://example.test/one-time-link", "https://example.test/one-time-link"},
		Findings: []model.Finding{{Rule: "header.date", Severity: "passed"}, {Rule: "auth.spf", Severity: "unchecked"}},
	}
	if variant == "a" {
		m.Text = ""
		m.Links = []string{"http://localhost/one-time-link"}
		m.Findings = append(m.Findings, model.Finding{Rule: "link.localhost", Severity: "warning", Location: "HTML", Fix: "Change the base URL."})
	}
	return m
}

func page(w http.ResponseWriter, messages ...model.Message) {
	json.NewEncoder(w).Encode(object{"messages": messages})
}

func TestWaitSearchesExistingAndPolls(t *testing.T) {
	var calls atomic.Int32
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		q := req.URL.Query()
		if req.Method != "GET" || req.URL.Path != "/v1/messages" || q.Get("run") != "r1" || q.Get("experiment") != "cabin & booking" ||
			q.Get("limit") != "500" || !slices.Equal(q["tag"], []string{"booking", "b"}) || q.Has("subject") {
			t.Error("incorrect filters")
		}
		n := calls.Add(1)
		if n == 2 {
			page(w)
			return
		}
		other := booking("other", "b")
		other.Subject = "other"
		page(w, booking("m82", "a"), other, booking("m83", "b"))
	})
	for _, timeout := range []string{"0", "2s"} {
		out := invoke(t, 0, "wait", "--run", "r1", "--subject", "private-subject", "--experiment", "cabin & booking", "--tag", " Booking ", "--tag", "B", "--timeout", timeout, "--json")
		if !json.Valid([]byte(out)) || !strings.Contains(out, `"message":"m83"`) || !strings.Contains(out, `"matched":true`) {
			t.Fatal(out)
		}
	}
	if calls.Load() != 3 {
		t.Fatal("did not query on entry or retry missing match")
	}
}

func TestStrictSelection(t *testing.T) {
	a, b := booking("m82", "a"), booking("m83", "b")
	both := booking("both", "a")
	both.Tags = append(both.Tags, "b")
	for _, tc := range []struct {
		mail []model.Message
		pair bool
		want string
	}{
		{nil, false, "mail"}, {[]model.Message{a, b}, false, "multiple"},
		{[]model.Message{a}, true, "variant B"}, {[]model.Message{b}, true, "variant A"},
		{[]model.Message{a, a}, true, "multiple"}, {[]model.Message{a, b, b}, true, "multiple"},
		{[]model.Message{both}, true, "same message"},
	} {
		var variants []string
		if tc.pair {
			variants = []string{"a", "b"}
		}
		_, missing, err := selectMail(tc.mail, variants)
		if !strings.Contains(fmt.Sprint(missing, err), tc.want) {
			t.Errorf("wanted %s, got %s %v", tc.want, missing, err)
		}
	}
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Query().Get("experiment") == "full" {
			page(w, slices.Repeat([]model.Message{a}, maxMessages)...)
			return
		}
		page(w)
	})
	if out := invoke(t, 1, "wait", "--timeout", "25ms"); !strings.Contains(out, "timed out") {
		t.Fatal(out)
	}
	if out := invoke(t, 1, "wait", "--timeout", "0"); !strings.Contains(out, "no matching") {
		t.Fatal(out)
	}
	if out := invoke(t, 1, "wait", "--experiment", "full", "--timeout", "0"); !strings.Contains(out, "limit") {
		t.Fatal(out)
	}
	invoke(t, 1, "compare", "--experiment", "e", "--variant", "a", "--variant", " A ")
}

func TestCheckInspectAndCompare(t *testing.T) {
	a, b := booking("m82", "a"), booking("m83", "b")
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/v1/messages":
			page(w, b, a)
		case "/v1/messages/m82":
			json.NewEncoder(w).Encode(a)
		case "/v1/messages/m83":
			json.NewEncoder(w).Encode(b)
		default:
			t.Error("unexpected request")
		}
	})
	flags := []string{"--contains", "HL-2841 & guests", "--links", "1", "--require-text", "--https-only", "--json"}
	invoke(t, 0, append([]string{"check", "m83"}, flags...)...)
	invoke(t, 1, "check", "m83", "--contains", "private-assertion", "--json")
	invoke(t, 0, "check", "m82", "--links", "1", "--run", "r1", "--fail-on", "error")
	if out := invoke(t, 0, "inspect", "m82"); !strings.Contains(out, "45.2 KB") || !strings.Contains(out, "link.localhost") {
		t.Fatal(out)
	}
	invoke(t, 1, "inspect", "m82", "--fail-on", "warning")
	out := invoke(t, 1, append([]string{"compare", "--experiment", a.Experiment, "--variant", "a", "--variant", "b"}, flags...)...)
	var res struct {
		OK       bool
		Variants []struct {
			Message      string
			Tags, Failed []string
			Assertions   int
			Inspection   inspection
		}
	}
	if json.Unmarshal([]byte(out), &res) != nil || res.OK || len(res.Variants) != 2 {
		t.Fatal(out)
	}
	first, second := res.Variants[0], res.Variants[1]
	if first.Inspection.PlainText || !second.Inspection.PlainText || second.Inspection.Links != 1 || !second.Inspection.LinksComplete {
		t.Fatal(out)
	}
	if first.Message != "m82" || !slices.Equal(first.Tags, a.Tags) || first.Assertions != 4 || !slices.Contains(first.Failed, "httpsOnly") ||
		!slices.Contains(first.Failed, "plainText") || first.Inspection.Warnings != 1 || first.Inspection.Unchecked != 1 ||
		second.Message != "m83" || second.Assertions != 4 || len(second.Failed) != 0 || second.Inspection.Warnings != 0 {
		t.Fatal(out)
	}
}

func TestTagReplacesAndClears(t *testing.T) {
	var calls atomic.Int32
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		var patch struct{ Tags []string }
		if req.Method != "PATCH" || req.URL.Path != "/v1/messages/m83" || json.NewDecoder(req.Body).Decode(&patch) != nil || patch.Tags == nil {
			t.Error("incorrect PATCH")
		}
		expected := []string{"checkout", "b"}
		if calls.Add(1) == 2 {
			expected = []string{}
		}
		if !slices.Equal(patch.Tags, expected) {
			t.Error("unexpected replacement")
		}
		m := booking("m83", "b")
		m.Tags = patch.Tags
		json.NewEncoder(w).Encode(m)
	})
	invoke(t, 2, "tag", "m83")
	invoke(t, 2, "tag", "m83", "--tag", "a", "--clear")
	invoke(t, 1, "tag", "m83", "--tag", " ")
	invoke(t, 0, "tag", "m83", "--tag", " Checkout ", "--tag", "b", "--tag", "B", "--json")
	invoke(t, 0, "tag", "m83", "--clear", "--json")
	if calls.Load() != 2 {
		t.Fatal("unexpected patches")
	}
}

func TestComparisonRechecksBothVariants(t *testing.T) {
	a, b := booking("m82", "a"), booking("m83", "b")
	var queries atomic.Int32
	r := testRun(t, func(w http.ResponseWriter, req *http.Request) {
		switch queries.Add(1) {
		case 1:
			page(w, a)
		case 2:
			page(w, a, booking("m84", "a"), b)
		case 3:
			page(w, a, b)
		default:
			json.NewEncoder(w).Encode(booking("m82", "b"))
		}
	})
	o := options{filter: filter{Experiment: a.Experiment}, Variants: []string{"a", "b"}, timeout: time.Second}
	if _, err := r.execute(t.Context(), "compare", o); err == nil || !strings.Contains(err.Error(), "multiple") {
		t.Fatal(err)
	}
	if _, err := r.execute(t.Context(), "compare", o); err == nil || !strings.Contains(err.Error(), "changed") {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := r.execute(ctx, "wait", options{timeout: time.Minute}); err != context.Canceled {
		t.Fatal(err)
	}
}

func TestPartialInspectionAndPrivacy(t *testing.T) {
	r := run{token: token}
	n := 0
	c := checks{Links: &n, HTTPSOnly: true}
	m := model.Message{ID: "m1", Tags: []string{token}, Experiment: "https://example.test/one-time-link"}
	rep := r.evaluate(m, c, false)
	if rep.Inspection.Available || rep.ok("", true) || rep.ok("warning", false) || len(rep.Failed) != 0 {
		t.Fatal("unexpected unavailable inspection or zero-link result")
	}
	m.Findings = []model.Finding{{Severity: "unchecked", Rule: "inspection.incomplete"}, {Severity: "error", Rule: "link.limit", Location: "https://example.test/one-time-link", Fix: token}}
	rep = r.evaluate(m, c, false)
	if len(rep.Failed) != 2 || !rep.Inspection.Available {
		t.Fatal("asserted on a partial link list")
	}
	rep = r.evaluate(m, checks{}, false)
	if rep.ok("warning", false) || rep.ok("error", false) || !rep.ok("", true) {
		t.Fatal("unexpected inspection threshold")
	}
	data, err := json.Marshal(rep)
	if err != nil {
		t.Fatal(err)
	}
	assertPrivate(t, string(data))
}

func TestListAndNoRequestsToCapturedLinks(t *testing.T) {
	trap := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("visited captured link") }))
	defer trap.Close()
	m := booking("m1", "b")
	m.Links = []string{trap.URL + "/one-time-link"}
	testRun(t, func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path == "/v1/messages" {
			page(w, m)
			return
		}
		json.NewEncoder(w).Encode(m)
	})
	if out := invoke(t, 0, "list", "--tag", "b", "--json"); !strings.Contains(out, `"message":"m1"`) {
		t.Fatal(out)
	}
	if out := invoke(t, 0, "list", "--tag", "a", "--json"); !strings.Contains(out, `"messages":[]`) {
		t.Fatal(out)
	}
	invoke(t, 1, "check", "m1", "--https-only")
	invoke(t, 2, "wait", "--subject", "")
	invoke(t, 2, "check", "m1", "--links", "private-assertion")
}

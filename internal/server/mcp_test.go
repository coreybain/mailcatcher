package server

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"hash/crc32"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/store"
)

func crc(data []byte) []byte { return binary.BigEndian.AppendUint32(nil, crc32.ChecksumIEEE(data)) }

func (i *instance) status(t *testing.T, method, path, token string) int {
	t.Helper()
	r, _ := http.NewRequestWithContext(t.Context(), method, i.url+"/v1/"+path, strings.NewReader("{}"))
	r.Header.Set("Authorization", "Bearer "+token)
	res, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	return res.StatusCode
}

// openRelay is a relay with agent access on, reached at its own address.
func openRelay(t *testing.T) *instance {
	t.Helper()
	relay := start(t, Config{Name: "Fleet", Relay: true})
	relay.access(t, true)
	return relay
}

func (i *instance) access(t *testing.T, on bool) {
	t.Helper()
	path := filepath.Join(i.cfg.Dir, "agent-access.json")
	if !on {
		os.Remove(path)
		return
	}
	if err := os.WriteFile(path, fmt.Appendf(nil, `{"origin":%q}`, i.url), 0600); err != nil {
		t.Fatal(err)
	}
}

type answer struct {
	Status int
	Header http.Header
	Result struct {
		ResultType        string
		ProtocolVersion   string
		SupportedVersions []string
		Tools             []struct{ Name string }
		Content           []struct{ Type, Text, Data, MimeType string }
		IsError           bool
		StructuredContent any
	}
	Error struct {
		Code int
		Data struct{ Supported []string }
	}
	raw string
}

func (i *instance) post(t *testing.T, token, body string, header map[string]string) (a answer) {
	t.Helper()
	r, err := http.NewRequestWithContext(t.Context(), "POST", i.url+"/mcp", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("Accept", "application/json, text/event-stream")
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range header {
		r.Header.Set(k, v)
	}
	res, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	data, _ := io.ReadAll(res.Body)
	json.Unmarshal(data, &a)
	a.Status, a.Header, a.raw = res.StatusCode, res.Header, string(data)
	return a
}

const requestMeta = `"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}`

func (i *instance) call(t *testing.T, token, name, args string) answer {
	t.Helper()
	body := fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":%q,"arguments":%s,%s}}`, name, args, requestMeta)
	a := i.post(t, token, body, map[string]string{"MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": name})
	if a.Status != 200 {
		t.Fatalf("%s got %d: %.200s", name, a.Status, a.raw)
	}
	return a
}

func (i *instance) capture(t *testing.T) string {
	t.Helper()
	host := start(t, Config{Name: "Mac"})
	id := sendBooking(t, host, "Booked").ID
	var m, err = host.db.Detail(id, "")
	if err != nil {
		t.Fatal(err)
	}
	if err := i.db.Receive(m, "sender", 1, "device"); err != nil {
		t.Fatal(err)
	}
	return id
}

func TestRemoteTools(t *testing.T) {
	relay := openRelay(t)
	in := fixBody(relay.capture(t))
	in.Picture = picture(t, 1200, 900)
	var fix store.Fix
	relay.request(t, "POST", "fixes", relay.owner, in, 201, &fix)
	token, id := relay.fixer(t)

	list := relay.call(t, token, "list_fix_requests", `{}`)
	if text := list.Result.Content[0].Text; list.Result.IsError || !strings.Contains(text, fix.ID) || !strings.Contains(text, "> Make this button green") {
		t.Fatal(text)
	}
	got := relay.call(t, token, "get_fix_request", `{"id":"`+fix.ID+`"}`)
	if len(got.Result.Content) != 2 || got.Result.ResultType != "complete" || got.Result.StructuredContent != nil {
		t.Fatal("expected text and a picture")
	}
	image := got.Result.Content[1]
	data, err := base64.StdEncoding.DecodeString(image.Data)
	if err != nil || image.Type != "image" || http.DetectContentType(data) != image.MimeType || len(got.raw) > 150_000 {
		t.Fatal("invalid or oversized picture", image.MimeType, len(got.raw))
	}
	if strings.Contains(got.raw, "one-time-secret") {
		t.Fatal("agent received a working link")
	}
	email := relay.call(t, token, "get_fix_email", `{"id":"`+fix.ID+`"}`).Result.Content[0].Text
	if !strings.Contains(email, "Your cabin is ready") || strings.Contains(email, "one-time-secret") {
		t.Fatal(email)
	}
	if a := relay.call(t, token, "update_fix_request", `{"id":"`+fix.ID+`","status":"fixed"}`); !a.Result.IsError {
		t.Fatal("finished without a reply")
	}
	if a := relay.call(t, token, "update_fix_request", `{"id":"`+fix.ID+`","status":"working"}`); a.Result.IsError {
		t.Fatal(a.raw)
	}
	if a := relay.call(t, token, "wait_for_fix_request", `{"timeoutMs":0}`); a.Result.IsError || !strings.Contains(a.raw, "No open fix requests yet") {
		t.Fatal(a.raw)
	}
	waited := make(chan answer, 1)
	go func() { waited <- relay.call(t, token, "wait_for_fix_request", `{"timeoutMs":20000}`) }()
	time.Sleep(100 * time.Millisecond)
	relay.request(t, "POST", "fixes", relay.owner, in, 201, &fix)
	if a := <-waited; !strings.Contains(a.raw, fix.ID) || len(a.Result.Content) != 2 {
		t.Fatal("wait did not return the new request")
	}
	for _, args := range []string{`{"id":"nope"}`, `{"id":"../messages"}`, `{"id":7}`, `{}`, `{"id":"x","extra":1}`, `null`} {
		if a := relay.call(t, token, "get_fix_request", args); !a.Result.IsError {
			t.Fatal("accepted", args)
		}
	}

	relay.request(t, "DELETE", "devices/"+id, relay.owner, nil, 200, nil)
	if a := relay.post(t, token, `{}`, nil); a.Status != 401 {
		t.Fatal("revoked agent still connects")
	}
}

func TestRemoteProtocol(t *testing.T) {
	relay := openRelay(t)
	token, _ := relay.fixer(t)
	modern := func(method string) map[string]string {
		return map[string]string{"MCP-Protocol-Version": "2026-07-28", "Mcp-Method": method}
	}
	req := func(method string) string {
		return fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":%q,"params":{%s}}`, method, requestMeta)
	}
	a := relay.post(t, token, req("server/discover"), modern("server/discover"))
	if a.Status != 200 || len(a.Result.SupportedVersions) != 3 {
		t.Fatal(a.raw)
	}
	a = relay.post(t, token, req("tools/list"), modern("tools/list"))
	if len(a.Result.Tools) != 5 || strings.Contains(a.raw, "start_run") {
		t.Fatal("the relay must serve the fix tools only", a.raw)
	}
	legacy := map[string]string{"MCP-Protocol-Version": "2025-11-25"}
	a = relay.post(t, token, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}`, nil)
	if a.Result.ProtocolVersion != "2025-06-18" || a.Header.Get("Mcp-Session-Id") != "" {
		t.Fatal(a.raw)
	}
	if a = relay.post(t, token, `{"jsonrpc":"2.0","method":"notifications/initialized"}`, legacy); a.Status != 202 || a.raw != "" {
		t.Fatal(a.Status, a.raw)
	}
	if a = relay.post(t, token, `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`, legacy); len(a.Result.Tools) != 5 {
		t.Fatal(a.raw)
	}
	call := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_fix_requests","arguments":{},` + requestMeta + `}}`
	encoded := "=?base64?" + base64.StdEncoding.EncodeToString([]byte("list_fix_requests")) + "?="
	if a = relay.post(t, token, call, map[string]string{"MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": encoded}); a.Status != 200 {
		t.Fatal(a.raw)
	}
	for name, bad := range map[string]struct {
		body   string
		header map[string]string
		status int
		code   int
	}{
		"not JSON":        {`{`, nil, 400, -32700},
		"batch":           {`[{"jsonrpc":"2.0","id":1,"method":"ping"}]`, legacy, 400, -32600},
		"no version":      {`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, nil, 400, -32020},
		"unknown version": {req("tools/list"), map[string]string{"MCP-Protocol-Version": "1900-01-01"}, 400, -32022},
		"version differs": {req("tools/list"), legacy, 400, -32020},
		"method differs":  {req("tools/list"), modern("tools/call"), 400, -32020},
		"name missing":    {call, modern("tools/call"), 400, -32020},
		"name differs":    {call, map[string]string{"MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": "get_fix_email"}, 400, -32020},
		"unknown method":  {req("resources/list"), modern("resources/list"), 404, -32601},
		"run tool":        {`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"start_run","arguments":{}}}`, legacy, 200, -32602},
		"no capabilities": {`{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}`, modern("tools/list"), 400, -32602},
	} {
		if a := relay.post(t, token, bad.body, bad.header); a.Status != bad.status || a.Error.Code != bad.code {
			t.Errorf("%s got %d %s", name, a.Status, a.raw)
		}
	}
	if a = relay.post(t, token, strings.Repeat(" ", 65<<10), legacy); a.Status != 413 {
		t.Fatal("accepted an oversized request", a.Status)
	}
	if a = relay.post(t, token, call, map[string]string{"Origin": "https://evil.example.test"}); a.Status != 403 {
		t.Fatal("accepted a foreign origin")
	}
	if a = relay.post(t, token, call, map[string]string{"Origin": "https://claude.ai", "Sec-Fetch-Site": "cross-site", "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": "list_fix_requests"}); a.Status != 200 {
		t.Fatal(a.Status, a.raw)
	}
	reader := relay.pair(t, "reader")
	for _, other := range []string{"", relay.owner, reader.Token, "a.b", "."} {
		a = relay.post(t, other, call, nil)
		if want := `resource_metadata="` + relay.url + `/.well-known/oauth-protected-resource/mcp"`; a.Status != 401 || !strings.Contains(a.Header.Get("WWW-Authenticate"), want) {
			t.Fatal("only an agent may connect", a.Status)
		}
	}
	// A refused caller must not have changed anything on the way out.
	var fix store.Fix
	relay.request(t, "POST", "fixes", relay.owner, fixBody(relay.capture(t)), 201, &fix)
	update := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"update_fix_request","arguments":{"id":"` + fix.ID + `","status":"declined","reply":"x"}}}`
	if a = relay.post(t, reader.Token, update, legacy); a.Status != 401 {
		t.Fatal(a.Status)
	}
	if relay.request(t, "GET", "fixes/"+fix.ID, relay.owner, nil, 200, &fix); fix.Status != "open" {
		t.Fatal("a refused caller changed a fix request")
	}
	for _, method := range []string{"GET", "DELETE", "HEAD"} {
		r, _ := http.NewRequestWithContext(t.Context(), method, relay.url+"/mcp", nil)
		res, err := client.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != 405 {
			t.Error(method, res.StatusCode)
		}
	}

	relay.access(t, false)
	if a = relay.post(t, token, call, nil); a.Status != 404 {
		t.Fatal("agent access did not turn off", a.Status)
	}
	if a = relay.post(t, token, call, map[string]string{"Origin": "https://claude.ai"}); a.Status != 403 {
		t.Fatal("the native client check was skipped", a.Status)
	}
	host := start(t, Config{Name: "Mac"})
	host.access(t, true)
	if a = host.post(t, "", call, nil); a.Status != 404 {
		t.Fatal("a listener serves agents", a.Status)
	}
}

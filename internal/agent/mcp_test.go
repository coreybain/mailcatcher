package agent

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestMCPSession(t *testing.T) {
	var opened, closed, queries atomic.Int32
	a, b := booking("m82", "a"), booking("m83", "b")
	r := testRun(t, func(w http.ResponseWriter, req *http.Request) {
		switch req.Method + " " + req.URL.Path {
		case "POST /v1/runs":
			fmt.Fprintf(w, `{"id":"r%d","token":%q,"smtpHost":"127.0.0.1","smtpPort":4000}`, opened.Add(1), token)
		case "DELETE /v1/runs/r1", "DELETE /v1/runs/r2":
			closed.Add(1)
		case "GET /v1/messages":
			queries.Add(1)
			if req.URL.Query().Get("run") != "r1" {
				t.Error("wrong run")
			}
			page(w, a, b)
		case "GET /v1/messages/m82":
			json.NewEncoder(w).Encode(a)
		case "GET /v1/messages/m83":
			json.NewEncoder(w).Encode(b)
		default:
			t.Errorf("unexpected request %s %s", req.Method, req.URL.Path)
		}
	})

	client, server := net.Pipe()
	t.Cleanup(func() { client.Close(); server.Close() })
	if err := client.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- r.serveMCP(t.Context(), server, server) }()
	scanner := bufio.NewScanner(client)
	send := func(request string) {
		t.Helper()
		if _, err := fmt.Fprintln(client, request); err != nil {
			t.Fatal(err)
		}
	}
	receive := func(want ...string) {
		t.Helper()
		if !scanner.Scan() {
			t.Fatalf("missing MCP response: %v", scanner.Err())
		}
		line := scanner.Text()
		assertPrivate(t, line)
		if !json.Valid(scanner.Bytes()) {
			t.Fatal(line)
		}
		for _, token := range want {
			if !strings.Contains(line, token) {
				t.Fatalf("response missing %q: %s", token, line)
			}
		}
	}
	call := func(id int, name, args string) {
		t.Helper()
		send(fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"method":"tools/call","params":{"name":%q,"arguments":%s}}`, id, name, args))
	}
	send(`{`)
	receive(`"code":-32700`)
	send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}`)
	receive(`"id":"init"`, `"protocolVersion":"2025-06-18"`, `"tools":{}`)
	send(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	send(`{"jsonrpc":"2.0","id":0,"method":"tools/list"}`)
	receive(`"id":0`, `"start_run"`, `"end_run"`, `"wait_for_mail"`, `"check_mail"`, `"list_mail"`, `"tag_mail"`, `"compare_mail"`, `"inspect_mail"`, `"inputSchema"`)
	// Even a matching pair of credentials in the parent environment grants no MCP access.
	call(1, "list_mail", `{"run":"r1"}`)
	receive(`"isError":true`, `current MCP connection`)
	call(2, "start_run", `{"project":"demo","name":"test"}`)
	receive(`"isError":false`, `"smtpHost":"127.0.0.1"`, `"run":"r1"`, `"smtpPort":4000`)
	call(3, "wait_for_mail", `{"run":"r1","tags":["b"]}`)
	receive(`"id":3`, `"message":"m83"`, `"matched":true`)
	call(4, "check_mail", `{"run":"r1","id":"m83","links":1,"contains":"HL-2841","plainText":true,"httpsOnly":true}`)
	receive(`"assertions":4`, `"failed":[]`, `"isError":false`)
	call(5, "inspect_mail", `{"run":"r1","id":"m82","failOn":"warning"}`)
	receive(`"warnings":1`, `"isError":true`, `"rule":"link.localhost"`)
	call(6, "compare_mail", `{"run":"r1","experiment":"cabin & booking","variants":["a","b"],"checks":{"links":1,"contains":"HL-2841","plainText":true,"httpsOnly":true}}`)
	receive(`"isError":true`, `"assertions":4`, `"message":"m82"`, `"message":"m83"`, `"variant":"b"`)
	call(7, "wait_for_mail", `{"run":"r1","tags":["never"]}`)
	send(`{"jsonrpc":"2.0","id":8,"method":"ping"}`)
	receive(`"id":8`, `"result":{}`)
	send(`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}`)
	receive(`"id":7`, `"isError":true`, `canceled`)
	call(9, "start_run", `{"project":"demo","name":"test2"}`)
	receive(`"run":"r2"`)
	call(10, "end_run", `{"run":"r2"}`)
	receive(`"ok":true`)
	call(11, "list_mail", `{"run":"r2"}`)
	receive(`"isError":true`)
	call(12, "wait_for_mail", `{"run":"r1","tags":["never"]}`)
	client.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("MCP blocked on pending wait after EOF")
	}
	if closed.Load() != 2 || queries.Load() < 2 {
		t.Fatal("missing cleanup or queries")
	}
}

func TestRejectInvalidToolArguments(t *testing.T) {
	for _, params := range []string{
		`{"name":"tag_mail","arguments":{"run":"r1","id":"m83"}}`,
		`{"name":"tag_mail","arguments":{"run":"r1","id":"m83","tags":null}}`,
		`{"name":"list_mail","arguments":{"run":"r1","token":"bogus"}}`,
		`{"name":"list_mail","arguments":{"run":42}}`,
		`{"name":"wait_for_mail","arguments":{"run":"r1","timeoutMs":-1}}`,
		`{"name":"wait_for_mail","arguments":{"run":"r1","timeoutMs":9223372036854775807}}`,
		`{"name":"check_mail","arguments":{"run":"r1","id":"m83","links":null}}`,
		`{"name":"compare_mail","arguments":{"run":"r1","experiment":"e","variants":["a","b"],"checks":{"typo":true}}}`,
	} {
		if _, _, ok := parseCall([]byte(params)); ok {
			t.Errorf("accepted %s", params)
		}
	}
}

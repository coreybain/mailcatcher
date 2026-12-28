package main

import (
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

func TestTLSAdministration(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "owner.token"), []byte("test-owner\n"), 0600); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test-owner" {
			t.Error("missing owner grant")
		}
		switch r.URL.Path {
		case "/v1/pair":
			w.Write([]byte(`{"requests":[{"id":"p1","code":"009977","name":"Test","role":"reader"}]}`))
		case "/v1/pair/p1/approve":
			if r.Method != "POST" {
				t.Error("wrong approval method")
			}
			w.Write([]byte(`{"ok":true}`))
		case "/v1/devices":
			w.Write([]byte(`{"devices":[]}`))
		default:
			t.Error("unexpected admin route", r.URL.Path)
			w.WriteHeader(404)
		}
	}))
	defer srv.Close()
	root := filepath.Join(dir, "root.pem")
	if err := os.WriteFile(root, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}), 0600); err != nil {
		t.Fatal(err)
	}
	flags := []string{"--http", strings.TrimPrefix(srv.URL, "https://"), "--data-dir", dir, "--https", "--ca", root}
	if err := command("approve", append(flags, "--code", "009977")); err != nil {
		t.Fatal(err)
	}
	if err := command("devices", flags); err != nil {
		t.Fatal(err)
	}
	if err := command("devices", append(flags, "--tls-name", "unrelated.invalid")); err == nil {
		t.Error("accepted a mismatched certificate name")
	}
}

func TestNotificationSetupAndCheck(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	var checked atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.Path != "/_ve/notify/v1/capabilities" {
			t.Error("check should only query capabilities")
		}
		checked.Store(true)
		io.WriteString(w, `{"version":1,"live":true,"android":true,"apns":{"production":true,"sandbox":false}}`)
	}))
	defer server.Close()
	args := []string{"init", "--url", server.URL, "--project-id", "app1", "--data-dir", dir}
	var out strings.Builder
	if err := notifications(args, &out); err != nil {
		t.Fatal(err)
	}
	if checked.Load() {
		t.Fatal("init should not contact the service")
	}
	data, err := os.ReadFile(filepath.Join(dir, "webbuildr.json"))
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct{ Key string }
	if err := json.Unmarshal(data, &cfg); err != nil || len(cfg.Key) != 64 || strings.Contains(out.String(), cfg.Key) || !strings.Contains(out.String(), `"keySha256"`) {
		t.Fatal("expected a key digest only")
	}
	out.Reset()
	if err := notifications([]string{"check", "--data-dir", dir}, &out); err != nil {
		t.Fatal(err)
	}
	if !checked.Load() || strings.Contains(out.String(), cfg.Key) || !strings.Contains(out.String(), `"production":true`) || !strings.Contains(out.String(), `"android":true`) {
		t.Fatal("expected Apple and Android status")
	}
}

func TestLinkUsesInstalledFleetAddress(t *testing.T) {
	dir := t.TempDir()
	for file, data := range map[string]string{"owner.token": "listener-test", "fleet.url": "https://fleet.example.org\n"} {
		if err := os.WriteFile(filepath.Join(dir, file), []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct {
			URL, Name string
			Webbuildr bool
		}
		if r.Method != "POST" || r.URL.Path != "/v1/listener/pair" || r.Header.Get("Authorization") != "Bearer listener-test" ||
			json.NewDecoder(r.Body).Decode(&request) != nil || request.URL != "https://fleet.example.org" || !request.Webbuildr || request.Name != "Linux" {
			t.Error("expected a local Webbuildr upload request")
		}
		_, _ = io.WriteString(w, `{"code":"018506","signIn":"https://login.example.org/signin/?request=abcdefgh12345678912345"}`)
	}))
	defer srv.Close()
	if err := command("link", []string{"--name", "Linux", "--data-dir", dir, "--http", srv.Listener.Addr().String()}); err != nil {
		t.Fatal(err)
	}
}

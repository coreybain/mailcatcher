package server

import (
	"io"
	"mime"
	"net/http"
	"slices"
	"strings"

	"mailcatcher/internal/agent"
)

// These services call from their own servers, but may say which site asked.
var agentOrigins = []string{"https://claude.ai", "https://claude.com", "https://chatgpt.com"}

func agentPath(path string) bool {
	switch path {
	case "/mcp", "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp",
		"/.well-known/oauth-authorization-server", "/oauth/register", "/oauth/authorize", "/oauth/token":
		return true
	}
	id, ok := strings.CutPrefix(path, "/oauth/request/")
	return ok && !strings.Contains(id, "/")
}

// on serves an agent address only while access is on. It reads the setting each
// time, so turning it off needs no restart.
func (g *agentGate) on(method string, handler func(w http.ResponseWriter, r *http.Request, origin string)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		origin, err := agent.ReadAccess(g.desk.cfg.Dir)
		if err != nil || origin == "" || g.broken {
			fail(w, 404, "agent access is off")
			return
		}
		if from := r.Header.Get("Origin"); from != "" && from != origin && !slices.Contains(agentOrigins, from) {
			fail(w, 403, "origin not allowed")
			return
		}
		if r.Method != method {
			w.Header().Set("Allow", method)
			fail(w, 405, "use "+method)
			return
		}
		handler(w, r, origin)
	}
}

func (g *agentGate) challenge(w http.ResponseWriter, origin, problem string) {
	value := `Bearer resource_metadata="` + origin + `/.well-known/oauth-protected-resource/mcp", scope="` + fixScope + `"`
	if problem != "" {
		value += `, error="` + problem + `"`
	}
	w.Header().Set("WWW-Authenticate", value)
	fail(w, 401, "sign in to read fix requests")
}

func (g *agentGate) mcp(w http.ResponseWriter, r *http.Request, origin string) {
	token := bearer(r)
	if token == "" {
		g.challenge(w, origin, "")
		return
	}
	if !g.fixer(token) {
		g.challenge(w, origin, "invalid_token")
		return
	}
	if kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type")); kind != "application/json" {
		fail(w, 415, "send application/json")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 64<<10))
	if err != nil {
		fail(w, 413, "request too large")
		return
	}
	status, reply := agent.Remote(r.Context(), g.desk, r.Header, body)
	// Someone may have revoked this agent while a tool waited.
	if !g.fixer(token) {
		g.challenge(w, origin, "invalid_token")
		return
	}
	if reply == nil {
		w.WriteHeader(status)
		return
	}
	respond(w, status, reply)
}

package server

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"log"
	"math/big"
	"mime"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"mailcatcher/internal/store"
)

const (
	fixScope         = "fixes"
	maxOAuthClients  = 100
	maxAgentRequests = 8
	registrations    = 20 // each minute, from everyone
	requestWindow    = 5 * time.Minute
	codeWindow       = time.Minute
	accessWindow     = 30 * time.Minute
	refreshWindow    = 30 * 24 * time.Hour
	// A device token is a hash in this map, so no bearer token can match.
	grantKey = "oauth:"
)

// oauthClient is an app that registered itself. Anyone can, so its name proves
// nothing. Only its redirect addresses matter.
type oauthClient struct {
	Name      string
	Redirects []string
	Used      time.Time
}

// oauthGrant belongs to a device with the same ID. Refresh tokens carry a turn
// signed with Secret, so an old one is recognised without keeping a list.
type oauthGrant struct {
	Client, Secret, Access    string
	Turn                      int
	AccessUntil, RefreshUntil time.Time
}

type oauthState struct {
	Clients map[string]oauthClient
	Grants  map[string]*oauthGrant
}

// agentRequest is one browser waiting for a person to approve it in the app.
type agentRequest struct {
	pair                               *pairing
	client, redirect, state, challenge string
	browser                            string // digest of its cookie
}

type agentCode struct {
	client, redirect, challenge, id, name string
	until                                 time.Time
	used                                  bool
}

type agentGate struct {
	desk     *fixDesk
	mu       sync.Mutex // Always taken before the server's own lock.
	saved    oauthState
	requests map[string]*agentRequest
	codes    map[string]*agentCode
	recent   []time.Time
	broken   bool
}

func newAgentGate(f *fixDesk) *agentGate {
	g := &agentGate{desk: f, requests: map[string]*agentRequest{}, codes: map[string]*agentCode{}}
	if err := f.db.Load("oauth", &g.saved); err != nil && !errors.Is(err, store.ErrMissing) {
		log.Printf("agent access unavailable: %v", err)
		g.broken = true
	}
	if g.saved.Clients == nil {
		g.saved.Clients = map[string]oauthClient{}
	}
	if g.saved.Grants == nil {
		g.saved.Grants = map[string]*oauthGrant{}
	}
	return g
}

func (g *agentGate) routes(mux *http.ServeMux) {
	mux.HandleFunc("/mcp", g.on("POST", g.mcp))
	mux.HandleFunc("/.well-known/oauth-protected-resource", g.on("GET", g.resource))
	mux.HandleFunc("/.well-known/oauth-protected-resource/mcp", g.on("GET", g.resource))
	mux.HandleFunc("/.well-known/oauth-authorization-server", g.on("GET", g.metadata))
	mux.HandleFunc("/oauth/register", g.on("POST", g.register))
	mux.HandleFunc("/oauth/authorize", g.on("GET", g.authorize))
	mux.HandleFunc("/oauth/request/{id}", g.on("GET", g.await))
	mux.HandleFunc("/oauth/token", g.on("POST", g.token))
}

func (g *agentGate) resource(w http.ResponseWriter, _ *http.Request, origin string) {
	respond(w, 200, object{
		"resource": origin + "/mcp", "authorization_servers": []string{origin}, "resource_name": "Mailcatcher fix requests",
		"scopes_supported": []string{fixScope}, "bearer_methods_supported": []string{"header"},
	})
}

func (g *agentGate) metadata(w http.ResponseWriter, _ *http.Request, origin string) {
	respond(w, 200, object{
		"issuer": origin, "authorization_endpoint": origin + "/oauth/authorize", "token_endpoint": origin + "/oauth/token",
		"registration_endpoint": origin + "/oauth/register", "scopes_supported": []string{fixScope},
		"response_types_supported": []string{"code"}, "response_modes_supported": []string{"query"},
		"grant_types_supported":                          []string{"authorization_code", "refresh_token"},
		"token_endpoint_auth_methods_supported":          []string{"none"},
		"code_challenge_methods_supported":               []string{"S256"},
		"authorization_response_iss_parameter_supported": true,
	})
}

func (g *agentGate) save() error { return g.desk.db.Save("oauth", g.saved) }

// tidy forgets what has ended. A device someone revoked takes its tokens along,
// and a connection nobody renewed takes its device along.
func (g *agentGate) tidy() {
	now := time.Now()
	s := g.desk.Server
	s.mu.Lock()
	defer s.mu.Unlock()
	for id, request := range g.requests {
		if now.After(request.pair.until.Add(time.Minute)) {
			delete(g.requests, id)
		}
	}
	for key, code := range g.codes {
		if now.After(code.until.Add(10 * time.Minute)) {
			delete(g.codes, key)
		}
	}
	inUse := map[string]bool{}
	for id, grant := range g.saved.Grants {
		if _, ok := s.devices[grantKey+id]; !ok {
			delete(g.saved.Grants, id)
		} else if now.After(grant.RefreshUntil) {
			delete(g.saved.Grants, id)
			g.dropDeviceLocked(id)
		} else {
			inUse[grant.Client] = true
		}
	}
	for key, d := range s.devices {
		if strings.HasPrefix(key, grantKey) && g.saved.Grants[d.ID] == nil {
			g.dropDeviceLocked(d.ID)
		}
	}
	for _, request := range g.requests {
		inUse[request.client] = true
	}
	for id, client := range g.saved.Clients {
		if !inUse[id] && now.After(client.Used.Add(refreshWindow)) {
			delete(g.saved.Clients, id)
		}
	}
	for len(g.saved.Clients) >= maxOAuthClients {
		oldest := ""
		for id, client := range g.saved.Clients {
			if !inUse[id] && (oldest == "" || client.Used.Before(g.saved.Clients[oldest].Used)) {
				oldest = id
			}
		}
		if oldest == "" {
			return
		}
		delete(g.saved.Clients, oldest)
	}
}

func (g *agentGate) dropDeviceLocked(id string) {
	s := g.desk.Server
	delete(s.devices, grantKey+id)
	if err := s.saveRevocationLocked(grantKey + id); err != nil {
		log.Printf("could not save a removed agent: %v", err)
	}
}

// fixer accepts a saved fixer token or an access token from the sign-in below.
func (g *agentGate) fixer(token string) bool {
	s := g.desk.Server
	if s.identity(token).Role == "fixer" {
		return true
	}
	id, _, ok := strings.Cut(token, ".")
	if !ok {
		return false
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	grant := g.saved.Grants[id]
	if grant == nil || !time.Now().Before(grant.AccessUntil) || subtle.ConstantTimeCompare([]byte(digest(token)), []byte(grant.Access)) != 1 {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	d, ok := s.devices[grantKey+id]
	if !ok || d.Role != "fixer" {
		return false
	}
	d.LastSeen = time.Now().UTC().Format(time.RFC3339Nano)
	s.devices[grantKey+id] = d
	return true
}

func oauthFail(w http.ResponseWriter, status int, code, description string) {
	respond(w, status, object{"error": code, "error_description": description})
}

func redirectable(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || len(raw) > 1024 || !plain(raw, 1024) || strings.ContainsAny(raw, " \\#") || u.User != nil || u.Hostname() == "" || u.Opaque != "" {
		return false
	}
	return u.Scheme == "https" || u.Scheme == "http" && localHost(u.Hostname())
}

func localHost(host string) bool { return host == "localhost" || net.ParseIP(host).IsLoopback() }

func (g *agentGate) register(w http.ResponseWriter, r *http.Request, _ string) {
	if kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type")); kind != "application/json" {
		oauthFail(w, 400, "invalid_client_metadata", "Send application/json.")
		return
	}
	var in struct {
		Name      string   `json:"client_name"`
		Redirects []string `json:"redirect_uris"`
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<10))
	if err != nil || json.Unmarshal(data, &in) != nil {
		oauthFail(w, 400, "invalid_client_metadata", "Send one JSON object of up to 16 KB.")
		return
	}
	if len(in.Redirects) == 0 || len(in.Redirects) > 5 || slices.ContainsFunc(in.Redirects, func(uri string) bool { return !redirectable(uri) }) {
		oauthFail(w, 400, "invalid_redirect_uri", "Use one to five HTTPS or localhost addresses.")
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	now := time.Now()
	g.recent = slices.DeleteFunc(g.recent, func(at time.Time) bool { return now.Sub(at) > time.Minute })
	if len(g.recent) >= registrations {
		oauthFail(w, 429, "temporarily_unavailable", "Too many apps are registering. Try again in a minute.")
		return
	}
	g.recent = append(g.recent, now)
	g.tidy()
	if len(g.saved.Clients) >= maxOAuthClients {
		oauthFail(w, 429, "temporarily_unavailable", "Too many apps are connected.")
		return
	}
	id := store.Random(16)
	client := oauthClient{Name: appName(in.Name), Redirects: in.Redirects, Used: now}
	g.saved.Clients[id] = client
	if err := g.save(); err != nil {
		delete(g.saved.Clients, id)
		oauthFail(w, 500, "server_error", "Could not save the app.")
		return
	}
	respond(w, 201, object{
		"client_id": id, "client_id_issued_at": now.Unix(), "client_name": client.Name, "redirect_uris": client.Redirects,
		"grant_types": []string{"authorization_code", "refresh_token"}, "response_types": []string{"code"},
		"token_endpoint_auth_method": "none", "scope": fixScope,
	})
}

// appName leaves no room for a name that looks like an address. The page and
// the approval show the real one beside it.
func appName(raw string) string {
	name := strings.Join(strings.Fields(strings.Map(func(r rune) rune {
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == '-' {
			return r
		}
		return ' '
	}, raw)), " ")
	if runes := []rune(name); len(runes) > 40 {
		name = string(runes[:40])
	}
	if name == "" {
		return "Agent"
	}
	return name
}

var (
	pkceChallenge = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
	pkceVerifier  = regexp.MustCompile(`^[A-Za-z0-9._~-]{43,128}$`)
)

// once returns a parameter that must not repeat, so two readers of the same
// request cannot disagree about it.
func once(values url.Values, names ...string) bool {
	return !slices.ContainsFunc(names, func(name string) bool { return len(values[name]) > 1 })
}

func sameResource(raw, origin string) bool {
	return raw == "" || strings.EqualFold(strings.TrimSuffix(raw, "/"), origin+"/mcp")
}

func (g *agentGate) authorize(w http.ResponseWriter, r *http.Request, origin string) {
	q, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil || len(r.URL.RawQuery) > 8192 || !once(q, "client_id", "redirect_uri", "state", "response_type", "code_challenge", "code_challenge_method", "resource", "scope") {
		g.page(w, 400, notice{Title: "This link is not valid", Text: "Go back to the app and connect again."})
		return
	}
	if dest := r.Header.Get("Sec-Fetch-Dest"); dest != "" && dest != "document" {
		g.page(w, 400, notice{Title: "Open this in its own window", Text: "Mailcatcher does not work inside another page."})
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	g.tidy()
	id, redirect := q.Get("client_id"), q.Get("redirect_uri")
	client, ok := g.saved.Clients[id]
	// Never redirect to an address the app did not register.
	if !ok || !slices.Contains(client.Redirects, redirect) {
		g.page(w, 400, notice{Title: "Mailcatcher does not know this app", Text: "Remove Mailcatcher from the app, then add it again."})
		return
	}
	state := q.Get("state")
	target, _ := url.Parse(redirect)
	refuse := func(code, description string) {
		// Anyone can register an app, so a link that fails at once must not
		// bounce a person to an address they never saw.
		if !localHost(target.Hostname()) && !slices.Contains(agentOrigins, target.Scheme+"://"+target.Host) {
			g.page(w, 400, notice{Title: "Mailcatcher could not connect this app", Text: description})
			return
		}
		finishRedirect(w, r, redirect, origin, url.Values{"error": {code}, "error_description": {description}, "state": {state}})
	}
	switch {
	case len(state) > 2048:
		refuse("invalid_request", "The state is too long.")
		return
	case q.Get("response_type") != "code":
		refuse("unsupported_response_type", "Use response_type=code.")
		return
	case q.Get("code_challenge_method") != "S256" || !pkceChallenge.MatchString(q.Get("code_challenge")):
		refuse("invalid_request", "PKCE with S256 is required.")
		return
	case !sameResource(q.Get("resource"), origin):
		refuse("invalid_target", "This server only protects "+origin+"/mcp.")
		return
	}
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	if err != nil {
		refuse("server_error", "No code is available.")
		return
	}
	// The secret is never shown to anyone, so /v1/pair cannot collect a token
	// for this request.
	pair := &pairing{
		ID: store.Random(16), Name: client.Name + " (" + target.Hostname() + ")", Role: "fixer",
		Code: fmt.Sprintf("%06d", n), secret: store.Random(32), until: time.Now().Add(requestWindow),
	}
	s := g.desk.Server
	s.mu.Lock()
	s.expireLocked()
	full := len(g.requests) >= maxAgentRequests || len(s.requests) >= 32 || s.fixersLocked() >= maxFixers
	if !full {
		s.requests[pair.ID] = pair
	}
	s.mu.Unlock()
	if full {
		refuse("temporarily_unavailable", "Too many agents are connected or waiting for approval.")
		return
	}
	// Tie the request to this browser. Someone who only has the address of the
	// waiting page cannot collect the approval.
	cookie := store.Random(32)
	g.requests[pair.ID] = &agentRequest{pair: pair, client: id, redirect: redirect, state: state, challenge: q.Get("code_challenge"), browser: digest(cookie)}
	http.SetCookie(w, &http.Cookie{
		Name: "mcatch_" + pair.ID, Value: cookie, Path: "/oauth/request/" + pair.ID, MaxAge: int(requestWindow / time.Second),
		HttpOnly: true, Secure: strings.HasPrefix(origin, "https://"), SameSite: http.SameSiteLaxMode,
	})
	http.Redirect(w, r, "/oauth/request/"+pair.ID, http.StatusSeeOther)
}

// finishRedirect sends the browser back to a registered address. The issuer
// lets the app reject an answer from a different server.
func finishRedirect(w http.ResponseWriter, r *http.Request, redirect, origin string, answer url.Values) {
	u, err := url.Parse(redirect)
	if err != nil {
		fail(w, 400, "invalid redirect")
		return
	}
	if answer.Get("state") == "" {
		answer.Del("state")
	}
	answer.Set("iss", origin)
	if u.RawQuery != "" {
		u.RawQuery += "&"
	}
	u.RawQuery += answer.Encode()
	w.Header().Set("Referrer-Policy", "no-referrer")
	http.Redirect(w, r, u.String(), http.StatusFound)
}

// await shows the code until someone approves the same request in the app. The
// page has no way to approve itself.
func (g *agentGate) await(w http.ResponseWriter, r *http.Request, origin string) {
	id := r.PathValue("id")
	g.mu.Lock()
	defer g.mu.Unlock()
	request := g.requests[id]
	cookie, err := r.Cookie("mcatch_" + id)
	if request == nil || err != nil || subtle.ConstantTimeCompare([]byte(digest(cookie.Value)), []byte(request.browser)) != 1 {
		g.page(w, 404, notice{Title: "This request has ended", Text: "Go back to the app and connect again. Only the browser that started a request can finish it."})
		return
	}
	s := g.desk.Server
	s.mu.Lock()
	approved, ended := request.pair.approved, !time.Now().Before(request.pair.until)
	if approved || ended {
		delete(s.requests, id)
	}
	s.mu.Unlock()
	switch {
	case approved:
		delete(g.requests, id)
		code := store.Random(32)
		g.codes[digest(code)] = &agentCode{
			client: request.client, redirect: request.redirect, challenge: request.challenge,
			id: id, name: request.pair.Name, until: time.Now().Add(codeWindow),
		}
		finishRedirect(w, r, request.redirect, origin, url.Values{"code": {code}, "state": {request.state}})
	case ended:
		delete(g.requests, id)
		finishRedirect(w, r, request.redirect, origin, url.Values{"error": {"access_denied"}, "error_description": {"Nobody approved the request in time."}, "state": {request.state}})
	default:
		target, _ := url.Parse(request.redirect)
		g.page(w, 200, notice{
			Title: request.pair.Name + " wants to read your fix requests",
			Code:  request.pair.Code[:3] + " " + request.pair.Code[3:],
			Host:  target.Host, Local: localHost(target.Hostname()),
		})
	}
}

func (g *agentGate) token(w http.ResponseWriter, r *http.Request, origin string) {
	w.Header().Set("Pragma", "no-cache")
	if kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type")); kind != "application/x-www-form-urlencoded" {
		oauthFail(w, 400, "invalid_request", "Send application/x-www-form-urlencoded.")
		return
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 8192))
	form, parseErr := url.ParseQuery(string(data))
	if err != nil || parseErr != nil || !once(form, "grant_type", "code", "client_id", "redirect_uri", "code_verifier", "refresh_token", "resource", "scope") {
		oauthFail(w, 400, "invalid_request", "The form is not valid.")
		return
	}
	if !sameResource(form.Get("resource"), origin) {
		oauthFail(w, 400, "invalid_target", "This server only protects "+origin+"/mcp.")
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	g.tidy()
	if _, ok := g.saved.Clients[form.Get("client_id")]; !ok {
		oauthFail(w, 401, "invalid_client", "Register the app again.")
		return
	}
	var id string
	switch form.Get("grant_type") {
	case "authorization_code":
		id, err = g.redeem(form)
	case "refresh_token":
		id, err = g.renew(form)
	default:
		oauthFail(w, 400, "unsupported_grant_type", "Use authorization_code or refresh_token.")
		return
	}
	if err != nil {
		oauthFail(w, 400, "invalid_grant", err.Error())
		return
	}
	access, refresh, err := g.issue(id)
	if err != nil {
		oauthFail(w, 500, "server_error", "Could not save the connection.")
		return
	}
	respond(w, 200, object{
		"access_token": access, "token_type": "Bearer", "expires_in": int(accessWindow / time.Second),
		"refresh_token": refresh, "scope": fixScope,
	})
}

var errCode = errors.New("The code is not valid. Connect again.")

// redeem gives a code one chance. A second use means it leaked, so whatever it
// produced ends too.
func (g *agentGate) redeem(form url.Values) (string, error) {
	code := g.codes[digest(form.Get("code"))]
	if code == nil {
		return "", errCode
	}
	if code.used {
		g.revoke(code.id)
		return "", errCode
	}
	code.used = true
	verifier := form.Get("code_verifier")
	sum := sha256.Sum256([]byte(verifier))
	// OAuth 2.1 drops redirect_uri here, so check it only when it was sent.
	if !time.Now().Before(code.until) || form.Get("client_id") != code.client ||
		form.Has("redirect_uri") && form.Get("redirect_uri") != code.redirect || !pkceVerifier.MatchString(verifier) ||
		subtle.ConstantTimeCompare([]byte(base64.RawURLEncoding.EncodeToString(sum[:])), []byte(code.challenge)) != 1 {
		return "", errCode
	}
	s := g.desk.Server
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.fixersLocked() >= maxFixers {
		return "", errors.New("Too many agents are connected.")
	}
	s.devices[grantKey+code.id] = Device{ID: code.id, Name: code.name, Role: "fixer"}
	if err := s.db.Save("devices", s.devices); err != nil {
		delete(s.devices, grantKey+code.id)
		return "", errors.New("Could not save the connection.")
	}
	g.saved.Grants[code.id] = &oauthGrant{Client: code.client, Secret: store.Random(32)}
	return code.id, nil
}

func (grant *oauthGrant) refreshToken(id string, turn int) string {
	mac := hmac.New(sha256.New, []byte(grant.Secret))
	fmt.Fprintf(mac, "refresh %s %d", id, turn)
	return id + "." + strconv.Itoa(turn) + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

var errRefresh = errors.New("This connection has ended. Connect again.")

// renew accepts each refresh token once. An older one that this server did sign
// means two parties hold the connection, so neither keeps it.
func (g *agentGate) renew(form url.Values) (string, error) {
	token := form.Get("refresh_token")
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return "", errRefresh
	}
	id := parts[0]
	grant := g.saved.Grants[id]
	turn, err := strconv.Atoi(parts[1])
	if err != nil || grant == nil || subtle.ConstantTimeCompare([]byte(token), []byte(grant.refreshToken(id, turn))) != 1 {
		return "", errRefresh
	}
	if turn != grant.Turn || form.Get("client_id") != grant.Client {
		g.revoke(id)
		return "", errRefresh
	}
	return id, nil
}

func (g *agentGate) issue(id string) (access, refresh string, err error) {
	grant, now := g.saved.Grants[id], time.Now()
	previous := *grant
	access = id + "." + store.Random(32)
	grant.Turn++
	grant.Access, grant.AccessUntil, grant.RefreshUntil = digest(access), now.Add(accessWindow), now.Add(refreshWindow)
	client := g.saved.Clients[grant.Client]
	client.Used = now
	g.saved.Clients[grant.Client] = client
	if err = g.save(); err != nil {
		*grant = previous
		return "", "", err
	}
	return access, grant.refreshToken(id, grant.Turn), nil
}

func (g *agentGate) revoke(id string) {
	delete(g.saved.Grants, id)
	if err := g.save(); err != nil {
		log.Printf("could not save an ended agent connection: %v", err)
	}
	s := g.desk.Server
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.devices[grantKey+id]; ok {
		g.dropDeviceLocked(id)
	}
}

type notice struct {
	Title, Text, Code, Host string
	Local                   bool
	Style                   template.CSS
}

const pageStyle = `:root{color-scheme:light dark}body{font:16px/1.5 -apple-system,system-ui,sans-serif;max-width:34rem;margin:12vh auto;padding:0 1.5rem}h1{font-size:1.4rem;line-height:1.3;overflow-wrap:anywhere}h2{font-size:1rem;margin:1.5rem 0 .25rem}ul{margin:0;padding-left:1.2rem}.code{font:600 2.6rem/1.2 ui-monospace,monospace;letter-spacing:.08em;margin:1rem 0}.warn{border-left:3px solid #c77700;padding-left:.75rem}`

var (
	pagePolicy = func() string {
		sum := sha256.Sum256([]byte(pageStyle))
		return "default-src 'none'; style-src 'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
	}()
	agentPage = template.Must(template.New("page").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
{{if .Code}}<meta http-equiv="refresh" content="3">{{end}}<title>Mailcatcher</title><style>{{.Style}}</style></head><body>
<h1>{{.Title}}</h1>
{{if .Code}}<p>To allow this, open Mailcatcher on a paired device and go to Devices. Approve the request only if it shows this code.</p>
<p class="code">{{.Code}}</p>
{{if .Local}}<p class="warn">Access goes to a program on this computer, at {{.Host}}. Approve only if you started it yourself just now.</p>{{else}}<p>Access goes to {{.Host}}.</p>{{end}}
<h2>It will be able to read</h2>
<ul><li>Every fix request, now and later: your comments, the pictures and the parts you chose</li>
<li>Each email a fix request points to: subject, addresses, text and layout, including names in it</li></ul>
<h2>It will be able to change</h2>
<ul><li>The status and reply on a fix request</li></ul>
<h2>It will not see</h2>
<ul><li>Your inbox or any other email</li><li>Projects, devices and test runs</li><li>Working links, sign-in codes, attachment contents or the original source of an email</li></ul>
<p>This page continues by itself after you approve. The request ends in five minutes. If you did not start this, close the page and do not approve it.</p>
{{else}}<p>{{.Text}}</p>{{end}}</body></html>
`))
)

func (g *agentGate) page(w http.ResponseWriter, status int, n notice) {
	n.Style = pageStyle
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Content-Security-Policy", pagePolicy)
	h.Set("X-Frame-Options", "DENY")
	h.Set("Referrer-Policy", "no-referrer")
	w.WriteHeader(status)
	if err := agentPage.Execute(w, n); err != nil {
		log.Printf("agent approval page: %v", err)
	}
}

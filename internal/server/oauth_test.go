package server

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"html"
	"io"
	"maps"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/store"
)

const (
	claudeCallback = "https://claude.ai/api/mcp/auth_callback"
	verifier       = "a-long-enough-verifier-0123456789-0123456789"
)

func challengeFor(verifier string) string {
	sum := sha256.Sum256([]byte(verifier))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

// app plays a connector and the browser it opened.
type app struct {
	*instance
	id, callback string
	cookies      []*http.Cookie
}

func (a *app) do(t *testing.T, method, target, kind, body string) (*http.Response, string) {
	t.Helper()
	if strings.HasPrefix(target, "/") {
		target = a.url + target
	}
	r, err := http.NewRequestWithContext(t.Context(), method, target, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if kind != "" {
		r.Header.Set("Content-Type", kind)
	} else {
		r.Header.Set("Sec-Fetch-Site", "cross-site")
		r.Header.Set("Sec-Fetch-Dest", "document")
	}
	for _, c := range a.cookies {
		if strings.HasPrefix(r.URL.Path, c.Path) {
			r.AddCookie(c)
		}
	}
	res, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	a.cookies = append(a.cookies, res.Cookies()...)
	data, _ := io.ReadAll(res.Body)
	return res, string(data)
}

func register(t *testing.T, relay *instance, name, callback string) *app {
	t.Helper()
	a := &app{instance: relay, callback: callback}
	body, _ := json.Marshal(object{"client_name": name, "redirect_uris": []string{callback}, "token_endpoint_auth_method": "none", "application_type": "web"})
	res, text := a.do(t, "POST", "/oauth/register", "application/json", string(body))
	var reply struct {
		ID string `json:"client_id"`
	}
	if json.Unmarshal([]byte(text), &reply); res.StatusCode != 201 || reply.ID == "" {
		t.Fatal(res.StatusCode, text)
	}
	a.id = reply.ID
	return a
}

func (a *app) params() url.Values {
	return url.Values{
		"response_type": {"code"}, "client_id": {a.id}, "redirect_uri": {a.callback}, "state": {"s&=1"}, "scope": {"fixes"},
		"code_challenge": {challengeFor(verifier)}, "code_challenge_method": {"S256"}, "resource": {a.url + "/mcp"},
	}
}

// begin opens the sign-in and returns the address of the waiting page.
func (a *app) begin(t *testing.T) string {
	t.Helper()
	res, text := a.do(t, "GET", "/oauth/authorize?"+a.params().Encode(), "", "")
	if res.StatusCode != 303 {
		t.Fatal(res.StatusCode, text)
	}
	return res.Header.Get("Location")
}

// callbackFrom follows one redirect to the app and checks who sent it.
func (a *app) answer(t *testing.T, res *http.Response) url.Values {
	t.Helper()
	target, err := url.Parse(res.Header.Get("Location"))
	if err != nil || res.StatusCode != 302 || !strings.HasPrefix(target.String(), a.callback) {
		t.Fatal("no redirect to the app", res.StatusCode, target)
	}
	q := target.Query()
	if q.Get("iss") != a.url || q.Get("state") != "s&=1" {
		t.Fatal("missing issuer or state", q)
	}
	return q
}

func (a *app) approve(t *testing.T, page, reader string) string {
	t.Helper()
	a.request(t, "POST", "pair/"+strings.TrimPrefix(page, "/oauth/request/")+"/approve", reader, object{}, 200, nil)
	res, _ := a.do(t, "GET", page, "", "")
	code := a.answer(t, res).Get("code")
	if code == "" {
		t.Fatal("approved without a code")
	}
	return code
}

type tokens struct {
	Access  string `json:"access_token"`
	Refresh string `json:"refresh_token"`
	Type    string `json:"token_type"`
	Expires int    `json:"expires_in"`
	Error   string `json:"error"`
}

func (a *app) token(t *testing.T, form url.Values) (out tokens) {
	t.Helper()
	res, text := a.do(t, "POST", "/oauth/token", "application/x-www-form-urlencoded", form.Encode())
	if json.Unmarshal([]byte(text), &out) != nil || (res.StatusCode == 200) != (out.Error == "") || !strings.Contains(res.Header.Get("Cache-Control"), "no-store") {
		t.Fatal(res.StatusCode, text)
	}
	return out
}

func (a *app) redeem(code string) url.Values {
	return url.Values{"grant_type": {"authorization_code"}, "client_id": {a.id}, "code": {code}, "redirect_uri": {a.callback}, "code_verifier": {verifier}, "resource": {a.url + "/mcp"}}
}

func (a *app) refresh(token string) url.Values {
	return url.Values{"grant_type": {"refresh_token"}, "client_id": {a.id}, "refresh_token": {token}, "resource": {a.url + "/mcp"}}
}

func (a *app) works(t *testing.T, token string) bool {
	t.Helper()
	body := `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`
	return a.post(t, token, body, map[string]string{"MCP-Protocol-Version": "2025-11-25"}).Status == 200
}

func TestOAuthFlow(t *testing.T) {
	relay := openRelay(t)
	reader := relay.pair(t, "reader").Token

	// Discover everything from the first refusal, as a connector does.
	refused := relay.post(t, "", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, nil)
	link := regexp.MustCompile(`resource_metadata="([^"]+)"`).FindStringSubmatch(refused.Header.Get("WWW-Authenticate"))
	if refused.Status != 401 || link == nil {
		t.Fatal("no way to discover sign-in")
	}
	a := &app{instance: relay}
	var resource struct {
		Resource string
		Servers  []string `json:"authorization_servers"`
	}
	_, text := a.do(t, "GET", link[1], "", "")
	if json.Unmarshal([]byte(text), &resource); resource.Resource != relay.url+"/mcp" || !slices.Equal(resource.Servers, []string{relay.url}) {
		t.Fatal(text)
	}
	var server struct {
		Issuer, Error string
		Register      string   `json:"registration_endpoint"`
		Methods       []string `json:"code_challenge_methods_supported"`
		Issues        bool     `json:"authorization_response_iss_parameter_supported"`
	}
	_, text = a.do(t, "GET", "/.well-known/oauth-authorization-server", "", "")
	if json.Unmarshal([]byte(text), &server); server.Issuer != relay.url || server.Register != relay.url+"/oauth/register" || !slices.Equal(server.Methods, []string{"S256"}) || !server.Issues {
		t.Fatal(text)
	}

	a = register(t, relay, `Claude <b>`, claudeCallback)
	page := a.begin(t)
	res, text := a.do(t, "GET", page, "", "")
	policy := res.Header.Get("Content-Security-Policy")
	style := regexp.MustCompile(`(?s)<style>(.*?)</style>`).FindStringSubmatch(text)
	sum := sha256.Sum256([]byte(html.UnescapeString(style[1])))
	if !strings.Contains(policy, "default-src 'none'") || !strings.Contains(policy, "frame-ancestors 'none'") || !strings.Contains(policy, base64.StdEncoding.EncodeToString(sum[:])) ||
		strings.Contains(text, "<script") || strings.Contains(text, "<form") || strings.Contains(text, "<b>") {
		t.Fatal("unsafe approval page", policy)
	}
	var waiting struct{ Requests []pairing }
	relay.request(t, "GET", "pair", reader, nil, 200, &waiting)
	if len(waiting.Requests) != 1 {
		t.Fatal("the reader has nothing to approve")
	}
	pair := waiting.Requests[0]
	if pair.Role != "fixer" || pair.Name != "Claude b (claude.ai)" || !strings.Contains(text, pair.Code[:3]+" "+pair.Code[3:]) || !strings.Contains(text, "claude.ai") {
		t.Fatal("the page and the app must show the same request", pair.Name, pair.Role)
	}
	// Before approval, and for any other browser, there is nothing to collect.
	if res.StatusCode != 200 || len(relay.devicesNamed(t, pair.Name)) != 0 {
		t.Fatal("an unapproved request got something")
	}
	relay.request(t, "GET", "pair/"+pair.ID, "", nil, 404, nil)
	code := a.approve(t, page, reader)
	stranger := &app{instance: relay}
	if res, _ := stranger.do(t, "GET", page, "", ""); res.StatusCode != 404 {
		t.Fatal("another browser reached the request")
	}

	first := a.token(t, a.redeem(code))
	if first.Type != "Bearer" || first.Expires <= 0 || first.Expires > 3600 || !a.works(t, first.Access) {
		t.Fatal("no working access", first.Error)
	}
	if len(relay.devicesNamed(t, pair.Name)) != 1 {
		t.Fatal("the agent is not listed as a device")
	}
	// The access token is for /mcp only.
	for _, path := range []string{"fixes", "messages", "status", "devices"} {
		relay.request(t, "GET", path, first.Access, nil, 401, nil)
	}
	if a.works(t, first.Refresh) {
		t.Fatal("a refresh token opened /mcp")
	}

	second := a.token(t, a.refresh(first.Refresh))
	if second.Refresh == first.Refresh || a.works(t, first.Access) || !a.works(t, second.Access) {
		t.Fatal("refresh did not rotate", second.Error)
	}

	// The connection survives a restart.
	cfg := relay.cfg
	cfg.HTTP = relay.Address()
	relay.stop()
	relay = start(t, cfg)
	a.instance = relay
	if !a.works(t, second.Access) {
		t.Fatal("restart lost the connection")
	}
	if forged := a.token(t, a.refresh(strings.Split(second.Refresh, ".")[0]+".1.forged")); forged.Error != "invalid_grant" || !a.works(t, second.Access) {
		t.Fatal("a forged token must be refused without ending the connection")
	}
	if reused := a.token(t, a.refresh(first.Refresh)); reused.Error != "invalid_grant" || a.works(t, second.Access) || len(relay.devicesNamed(t, pair.Name)) != 0 {
		t.Fatal("a reused refresh token must end the connection")
	}
	if after := a.token(t, a.refresh(second.Refresh)); after.Error != "invalid_grant" {
		t.Fatal("an ended connection still renews")
	}
}

func (i *instance) devicesNamed(t *testing.T, name string) (found []Device) {
	t.Helper()
	var list struct{ Devices []Device }
	i.request(t, "GET", "devices", i.owner, nil, 200, &list)
	return slices.DeleteFunc(list.Devices, func(d Device) bool { return d.Name != name })
}

func TestOAuthRevocation(t *testing.T) {
	relay := openRelay(t)
	a := register(t, relay, "Claude", claudeCallback)
	got := a.token(t, a.redeem(a.approve(t, a.begin(t), relay.owner)))
	d := relay.devicesNamed(t, "Claude (claude.ai)")
	if len(d) != 1 || d[0].Role != "fixer" || !a.works(t, got.Access) {
		t.Fatal("expected one agent", d)
	}
	relay.request(t, "DELETE", "devices/"+d[0].ID, relay.owner, nil, 200, nil)
	if a.works(t, got.Access) || a.token(t, a.refresh(got.Refresh)).Error != "invalid_grant" {
		t.Fatal("tokens outlived the device")
	}
}

func TestOAuthRefusesBadCodes(t *testing.T) {
	relay := openRelay(t)
	a := register(t, relay, "ChatGPT", "https://chatgpt.com/connector_platform_oauth_redirect")
	other := register(t, relay, "Other", claudeCallback)
	for name, spoil := range map[string]func(url.Values){
		"wrong verifier": func(q url.Values) { q.Set("code_verifier", strings.Repeat("x", 43)) },
		"no verifier":    func(q url.Values) { q.Del("code_verifier") },
		"redirect":       func(q url.Values) { q.Set("redirect_uri", claudeCallback) },
		"other app":      func(q url.Values) { q.Set("client_id", other.id) },
	} {
		code := a.approve(t, a.begin(t), relay.owner)
		form := a.redeem(code)
		spoil(form)
		if got := a.token(t, form); got.Error != "invalid_grant" {
			t.Fatal(name, "accepted")
		}
		// A failed try uses up the code.
		if got := a.token(t, a.redeem(code)); got.Error != "invalid_grant" {
			t.Fatal(name, "left the code usable")
		}
	}
	if len(relay.devicesNamed(t, "ChatGPT (chatgpt.com)")) != 0 {
		t.Fatal("a refused code created a device")
	}

	code := a.approve(t, a.begin(t), relay.owner)
	got := a.token(t, a.redeem(code))
	if !a.works(t, got.Access) {
		t.Fatal("no access")
	}
	if replay := a.token(t, a.redeem(code)); replay.Error != "invalid_grant" || a.works(t, got.Access) {
		t.Fatal("a replayed code must end what it started")
	}

	form := a.redeem("x")
	form.Set("resource", "https://elsewhere.example.test/mcp")
	if got := a.token(t, form); got.Error != "invalid_target" {
		t.Fatal(got.Error)
	}
	form = a.redeem("x")
	form.Set("client_id", "unknown")
	if got := a.token(t, form); got.Error != "invalid_client" {
		t.Fatal(got.Error)
	}
	form = a.redeem("x")
	form.Add("code", "y")
	if got := a.token(t, form); got.Error != "invalid_request" {
		t.Fatal(got.Error)
	}
	if got := a.token(t, url.Values{"grant_type": {"client_credentials"}, "client_id": {a.id}}); got.Error != "unsupported_grant_type" {
		t.Fatal(got.Error)
	}
}

func TestOAuthAuthorizeChecks(t *testing.T) {
	relay := openRelay(t)
	a := register(t, relay, "Claude", claudeCallback)
	open := func(change func(url.Values)) (*http.Response, string) {
		q := a.params()
		change(q)
		return a.do(t, "GET", "/oauth/authorize?"+q.Encode(), "", "")
	}
	for name, change := range map[string]func(url.Values){
		"other host":     func(q url.Values) { q.Set("redirect_uri", "https://evil.example.test/cb") },
		"longer path":    func(q url.Values) { q.Set("redirect_uri", claudeCallback+"/x") },
		"added query":    func(q url.Values) { q.Set("redirect_uri", claudeCallback+"?x=1") },
		"no redirect":    func(q url.Values) { q.Del("redirect_uri") },
		"two redirects":  func(q url.Values) { q.Add("redirect_uri", "https://evil.example.test/cb") },
		"unknown client": func(q url.Values) { q.Set("client_id", "nobody") },
	} {
		if res, _ := open(change); res.StatusCode != 400 || res.Header.Get("Location") != "" {
			t.Error(name, "was redirected", res.StatusCode)
		}
	}
	for want, change := range map[string]func(url.Values){
		"invalid_request":           func(q url.Values) { q.Set("code_challenge_method", "plain") },
		"unsupported_response_type": func(q url.Values) { q.Set("response_type", "token") },
		"invalid_target":            func(q url.Values) { q.Set("resource", "https://elsewhere.example.test") },
	} {
		res, _ := open(change)
		if got := a.answer(t, res).Get("error"); got != want {
			t.Error("got", got, "want", want)
		}
	}
	// A stranger's app cannot use an error to bounce a person to its site.
	evil := register(t, relay, "Evil", "https://evil.example.test/cb")
	q := evil.params()
	q.Set("response_type", "token")
	if res, _ := evil.do(t, "GET", "/oauth/authorize?"+q.Encode(), "", ""); res.StatusCode != 400 || res.Header.Get("Location") != "" {
		t.Fatal("open redirect")
	}

	page := a.begin(t)
	id := strings.TrimPrefix(page, "/oauth/request/")
	relay.mu.Lock()
	relay.requests[id].until = time.Now().Add(-time.Second)
	relay.mu.Unlock()
	relay.request(t, "POST", "pair/"+id+"/approve", relay.owner, object{}, 404, nil)
	res, _ := a.do(t, "GET", page, "", "")
	if got := a.answer(t, res); got.Get("error") != "access_denied" || got.Has("code") {
		t.Fatal("an unapproved request produced", got)
	}

	for range maxAgentRequests {
		a.begin(t)
	}
	res, _ = open(func(url.Values) {})
	if a.answer(t, res).Get("error") != "temporarily_unavailable" {
		t.Fatal("pending requests are not bounded")
	}
	if relay.pair(t, "reader").Token == "" {
		t.Fatal("agents used up every pairing slot")
	}
}

func TestOAuthRegistration(t *testing.T) {
	relay := openRelay(t)
	a := &app{instance: relay}
	for _, uri := range []string{"http://example.test/cb", "javascript:alert(1)", "cursor://cb", "https://user@example.test/cb", "https://example.test/cb#x", "https:///cb", "https://example.test/a b", "//example.test", ""} {
		body, _ := json.Marshal(object{"redirect_uris": []string{uri}})
		if res, _ := a.do(t, "POST", "/oauth/register", "application/json", string(body)); res.StatusCode != 400 {
			t.Error("registered", uri)
		}
	}
	for _, body := range []string{`{}`, `[]`, `{"redirect_uris":["` + strings.Repeat("a", 17<<10) + `"]}`, `{"redirect_uris":["https://a.test","https://b.test","https://c.test","https://d.test","https://e.test","https://f.test"]}`} {
		if res, _ := a.do(t, "POST", "/oauth/register", "application/json", body); res.StatusCode != 400 {
			t.Errorf("registered %.40s", body)
		}
	}
	local := register(t, relay, "Claude Code", "http://localhost:3118/callback")
	if _, text := local.do(t, "GET", local.begin(t), "", ""); !strings.Contains(text, "a program on this computer") {
		t.Fatal("no warning for a local program")
	}
	limited := false
	for range registrations + 1 {
		res, _ := a.do(t, "POST", "/oauth/register", "application/json", `{"redirect_uris":["https://a.example.test/cb"]}`)
		limited = limited || res.StatusCode == 429
	}
	if !limited {
		t.Fatal("registration has no rate limit")
	}

	// Full of apps nobody uses, the oldest one goes. A connected app stays.
	g := &agentGate{desk: &fixDesk{Server: relay.Server}, saved: oauthState{Clients: map[string]oauthClient{}, Grants: map[string]*oauthGrant{"g": {Client: "used", RefreshUntil: time.Now().Add(time.Hour)}}}}
	relay.mu.Lock()
	relay.devices[grantKey+"g"] = Device{ID: "g", Role: "fixer"}
	relay.mu.Unlock()
	g.saved.Clients["used"] = oauthClient{Used: time.Now().Add(-time.Hour)}
	for i := range maxOAuthClients - 1 {
		g.saved.Clients[store.Random(8)] = oauthClient{Used: time.Now().Add(-time.Duration(i) * time.Second)}
	}
	oldest := slices.SortedFunc(maps.Keys(g.saved.Clients), func(a, b string) int { return g.saved.Clients[a].Used.Compare(g.saved.Clients[b].Used) })[1]
	g.tidy()
	if _, ok := g.saved.Clients["used"]; !ok || len(g.saved.Clients) != maxOAuthClients-1 {
		t.Fatal("dropped a connected app or kept too many")
	}
	if _, ok := g.saved.Clients[oldest]; ok {
		t.Fatal("kept the oldest unused app")
	}
}

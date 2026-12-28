package server

import (
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"time"
)

// Kept separate from the notification integration. The sign-in service can
// review and approve individual requests but cannot poll them or list mail.
type webbuildrLink struct {
	Origin string `json:"origin"`
	Key    string `json:"key"`
}

const webbuildrWindow = 10 * time.Minute

func readWebbuildrLink(dir string) (*webbuildrLink, error) {
	path := filepath.Join(dir, "webbuildr-link.json")
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() > 4096 {
		return nil, errors.New("webbuildr-link.json must be a private file (mode 0600)")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var v webbuildrLink
	if json.Unmarshal(b, &v) != nil {
		return nil, errors.New("invalid Webbuildr link settings")
	}
	u, err := url.Parse(v.Origin)
	key, decodeErr := base64.RawURLEncoding.DecodeString(v.Key)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Hostname() == "" || v.Origin != "https://"+u.Host || len(key) != 32 || decodeErr != nil {
		return nil, errors.New("invalid Webbuildr sign-in origin or bridge key")
	}
	return &v, nil
}

func (s *Server) webbuildrPair(w http.ResponseWriter, r *http.Request) {
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	if s.link == nil || !net.ParseIP(host).IsLoopback() ||
		subtle.ConstantTimeCompare([]byte(bearer(r)), []byte(s.link.Key)) != 1 {
		fail(w, 403, "sign-in service required")
		return
	}
	var in struct{ Code string }
	if r.Method == http.MethodPost && !decode(w, r, &in, 512) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.requests[r.PathValue("id")]
	if p == nil || !p.webbuildr || p.approved || !time.Now().Before(p.until) {
		fail(w, 404, "link expired or already used")
		return
	}
	if r.Method == http.MethodGet {
		respond(w, 200, p)
		return
	}
	if in.Code != p.Code {
		fail(w, 403, "the codes do not match")
		return
	}
	p.approved = true
	respond(w, 200, object{"ok": true})
}

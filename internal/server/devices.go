package server

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"fmt"
	"maps"
	"math/big"
	"net/http"
	"slices"
	"strings"
	"time"
	"unicode"

	"mailcatcher/internal/store"
	"mailcatcher/internal/update"
)

type Device struct {
	ExpiredUploads int    `json:"expiredUploads"`
	ID             string `json:"id"`
	Name           string `json:"name"`
	Role           string `json:"role"`
	LastSeen       string `json:"lastSeen,omitempty"`
	LastSync       string `json:"lastSync,omitempty"`
	Pending        int    `json:"pending"`
}

func bearer(r *http.Request) string {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return ""
	}
	return token
}

func digest(token string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(token))) }
func (s *Server) identity(token string) Device {
	if token == "" {
		return Device{}
	}
	if subtle.ConstantTimeCompare([]byte(token), []byte(s.owner)) == 1 {
		return Device{Role: "owner"}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if run := s.runs[token]; run != nil && time.Now().Before(run.expiry) {
		return Device{Role: "agent", ID: run.id}
	}
	return s.devices[digest(token)]
}
func (s *Server) allow(roles string, handler func(http.ResponseWriter, *http.Request, Device)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		d := s.identity(bearer(r))
		if d.Role == "" {
			fail(w, 401, "device or run token required")
			return
		}
		if !slices.Contains(strings.Fields(roles), d.Role) && !(d.Role == "owner" && roles != "uploader") {
			fail(w, 403, "role not permitted")
			return
		}
		handler(w, r, d)
	}
}

type pairing struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Role     string `json:"role"`
	Code     string `json:"code"`
	secret   string
	until    time.Time
	approved bool
}

func (s *Server) requestPair(w http.ResponseWriter, r *http.Request) {
	var in struct{ Name, Role string }
	if !decode(w, r, &in, 4096) {
		return
	}
	in.Name = strings.TrimSpace(in.Name)
	if in.Name == "" || len(in.Name) > 128 || strings.ContainsFunc(in.Name, unicode.IsControl) || (in.Role != "reader" && !(in.Role == "uploader" && s.cfg.Relay)) {
		fail(w, 400, "invalid device name or role")
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.expireLocked()
	if len(s.requests) >= 32 {
		fail(w, 429, "too many pairing requests")
		return
	}
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	if err != nil {
		fail(w, 500, "code unavailable")
		return
	}
	p := &pairing{ID: store.Random(16), Name: in.Name, Role: in.Role, Code: fmt.Sprintf("%06d", n), secret: store.Random(32), until: time.Now().Add(2 * time.Minute)}
	s.requests[p.ID] = p
	respond(w, 201, object{"id": p.ID, "code": p.Code, "secret": p.secret})
}

func (s *Server) pendingPairs(w http.ResponseWriter, r *http.Request, _ Device) {
	s.mu.Lock()
	s.expireLocked()
	pending := []pairing{}
	for _, p := range s.requests {
		if !p.approved {
			pending = append(pending, *p)
		}
	}
	s.mu.Unlock()
	respond(w, 200, object{"requests": pending})
}
func (s *Server) approve(w http.ResponseWriter, r *http.Request, _ Device) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.requests[r.PathValue("id")]
	if p == nil || !time.Now().Before(p.until) {
		fail(w, 404, "pairing request expired")
		return
	}
	p.approved = true
	respond(w, 200, object{"ok": true})
}

func (s *Server) pollPair(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.requests[r.PathValue("id")]
	if p == nil || !time.Now().Before(p.until) || subtle.ConstantTimeCompare([]byte(bearer(r)), []byte(p.secret)) != 1 {
		fail(w, 404, "pairing request not found")
		return
	}
	if !p.approved {
		respond(w, 202, object{"state": "pending"})
		return
	}
	token := store.Random(32)
	key := digest(token)
	s.devices[key] = Device{ID: p.ID, Name: p.Name, Role: p.Role}
	if err := s.db.Save("devices", s.devices); err != nil {
		delete(s.devices, key)
		fail(w, 500, "could not grant access")
		return
	}
	delete(s.requests, p.ID)
	respond(w, 200, object{"state": "approved", "token": token})
}
func (s *Server) listDevices(w http.ResponseWriter, r *http.Request, _ Device) {
	s.mu.Lock()
	devices := slices.Collect(maps.Values(s.devices))
	s.mu.Unlock()
	if devices == nil {
		devices = []Device{}
	}
	respond(w, 200, object{"devices": devices})
}
func (s *Server) revoke(w http.ResponseWriter, r *http.Request, _ Device) {
	s.removeDevice(w, r.PathValue("id"))
}
func (s *Server) retireSelf(w http.ResponseWriter, r *http.Request, d Device) {
	s.removeDevice(w, d.ID)
}
func (s *Server) removeDevice(w http.ResponseWriter, id string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for key, d := range s.devices {
		if d.ID != id {
			continue
		}
		delete(s.devices, key)
		if err := s.saveRevocationLocked(key); err != nil {
			s.devices[key] = d
			fail(w, 500, "could not revoke access")
			return
		}
		respond(w, 200, object{"ok": true})
		return
	}
	fail(w, 404, "device not found")
}
func (s *Server) status(w http.ResponseWriter, r *http.Request, _ Device) {
	mode := "listener"
	workstations := []Device{}
	s.mu.Lock()
	activeRuns := len(s.runs)
	if s.cfg.Relay {
		mode = "relay"
		for _, d := range s.devices {
			if d.Role == "uploader" {
				workstations = append(workstations, d)
			}
		}
	}
	s.mu.Unlock()
	slices.SortFunc(workstations, func(a, b Device) int { return strings.Compare(a.Name, b.Name) })
	s.syncer.mu.RLock()
	state, origin := s.syncer.state, s.syncer.config.URL
	s.syncer.mu.RUnlock()
	if state == "" {
		state = "off"
	}
	retired, _ := s.db.Retirements()
	respond(w, 200, object{
		"version": update.Version, "activeRuns": activeRuns,
		"pendingRevocations": len(retired), "mode": mode, "name": s.cfg.Name,
		"smtp": s.SMTPAddress(), "relayState": state, "relayURL": origin,
		"expiredUploads": s.db.ExpiredUploads(), "pending": s.db.Pending(),
		"retentionHours": int(s.cfg.Retention.Hours()), "retentionSeconds": int64(s.cfg.Retention / time.Second),
		"workstations": workstations,
	})
}

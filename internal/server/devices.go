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
)

type Device struct {
	ExpiredUploads int    `json:"expiredUploads"`
	ID             string `json:"id"`
	Name           string `json:"name"`
	Role           string `json:"role"`
	LastSeen       string `json:"lastSeen,omitempty"`
	LastSync       string `json:"lastSync,omitempty"`
	Pending        int    `json:"pending"`
	// Report is missing for a reader and for a listener that predates it.
	*Report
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
	ID        string `json:"id"`
	Name      string `json:"name"`
	Role      string `json:"role"`
	Code      string `json:"code"`
	secret    string
	until     time.Time
	approved  bool
	webbuildr bool
}

func (s *Server) requestPair(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Name, Role string
		Webbuildr  bool
	}
	if !decode(w, r, &in, 4096) {
		return
	}
	if in.Webbuildr && s.link == nil {
		fail(w, 409, "Webbuildr sign-in is not configured for this fleet")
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
	result := object{"id": p.ID, "code": p.Code, "secret": p.secret}
	if in.Webbuildr {
		p.webbuildr = true
		p.until = time.Now().Add(webbuildrWindow)
		result["signIn"] = s.link.Origin + "/signin/?request=" + p.ID
	}
	s.requests[p.ID] = p
	respond(w, 201, result)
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
		s.dropCommandLocked(id)
		respond(w, 200, object{"ok": true})
		return
	}
	fail(w, 404, "device not found")
}
func (s *Server) status(w http.ResponseWriter, r *http.Request, current Device) {
	mode := "listener"
	workstations := []Device{}
	readers := []Device{}
	s.mu.Lock()
	activeRuns := len(s.runs)
	if s.cfg.Relay {
		mode = "relay"
		for key, d := range s.devices {
			switch d.Role {
			case "uploader":
				workstations = append(workstations, d)
			case "reader":
				if d.ID == current.ID {
					d.LastSeen = time.Now().UTC().Format(time.RFC3339Nano)
					s.devices[key] = d
				}
				readers = append(readers, d)
			}
		}
	}
	s.mu.Unlock()
	order := func(a, b Device) int {
		if a.Name == b.Name {
			return strings.Compare(a.ID, b.ID)
		}
		return strings.Compare(a.Name, b.Name)
	}
	slices.SortFunc(workstations, order)
	slices.SortFunc(readers, order)
	s.syncer.mu.RLock()
	state, upstream := s.syncer.state, s.syncer.config
	s.syncer.mu.RUnlock()
	if state == "" {
		state = "off"
	}
	retired, _ := s.db.Retirements()
	status := object{
		"version": s.cfg.version, "activeRuns": activeRuns,
		"pendingRevocations": len(retired), "mode": mode, "name": s.cfg.Name,
		"smtp": s.SMTPAddress(), "relayState": state, "relayURL": upstream.URL,
		"expiredUploads": s.db.ExpiredUploads(), "pending": s.db.Pending(),
		"retentionHours": int(s.db.Retention().Hours()), "retentionSeconds": int64(s.db.Retention() / time.Second),
		"workstations": workstations, "readers": readers, "deviceID": current.ID, "webbuildr": s.link != nil,
	}
	status["features"] = s.features()
	s.libraryStatus(status)
	if !s.cfg.Relay {
		status["uploaderID"] = upstream.DeviceID
		status["canToggleUploads"] = current.Role == "owner"
	}
	if r.URL.Query().Get("projects") == "1" {
		catalog, err := s.db.CatalogSince(r.URL.Query().Get("projectRevision"))
		if err != nil {
			fail(w, 500, "cannot read projects")
			return
		}
		status["projectRevision"] = catalog.Revision
		if catalog.Projects != nil {
			status["projectAssignments"] = catalog.Assignments
			status["projects"], status["projectSettings"] = catalog.Projects, catalog.Settings
		}
		status["savedIDs"], status["trashedIDs"] = catalog.Saved, catalog.Trashed
		if !s.cfg.Relay {
			status["projectSMTP"] = s.projectAddresses()
		}
	}
	respond(w, 200, status)
}

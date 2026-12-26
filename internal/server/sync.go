package server

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

type upstream struct{ URL, Token string }
type uploader struct {
	mu         sync.RWMutex
	config     upstream
	state      string
	generation uint64
	cancel     context.CancelFunc
}

func (s *Server) setState(generation uint64, state string) {
	s.syncer.mu.Lock()
	if generation == s.syncer.generation {
		s.syncer.state = state
	}
	s.syncer.mu.Unlock()
}
func (s *Server) notify() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

var client = &http.Client{Timeout: 25 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

func (u upstream) request(ctx context.Context, route string, body, out any) (int, error) {
	method := http.MethodGet
	var buf bytes.Buffer
	if body != nil {
		method = http.MethodPost
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			return 0, err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, u.URL+route, &buf)
	if err != nil {
		return 0, err
	}
	if u.Token != "" {
		req.Header.Set("Authorization", "Bearer "+u.Token)
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := client.Do(req)
	if err != nil {
		return 0, err
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		return res.StatusCode, errors.New("relay rejected request")
	}
	if out != nil {
		err = json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(out)
	} else {
		_, err = io.Copy(io.Discard, io.LimitReader(res.Body, 1<<20))
	}
	return res.StatusCode, err
}
func (s *Server) connect(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct{ URL, Name string }
	if !decode(w, r, &in, 4096) {
		return
	}
	if in.Name == "" {
		in.Name = s.cfg.Name
	}
	u, err := url.Parse(in.URL)
	if err != nil || u.User != nil || u.Hostname() == "" || (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" || !(u.Scheme == "https" || u.Scheme == "http" && net.ParseIP(u.Hostname()).IsLoopback()) {
		fail(w, 400, "use an HTTPS relay origin or a loopback IP")
		return
	}
	s.syncer.mu.Lock()
	if s.syncer.state == "pending" || (s.syncer.config.Token != "" && s.syncer.state != "revoked" && s.syncer.state != "expired") {
		s.syncer.mu.Unlock()
		fail(w, 409, "pairing already active")
		return
	}
	previous := s.syncer.state
	s.syncer.generation++
	generation := s.syncer.generation
	ctx, cancel := context.WithTimeout(s.ctx, 2*time.Minute)
	s.syncer.cancel = cancel
	s.syncer.state = "pending"
	s.syncer.mu.Unlock()
	var challenge struct{ ID, Secret, Code string }
	relay := upstream{URL: u.Scheme + "://" + u.Host}
	_, err = relay.request(ctx, "/v1/pair", object{"name": in.Name, "role": "uploader"}, &challenge)
	if err != nil || len(challenge.ID) != 22 || len(challenge.Code) != 6 || challenge.Secret == "" {
		cancel()
		s.setState(generation, previous)
		fail(w, 502, "could not request pairing on that relay")
		return
	}
	relay.Token = challenge.Secret
	s.wg.Go(func() {
		defer cancel()
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				s.setState(generation, "expired")
				return
			case <-ticker.C:
				var result struct{ State, Token string }
				status, err := relay.request(ctx, "/v1/pair/"+url.PathEscape(challenge.ID), nil, &result)
				if status == 404 {
					s.setState(generation, "expired")
					return
				}
				if err != nil || status != 200 || result.State != "approved" || result.Token == "" {
					continue
				}
				relay.Token = result.Token
				s.finishPair(relay, generation)
				return
			}
		}
	})
	respond(w, 200, object{"id": challenge.ID, "code": challenge.Code})
}

func (s *Server) finishPair(relay upstream, generation uint64) {
	s.syncer.mu.Lock()
	if s.syncer.generation == generation {
		if err := s.db.QueueAll(relay); err == nil {
			s.syncer.config = relay
			s.syncer.state = "connected"
			s.syncer.mu.Unlock()
			s.notify()
			return
		}
		s.syncer.state = "expired"
	}
	s.syncer.mu.Unlock()
	// The relay issued a token while the user cancelled, or we couldn't
	// persist this approval. Remove only that unused grant.
	if err := s.db.QueueRetirement(store.Retirement(relay)); err != nil {
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		defer cancel()
		_, _ = relay.request(ctx, "/v1/uploader/retire", object{}, nil)
		return
	}
	s.notifyRetirement()
}
func (s *Server) notifyRetirement() {
	select {
	case s.retire <- struct{}{}:
	default:
	}
}

func (s *Server) disconnect(w http.ResponseWriter, r *http.Request, _ Device) {
	s.syncer.mu.Lock()
	defer s.syncer.mu.Unlock()
	if err := s.db.Disconnect(); err != nil {
		fail(w, 500, "could not disconnect")
		return
	}
	s.syncer.generation++
	if s.syncer.cancel != nil {
		s.syncer.cancel()
	}
	s.syncer.config = upstream{}
	s.syncer.state = "off"
	s.notifyRetirement()
	respond(w, 200, object{"ok": true})
}

// Revocation is independent of the upload queue. A sleeping or unreachable
// former relay must not block sending to a newly paired one.
func (s *Server) retireLoop() {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for {
		pending, err := s.db.Retirements()
		if err == nil {
			for id, grant := range pending {
				if s.ctx.Err() != nil {
					return
				}
				ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
				status, err := upstream(grant).request(ctx, "/v1/uploader/retire", object{}, nil)
				cancel()
				if err == nil || status == http.StatusUnauthorized {
					_ = s.db.Retired(id)
				}
			}
		}
		select {
		case <-s.ctx.Done():
			return
		case <-ticker.C:
		case <-s.retire:
		}
	}
}

// Send the original bytes once. Derive all reader-visible HTML and inspection
// results again at the relay, even for an approved uploader.
type transfer struct {
	Origin                              string
	ID, Project, Run, RunName, MailFrom string
	Tags, RcptTo                        []string
	Raw                                 []byte
	CapturedAt                          time.Time
	Revision                            uint64
	SMTPMillis                          int64
}

func payload(p store.Pending) transfer {
	m := p.Message
	raw := m.SourceBytes
	if raw == nil {
		raw = []byte(m.Source)
	}
	return transfer{Origin: p.Origin, ID: m.ID, Project: m.Project, Run: m.Run, RunName: m.RunName, MailFrom: m.MailFrom, Tags: m.Tags, RcptTo: m.RcptTo, Raw: raw, CapturedAt: m.CapturedAt, Revision: p.Revision, SMTPMillis: m.SMTPMillis}
}
func (s *Server) syncLoop() {
	timer := time.NewTimer(0)
	defer timer.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-s.wake:
		case <-timer.C:
		}
		s.syncer.mu.Lock()
		relay, state, generation := s.syncer.config, s.syncer.state, s.syncer.generation
		if relay.Token == "" || state == "pending" || state == "revoked" || state == "expired" {
			s.syncer.mu.Unlock()
			continue
		}
		ctx, cancel := context.WithCancel(s.ctx)
		s.syncer.cancel = cancel
		s.syncer.mu.Unlock()
		status, err := s.drain(ctx, relay)
		cancel()
		switch {
		case status == 401 || status == 403:
			s.setState(generation, "revoked")
		case err != nil:
			s.setState(generation, "offline")
			timer.Reset(3 * time.Second)
		default:
			s.setState(generation, "connected")
			interval := 20 * time.Second
			s.mu.Lock()
			if len(s.runs) > 0 {
				interval = 3 * time.Second
			}
			s.mu.Unlock()
			timer.Reset(interval)
		}
	}
}

func (s *Server) drain(ctx context.Context, relay upstream) (int, error) {
	beat := func() (int, error) {
		var receipts map[string]string
		// Bound each batch so a stream of remote edits cannot delay uploads.
		for batch := 0; ; batch++ {
			var response struct{ Edits []store.TagEdit }
			body := object{"pending": s.db.Pending(), "expiredUploads": s.db.ExpiredUploads()}
			if len(receipts) > 0 {
				body["receipts"] = receipts
			}
			status, err := relay.request(ctx, "/v1/heartbeat", body, &response)
			if err != nil || len(response.Edits) == 0 || batch == 4 {
				return status, err
			}
			s.syncer.mu.RLock()
			if ctx.Err() != nil {
				s.syncer.mu.RUnlock()
				return 0, ctx.Err()
			}
			receipts, err = s.db.ApplyEdits(response.Edits)
			s.syncer.mu.RUnlock()
			if err != nil {
				return 0, err
			}
			if len(receipts) == 0 {
				return status, nil
			}
		}
	}
	// Report the backlog before a slow or interrupted upload. Update again
	// during large batches and after the final acknowledgement.
	if status, err := beat(); err != nil {
		return status, err
	}
	last := time.Now()
	after := ""
	dirty := false
	for ctx.Err() == nil {
		p, err := s.db.NextAfter(after)
		if errors.Is(err, store.ErrMissing) {
			break
		}
		if err != nil {
			return 0, err
		}
		if time.Since(last) >= 20*time.Second {
			if status, err := beat(); err != nil {
				return status, err
			}
			last = time.Now()
		}
		// Older relays reject unknown JSON fields. Keep the upload body
		// compatible while telling newer relays to suppress pairing history.
		route := "/v1/upload"
		if p.History {
			route += "?history=1"
		}
		code, err := relay.request(ctx, route, payload(p), nil)
		if err != nil && code != http.StatusGone {
			switch code {
			case 400, 409, 413, 422:
				// Keep this capture queued for a future retry. A rejected
				// record must not keep later captures off the phone.
				after = p.Message.ID
				continue
			}
			return code, err
		}
		s.syncer.mu.RLock()
		if ctx.Err() != nil {
			s.syncer.mu.RUnlock()
			return 0, ctx.Err()
		}
		err = s.db.Finish(p, code == http.StatusGone)
		s.syncer.mu.RUnlock()
		if err != nil {
			return 0, err
		}
		dirty = true
	}
	if dirty {
		return beat()
	}
	return 200, ctx.Err()
}
func (s *Server) upload(w http.ResponseWriter, r *http.Request, d Device) {
	var in transfer
	if !decode(w, r, &in, 24<<20) {
		return
	}
	suffix, ok := strings.CutPrefix(in.ID, fmt.Sprintf("%019d_", in.CapturedAt.UnixNano()))
	random, err := base64.RawURLEncoding.DecodeString(suffix)
	origin, originErr := base64.RawURLEncoding.DecodeString(in.Origin)
	if originErr != nil || len(origin) != 32 || !ok || err != nil || len(random) != 16 || len(in.Raw) > capture.MaxMessageBytes || len(in.RcptTo) > 100 || in.Revision == 0 || in.SMTPMillis < 0 || in.CapturedAt.After(time.Now().Add(5*time.Minute)) {
		fail(w, 400, "invalid capture")
		return
	}
	if !in.CapturedAt.After(time.Now().Add(-s.cfg.Retention)) {
		fail(w, http.StatusGone, "capture expired")
		return
	}
	tags, err := model.NormalizeTags(in.Tags)
	if err != nil {
		fail(w, 400, err.Error())
		return
	}
	m := capture.Parse(in.Raw, in.MailFrom, in.RcptTo)
	m.ID, m.CapturedAt, m.Workstation = in.ID, in.CapturedAt, d.Name
	m.Project, m.Run, m.RunName, m.Tags, m.SMTPMillis = in.Project, in.Run, in.RunName, tags, in.SMTPMillis
	created, err := s.db.ReceiveNew(m, digest(in.Origin), in.Revision, d.ID)
	if err != nil {
		if errors.Is(err, store.ErrConflict) {
			fail(w, 409, "different owner for this capture")
			return
		}
		fail(w, 500, "could not save capture")
		return
	}
	if created && r.URL.Query().Get("history") != "1" {
		s.queuePush(m.ID, m.CapturedAt)
	}
	respond(w, 200, object{"ok": true})
}
func (s *Server) heartbeat(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Pending, ExpiredUploads int
		Receipts                map[string]string
	}
	if !decode(w, r, &in, 8192) {
		return
	}
	key := digest(bearer(r))
	s.mu.Lock()
	defer s.mu.Unlock()
	d, ok := s.devices[key]
	if !ok {
		fail(w, 401, "device revoked")
		return
	}
	d.LastSeen = time.Now().UTC().Format(time.RFC3339Nano)
	d.Pending = in.Pending
	d.ExpiredUploads = in.ExpiredUploads
	if d.Pending == 0 {
		d.LastSync = d.LastSeen
	}
	s.devices[key] = d
	if err := s.db.Save("devices", s.devices); err != nil {
		fail(w, 500, "could not record last sync")
		return
	}
	edits, err := s.db.Edits(d.ID, in.Receipts)
	if err != nil {
		fail(w, 500, "could not read tag updates")
		return
	}
	respond(w, 200, object{"ok": true, "edits": edits})
}

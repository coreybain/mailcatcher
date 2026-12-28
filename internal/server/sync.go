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

type upstream struct {
	URL, Token string
	DeviceID   string
	Paused     bool
}
type uploader struct {
	mu         sync.RWMutex
	config     upstream
	state      string
	generation uint64
	cancel     context.CancelFunc
	commands   context.CancelFunc // stops waiting for or running a command
}

func (u *uploader) interrupt() {
	if u.cancel != nil {
		u.cancel()
	}
	if u.commands != nil {
		u.commands()
	}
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
	var in struct {
		URL, Name string
		Webbuildr bool
	}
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
	window := 2 * time.Minute
	if in.Webbuildr {
		window = webbuildrWindow
	}
	ctx, cancel := context.WithTimeout(s.ctx, window)
	s.syncer.cancel = cancel
	s.syncer.state = "pending"
	s.syncer.mu.Unlock()
	var challenge struct{ ID, Secret, Code, SignIn string }
	relay := upstream{URL: u.Scheme + "://" + u.Host}
	body := object{"name": in.Name, "role": "uploader"}
	if in.Webbuildr {
		body["webbuildr"] = true
	}
	_, err = relay.request(ctx, "/v1/pair", body, &challenge)
	reply := object{"id": challenge.ID, "code": challenge.Code}
	if in.Webbuildr {
		login, parseErr := url.Parse(challenge.SignIn)
		if parseErr != nil || login.User != nil || login.Scheme != "https" || login.Hostname() == "" || challenge.SignIn != "https://"+login.Host+"/signin/?request="+challenge.ID {
			err = errors.New("invalid Webbuildr sign-in URL")
		}
		reply["signIn"] = challenge.SignIn
	}
	if err != nil || len(challenge.ID) != 22 || len(challenge.Code) != 6 || challenge.Secret == "" {
		cancel()
		s.setState(generation, previous)
		fail(w, 502, "could not request pairing on that relay")
		return
	}
	relay.DeviceID = challenge.ID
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
	respond(w, 200, reply)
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
	if err := s.db.QueueRetirement(store.Retirement{URL: relay.URL, Token: relay.Token}); err != nil {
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

// Pausing retains the grant and the encrypted outbox. Only disconnect
// retires the grant and clears the queue.
func (s *Server) setUploads(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Enabled *bool `json:"enabled"`
	}
	if !decode(w, r, &in, 1024) {
		return
	}
	if in.Enabled == nil {
		fail(w, 400, "enabled is required")
		return
	}
	s.syncer.mu.Lock()
	defer s.syncer.mu.Unlock()
	next := s.syncer.config
	if next.Token == "" || s.syncer.state == "pending" || s.syncer.state == "revoked" || s.syncer.state == "expired" {
		fail(w, 409, "Pair this workstation for uploads first.")
		return
	}
	if next.Paused == *in.Enabled {
		next.Paused = !*in.Enabled
		if err := s.db.Save("upstream", next); err != nil {
			fail(w, 500, "Could not save the upload setting.")
			return
		}
		s.syncer.generation++
		s.syncer.interrupt()
		s.syncer.config = next
		s.syncer.state = "paused"
		if !next.Paused {
			s.syncer.state = "connecting"
			s.notify()
		}
	}
	respond(w, 200, object{"ok": true})
}

func (s *Server) disconnect(w http.ResponseWriter, r *http.Request, _ Device) {
	s.syncer.mu.Lock()
	defer s.syncer.mu.Unlock()
	if err := s.db.Disconnect(); err != nil {
		fail(w, 500, "could not disconnect")
		return
	}
	s.syncer.generation++
	s.syncer.interrupt()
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
				status, err := (upstream{URL: grant.URL, Token: grant.Token}).request(ctx, "/v1/uploader/retire", object{}, nil)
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
	RunNumber                           int `json:",omitempty"` // only for a relay that knows it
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
		if relay.Token == "" || relay.Paused || state == "pending" || state == "revoked" || state == "expired" {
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
		var receipts, markReceipts map[string]string
		// Bound each batch so a stream of remote edits cannot delay uploads.
		for batch := 0; ; batch++ {
			var response heartbeatReply
			body := object{"pending": s.db.Pending(), "expiredUploads": s.db.ExpiredUploads()}
			if len(receipts) > 0 {
				body["receipts"] = receipts
			}
			// Older relays reject unknown fields. Only one that sent marks
			// gets receipts for them.
			if len(markReceipts) > 0 {
				body["markReceipts"] = markReceipts
			}
			status, err := s.beat(ctx, relay, body, &response)
			// Older listeners did not save the uploader ID at pairing time.
			if err == nil && relay.DeviceID == "" && response.DeviceID != "" {
				s.syncer.mu.Lock()
				if ctx.Err() == nil && s.syncer.config == relay {
					relay.DeviceID = response.DeviceID
					if err = s.db.Save("upstream", relay); err == nil {
						s.syncer.config = relay
					}
				}
				s.syncer.mu.Unlock()
			}
			if err != nil || len(response.Edits)+len(response.Marks) == 0 || batch == 4 {
				return status, err
			}
			s.syncer.mu.RLock()
			if ctx.Err() != nil {
				s.syncer.mu.RUnlock()
				return 0, ctx.Err()
			}
			receipts, err = s.db.ApplyEdits(response.Edits)
			if err == nil {
				markReceipts, err = s.db.ApplyMarks(response.Marks)
			}
			s.syncer.mu.RUnlock()
			if err != nil {
				return 0, err
			}
			if len(receipts)+len(markReceipts) == 0 {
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
		body := payload(p)
		if s.advertised(relay, "runNumber") {
			body.RunNumber = p.Message.RunNumber
		}
		code, err := relay.request(ctx, route, body, nil)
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
	if originErr != nil || len(origin) != 32 || !ok || err != nil || len(random) != 16 || len(in.Raw) > capture.MaxMessageBytes || len(in.RcptTo) > 100 || in.Revision == 0 || in.SMTPMillis < 0 || in.RunNumber < 0 || in.RunNumber > maxRunNumber || in.CapturedAt.After(time.Now().Add(5*time.Minute)) {
		fail(w, 400, "invalid capture")
		return
	}
	if !in.CapturedAt.After(time.Now().Add(-s.db.Retention())) {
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
	if m.Run != "" {
		m.RunNumber = in.RunNumber
	}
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
		Receipts, MarkReceipts  map[string]string
		*Report
		Results []commandResult
	}
	if !decode(w, r, &in, 64<<10) {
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
	if c := s.commands[d.ID]; c != nil {
		s.settleLocked(c, d, time.Now().UTC()) // Judge the silence before this ends it.
	}
	d.LastSeen = time.Now().UTC().Format(time.RFC3339Nano)
	d.Pending = in.Pending
	d.ExpiredUploads = in.ExpiredUploads
	d.Report = in.Report.tidy()
	if d.Pending == 0 {
		d.LastSync = d.LastSeen
	}
	s.devices[key] = d
	if err := s.db.Save("devices", s.devices); err != nil {
		fail(w, 500, "could not record last sync")
		return
	}
	s.progressLocked(d, key, in.Results)
	edits, err := s.db.Edits(d.ID, in.Receipts)
	if err != nil {
		fail(w, 500, "could not read tag updates")
		return
	}
	marks, err := s.db.MarkEdits(d.ID, in.MarkReceipts)
	if err != nil {
		fail(w, 500, "could not read project updates")
		return
	}
	respond(w, 200, object{"ok": true, "edits": edits, "marks": marks, "deviceID": d.ID, "features": s.features(), "time": time.Now().UTC()})
}

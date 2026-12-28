// Package server runs a loopback mail listener or a trusted fleet relay.
package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
	"mailcatcher/internal/push"
	"mailcatcher/internal/store"
	"mailcatcher/internal/update"
)

type Config struct {
	Name, Dir, HTTP, SMTP, Cert, Key string
	Relay                            bool
	Retention                        time.Duration
	Push                             push.Sender
	Manage                           Management // nil unless this is the installed listener
	version                          string
}
type Server struct {
	cfg           Config
	db            *store.Store
	owner         string
	link          *webbuildrLink
	ctx           context.Context
	cancel        context.CancelFunc
	mu            sync.Mutex
	runs          map[string]*run
	requests      map[string]*pairing
	devices       map[string]Device
	smtp          net.Listener
	http          *http.Server
	network       net.Listener
	wg            sync.WaitGroup
	syncer        uploader
	wake          chan struct{}
	retire        chan struct{}
	subscriptions map[string]*subscription
	polling       map[string]bool
	deliveries    chan delivery
	pushRetries   chan struct{}
	ports         projectPorts
	sims          simulations
	fleet         fleetWork
	commands      map[string]*remoteCommand // by workstation ID, on a relay
	pollers       map[string]chan struct{}
}

func Open(cfg Config) (*Server, error) {
	if cfg.Name == "" {
		return nil, errors.New("workstation name is required")
	}
	if cfg.Retention == 0 {
		cfg.Retention = 24 * time.Hour
	}
	if cfg.version == "" {
		cfg.version = update.Version
	}
	if cfg.Cert != "" && cfg.Key == "" || cfg.Cert == "" && cfg.Key != "" {
		return nil, errors.New("specify both TLS certificate and key")
	}
	network, err := net.Listen("tcp", cfg.HTTP)
	if err != nil {
		return nil, fmt.Errorf("API listener: %w", err)
	}
	if !network.Addr().(*net.TCPAddr).IP.IsLoopback() && (!cfg.Relay || cfg.Cert == "") {
		network.Close()
		return nil, errors.New("only TLS relays may expose a non-loopback API")
	}
	db, err := store.Open(cfg.Dir, cfg.Retention)
	if err != nil {
		network.Close()
		return nil, err
	}
	ok := false
	defer func() {
		if !ok {
			db.Close()
			network.Close()
		}
	}()
	mode := "listener"
	if cfg.Relay {
		mode = "relay"
	}
	var savedMode string
	if err := db.Load("mode", &savedMode); errors.Is(err, store.ErrMissing) {
		if err := db.Save("mode", mode); err != nil {
			return nil, err
		}
	} else if err != nil {
		return nil, err
	} else if savedMode != mode {
		return nil, fmt.Errorf("this directory belongs to a %s, use a separate --data-dir", savedMode)
	}
	owner, err := store.Secret(filepath.Join(cfg.Dir, "owner.token"))
	if err != nil {
		return nil, err
	}
	s := &Server{cfg: cfg, db: db, owner: owner, network: network, runs: map[string]*run{}, requests: map[string]*pairing{}, devices: map[string]Device{}, wake: make(chan struct{}, 1), retire: make(chan struct{}, 1), ports: projectPorts{open: map[int]*projectPort{}, failed: map[int]bool{}}, commands: map[string]*remoteCommand{}, pollers: map[string]chan struct{}{}}
	s.fleet.started = time.Now().UTC()
	if cfg.Relay {
		s.link, err = readWebbuildrLink(cfg.Dir)
		if err != nil {
			return nil, err
		}
	}
	for key, dst := range map[string]any{"devices": &s.devices, "upstream": &s.syncer.config, commandsKey: &s.commands} {
		if err := s.db.Load(key, dst); err != nil && !errors.Is(err, store.ErrMissing) {
			return nil, err
		}
	}
	if s.syncer.config.Paused {
		s.syncer.state = "paused"
	} else if s.syncer.config.Token != "" {
		s.syncer.state = "connecting"
	}
	if !cfg.Relay {
		if err := s.loadFleetWork(); err != nil {
			return nil, err
		}
	}
	if err := db.Prune(); err != nil {
		return nil, err
	}
	if !cfg.Relay {
		s.smtp, err = net.Listen("tcp", cfg.SMTP)
		if err != nil {
			return nil, fmt.Errorf("SMTP listener: %w", err)
		}
		if !s.smtp.Addr().(*net.TCPAddr).IP.IsLoopback() {
			s.smtp.Close()
			return nil, errors.New("SMTP must be on loopback")
		}
	}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	if cfg.Relay {
		if err := s.initPush(); err != nil {
			s.cancel()
			return nil, err
		}
	}
	s.http = &http.Server{Handler: s.routes(), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 60 * time.Second, WriteTimeout: 90 * time.Second, IdleTimeout: 70 * time.Second, MaxHeaderBytes: 32768}
	ok = true
	return s, nil
}
func (s *Server) Address() string { return s.network.Addr().String() }
func (s *Server) SMTPAddress() string {
	if s.smtp == nil {
		return ""
	}
	return s.smtp.Addr().String()
}
func (s *Server) Serve(ctx context.Context) error {
	done := make(chan error, 2)
	s.wg.Go(func() {
		if s.cfg.Cert != "" {
			done <- s.http.ServeTLS(s.network, s.cfg.Cert, s.cfg.Key)
		} else {
			done <- s.http.Serve(s.network)
		}
	})
	if s.smtp != nil {
		s.wg.Go(func() { done <- capture.Serve(s.smtp, s.deliverMain()) })
		s.wg.Go(s.syncLoop)
		s.wg.Go(s.retireLoop)
		s.wg.Go(s.commandLoop)
		s.updatePorts()
	} else {
		for range 4 {
			s.wg.Go(s.pushLoop)
		}
	}
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	defer s.close()
	for {
		select {
		case <-ctx.Done():
			return nil
		case e := <-done:
			return e
		case <-ticker.C:
			if e := s.db.Prune(); e != nil {
				log.Printf("retention: %v", e)
			}
			s.updatePorts()
			s.saveToday()
			s.mu.Lock()
			s.expireLocked()
			s.mu.Unlock()
		}
	}
}
func (s *Server) close() {
	s.cancel()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	if err := s.http.Shutdown(ctx); err != nil {
		s.http.Close()
	}
	s.network.Close()
	if s.smtp != nil {
		s.smtp.Close()
	}
	s.mu.Lock()
	for _, r := range s.runs {
		r.listener.Close()
	}
	s.mu.Unlock()
	s.ports.mu.Lock()
	s.updatePortsLocked(nil, nil)
	s.ports.mu.Unlock()
	s.sims.mu.Lock()
	s.stopSimulationLocked()
	s.sims.mu.Unlock()
	s.wg.Wait()
	s.saveToday()
	if err := s.db.Close(); err != nil {
		log.Printf("database close: %v", err)
	}
}
func (s *Server) deliver(id, project, name string) func(*model.Message) error {
	return s.deliverRun(id, project, name, 0)
}
func (s *Server) deliverRun(id, project, name string, number int) func(*model.Message) error {
	return func(m *model.Message) error {
		m.CapturedAt = time.Now().UTC()
		m.ID = store.NewID(m.CapturedAt)
		m.Workstation = s.cfg.Name
		m.Run = id
		m.RunName = name
		m.RunNumber = number
		if project != "" {
			m.Project = project
		}
		if strings.TrimSpace(m.Project) == "" {
			m.Project = "Unsorted"
		}
		s.syncer.mu.RLock()
		err := s.db.Insert(m, "", 1, s.syncer.config.Token != "")
		s.syncer.mu.RUnlock()
		if err == nil {
			s.countToday(m.CapturedAt)
			s.notify()
		}
		return err
	}
}

type object = map[string]any

func respond(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if body != nil {
		_ = json.NewEncoder(w).Encode(body)
	}
}
func fail(w http.ResponseWriter, status int, message string) {
	respond(w, status, object{"error": message})
}
func decode(w http.ResponseWriter, r *http.Request, target any, max int64) bool {
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, max))
	dec.DisallowUnknownFields()
	if err := dec.Decode(target); err != nil || dec.Decode(new(any)) != io.EOF {
		fail(w, 400, "invalid JSON body")
		return false
	}
	return true
}
func (s *Server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/status", s.allow("reader", s.status))
	mux.HandleFunc("PUT /v1/projects", s.allow("reader", s.editProject))
	mux.HandleFunc("POST /v1/projects/assign", s.allow("reader", s.assignProject))
	mux.HandleFunc("POST /v1/projects/action", s.allow("reader", s.projectAction))
	mux.HandleFunc("GET /v1/messages", s.allow("reader agent", s.list))
	mux.HandleFunc("GET /v1/messages/{id}", s.allow("reader agent", s.detail))
	mux.HandleFunc("POST /v1/messages/{id}/images", s.allow("reader", s.images))
	mux.HandleFunc("PATCH /v1/messages/{id}", s.allow("reader agent", s.editTags))
	mux.HandleFunc("POST /v1/pair", s.requestPair)
	mux.HandleFunc("GET /v1/pair/{id}", s.pollPair)
	mux.HandleFunc("GET /v1/pair", s.allow("reader", s.pendingPairs))
	mux.HandleFunc("POST /v1/pair/{id}/approve", s.allow("reader", s.approve))
	mux.HandleFunc("GET /v1/devices", s.allow("reader", s.listDevices))
	mux.HandleFunc("DELETE /v1/devices/{id}", s.allow("", s.revoke))
	if s.cfg.Relay {
		if s.link != nil {
			mux.HandleFunc("GET /v1/webbuildr/{id}", s.webbuildrPair)
			mux.HandleFunc("POST /v1/webbuildr/{id}", s.webbuildrPair)
		}
		mux.HandleFunc("PUT /v1/push/{installationId}", s.allow("reader", s.managePush))
		mux.HandleFunc("DELETE /v1/push/{installationId}", s.allow("reader", s.managePush))
		mux.HandleFunc("GET /v1/push/{installationId}/events", s.allow("reader", s.liveEvents))
		mux.HandleFunc("POST /v1/uploader/retire", s.allow("uploader", s.retireSelf))
		mux.HandleFunc("POST /v1/upload", s.allow("uploader", s.upload))
		mux.HandleFunc("POST /v1/heartbeat", s.allow("uploader", s.heartbeat))
	} else {
		mux.HandleFunc("POST /v1/runs", s.startRun)
		mux.HandleFunc("DELETE /v1/runs/{id}", s.allow("agent", s.deleteRun))
		mux.HandleFunc("PUT /v1/listener/uploads", s.allow("", s.setUploads))
		mux.HandleFunc("POST /v1/listener/pair", s.allow("", s.connect))
		mux.HandleFunc("DELETE /v1/listener/pair", s.allow("", s.disconnect))
	}
	s.analysisRoutes(mux)
	s.libraryRoutes(mux)
	s.fleetRoutes(mux)
	s.simulationRoutes(mux)
	s.fixRoutes(mux)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		// A local API is for native clients. Never allow a web page to create
		// runs or request approval on the developer's behalf.
		if !s.agentRoute(r) && (r.Header.Get("Origin") != "" || r.Header.Get("Sec-Fetch-Site") != "" || r.Method == "HEAD") {
			fail(w, 403, "native clients only")
			return
		}
		mux.ServeHTTP(w, r)
	})
}
func (s *Server) list(w http.ResponseWriter, r *http.Request, d Device) {
	q := r.URL.Query()
	tags, err := model.NormalizeTags(q["tag"])
	if err != nil {
		fail(w, 400, err.Error())
		return
	}
	id := q.Get("run")
	if d.Role == "agent" {
		if id != "" && d.ID != id {
			fail(w, 403, "different run")
			return
		}
		id = d.ID
	}
	n := 100
	if q.Has("limit") {
		n, err = strconv.Atoi(q.Get("limit"))
		if err != nil || n < 1 || n > 500 {
			fail(w, 400, "limit must be 1 through 500")
			return
		}
	}
	list, err := s.db.List(store.Query{Project: q.Get("project"), Experiment: q.Get("experiment"), Run: id, Tags: tags, Limit: n, Cleared: d.Role == "agent"})
	if err != nil {
		fail(w, 500, "cannot read messages")
		return
	}
	respond(w, 200, object{"messages": list})
}
func result(w http.ResponseWriter, m *model.Message, err error) {
	if errors.Is(err, store.ErrMissing) {
		fail(w, 404, "message not found")
		return
	}
	if err != nil {
		fail(w, 500, "cannot access message")
		return
	}
	if m.Images > 0 && m.ImageHosts == nil {
		preview := capture.Preview(m, nil)
		m.ImageHosts, m.HTML = preview.ImageHosts, preview.HTML
	}
	capture.Dress(m)
	respond(w, 200, m)
}
func (d Device) scope() string {
	if d.Role == "agent" {
		return d.ID
	}
	return ""
}
func (s *Server) detail(w http.ResponseWriter, r *http.Request, d Device) {
	m, err := s.db.Detail(r.PathValue("id"), d.scope())
	result(w, m, err)
}
func (s *Server) editTags(w http.ResponseWriter, r *http.Request, d Device) {
	var body struct {
		Tags []string `json:"tags"`
	}
	if !decode(w, r, &body, 16<<10) {
		return
	}
	if body.Tags == nil {
		fail(w, 400, "tags array required")
		return
	}
	if _, err := model.NormalizeTags(body.Tags); err != nil {
		fail(w, 400, err.Error())
		return
	}
	s.syncer.mu.RLock()
	m, err := s.db.Tags(r.PathValue("id"), d.scope(), body.Tags, !s.cfg.Relay && s.syncer.config.Token != "")
	s.syncer.mu.RUnlock()
	if err == nil {
		s.notify()
	}
	result(w, m, err)
}

type run struct {
	id       string
	number   int
	expiry   time.Time
	listener net.Listener
}

func (s *Server) startRun(w http.ResponseWriter, r *http.Request) {
	var request struct{ Project, Name string }
	if !decode(w, r, &request, 4096) {
		return
	}
	request.Project = strings.TrimSpace(request.Project)
	if request.Project == "" || len(request.Project) > 128 || len(request.Name) > 128 {
		fail(w, 400, "provide a project and a short run name")
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.expireLocked()
	if len(s.runs) >= 128 {
		fail(w, 429, "too many concurrent runs")
		return
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		fail(w, 503, "cannot allocate SMTP port")
		return
	}
	number, err := s.nextRunNumber(request.Project)
	if err != nil {
		l.Close()
		fail(w, 500, "could not number this run")
		return
	}
	id := store.Random(12)
	token := store.Random(32)
	s.runs[token] = &run{id: id, number: number, expiry: time.Now().Add(4 * time.Hour), listener: l}
	s.wg.Go(func() {
		if e := capture.Serve(l, s.deliverRun(id, request.Project, request.Name, number)); e != nil {
			log.Printf("run %s listener stopped: %v", id, e)
		}
	})
	respond(w, 201, object{"id": id, "token": token, "smtpHost": "127.0.0.1", "smtpPort": l.Addr().(*net.TCPAddr).Port, "runNumber": number})
}
func (s *Server) deleteRun(w http.ResponseWriter, r *http.Request, d Device) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if d.Role == "agent" && d.ID != r.PathValue("id") {
		fail(w, 403, "different run")
		return
	}
	for token, job := range s.runs {
		if job.id == r.PathValue("id") {
			delete(s.runs, token)
			job.listener.Close()
			respond(w, 200, object{"ok": true})
			return
		}
	}
	fail(w, 404, "run not found")
}
func (s *Server) expireLocked() {
	now := time.Now()
	for token, r := range s.runs {
		if now.After(r.expiry) {
			r.listener.Close()
			delete(s.runs, token)
		}
	}
	for key, q := range s.requests {
		if now.After(q.until) {
			delete(s.requests, key)
		}
	}
}

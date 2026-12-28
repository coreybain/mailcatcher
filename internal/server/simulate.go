package server

import (
	"fmt"
	"log"
	"net"
	"net/http"
	"net/mail"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/emersion/go-smtp"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

const (
	simulationLength = 10 * time.Minute
	maxSimulationLog = 200
	maxSeenIDs       = 200
)

// Prefer one port, so an app pointed at it keeps working next time. Any free
// port will do when another program has this one.
var simulationPort = 1031

type simulations struct {
	mu      sync.Mutex
	current *simulation
}

// simulation is a temporary port that answers badly on purpose. Once its
// scenario is over the port accepts mail, so that a retry can succeed.
type simulation struct {
	mu       sync.Mutex
	view     model.Simulation
	seen     map[string]bool // Message-IDs from earlier attempts
	listener net.Listener
	timer    *time.Timer
}

func (s *Server) simulationRoutes(mux *http.ServeMux) {
	if s.cfg.Relay {
		return
	}
	mux.HandleFunc("POST /v1/simulations", s.allow("reader", s.startSimulation))
	mux.HandleFunc("GET /v1/simulations/{id}", s.allow("reader", s.readSimulation))
	mux.HandleFunc("DELETE /v1/simulations/{id}", s.allow("reader", s.endSimulation))
}

func (s *Server) startSimulation(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Scenario  string `json:"scenario"`
		Count     int    `json:"count"`
		Seconds   int    `json:"seconds"`
		Recipient string `json:"recipient"`
	}
	if !decode(w, r, &in, 4096) {
		return
	}
	in.Recipient = strings.TrimSpace(in.Recipient)
	view := model.Simulation{ID: store.Random(16), Scenario: in.Scenario, Host: "127.0.0.1", Left: 1, Log: []model.SimulationEvent{}}
	switch in.Scenario {
	case "reject":
		if in.Count == 0 {
			in.Count = 3
		}
		if in.Count < 1 || in.Count > 100 {
			fail(w, 400, "Reject between 1 and 100 emails.")
			return
		}
		view.Count, view.Left = in.Count, in.Count
	case "delay":
		if in.Seconds == 0 {
			in.Seconds = 10
		}
		if in.Seconds < 1 || in.Seconds > 120 {
			fail(w, 400, "Wait between 1 and 120 seconds.")
			return
		}
		view.Seconds = in.Seconds
	case "recipient":
		if in.Recipient != "" {
			if a, err := mail.ParseAddress(in.Recipient); err != nil || a.Address != in.Recipient || len(in.Recipient) > 254 {
				fail(w, 400, "Enter one email address to reject.")
				return
			}
		}
		view.Recipient = in.Recipient
	case "drop":
	default:
		fail(w, 400, "Choose reject, delay, recipient or drop.")
		return
	}

	s.sims.mu.Lock()
	defer s.sims.mu.Unlock()
	if s.ctx.Err() != nil {
		fail(w, 503, "Mailcatcher is stopping.")
		return
	}
	if current := s.sims.current; current != nil {
		if running := current.read(); !running.Finished {
			respond(w, 409, object{"error": "A simulation is already running. End it first.", "id": running.ID})
			return
		}
		s.stopSimulationLocked()
	}
	l, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", simulationPort))
	if err != nil {
		if l, err = net.Listen("tcp4", "127.0.0.1:0"); err != nil {
			fail(w, 503, "Could not open a temporary SMTP port.")
			return
		}
	}
	view.Port = l.Addr().(*net.TCPAddr).Port
	view.ExpiresAt = time.Now().Add(simulationLength).UTC()
	sim := &simulation{view: view, seen: map[string]bool{}, listener: l}
	sim.timer = time.AfterFunc(simulationLength, func() {
		s.sims.mu.Lock()
		defer s.sims.mu.Unlock()
		if s.sims.current == sim {
			s.stopSimulationLocked()
		}
	})
	s.sims.current = sim
	s.wg.Go(func() {
		if err := capture.ServeScript(l, s.deliver("", "", ""), sim); err != nil {
			log.Printf("simulation port stopped: %v", err)
		}
	})
	respond(w, 201, sim.read())
}

func (s *Server) simulation(w http.ResponseWriter, r *http.Request) *simulation {
	if sim := s.sims.current; sim != nil && sim.read().ID == r.PathValue("id") {
		return sim
	}
	fail(w, 404, "That simulation has ended.")
	return nil
}

func (s *Server) readSimulation(w http.ResponseWriter, r *http.Request, _ Device) {
	s.sims.mu.Lock()
	defer s.sims.mu.Unlock()
	if sim := s.simulation(w, r); sim != nil {
		respond(w, 200, sim.read())
	}
}

func (s *Server) endSimulation(w http.ResponseWriter, r *http.Request, _ Device) {
	s.sims.mu.Lock()
	defer s.sims.mu.Unlock()
	if s.simulation(w, r) != nil {
		s.stopSimulationLocked()
		respond(w, 200, object{"ok": true})
	}
}

func (s *Server) stopSimulationLocked() {
	if sim := s.sims.current; sim != nil {
		sim.timer.Stop()
		sim.listener.Close()
		s.sims.current = nil
	}
}

func (sim *simulation) read() model.Simulation {
	sim.mu.Lock()
	defer sim.mu.Unlock()
	view := sim.view
	view.Log = slices.Clone(view.Log)
	return view
}

func (sim *simulation) addLocked(at time.Time, kind, text string) {
	sim.view.Log = append(sim.view.Log, model.SimulationEvent{At: at.UTC(), Text: text, Kind: kind})
	if extra := len(sim.view.Log) - maxSimulationLog; extra > 0 {
		sim.view.Log = slices.Delete(sim.view.Log, 0, extra)
	}
}

const (
	firstAttempt  = "Attempt from localhost"
	repeatAttempt = "Attempt, same Message-ID"
)

// attempt is one MAIL transaction. Its log lines are kept until they are
// certain, because the Message-ID only arrives with the email.
type attempt struct {
	sim     *simulation
	began   time.Time
	named   bool // the attempt line is in the log
	refused bool // this transaction met the rejected recipient
	held    int  // seconds this email waited
}

func (sim *simulation) Begin() capture.Attempt {
	return &attempt{sim: sim, began: time.Now()}
}

func (a *attempt) nameLocked(text string) {
	if !a.named {
		a.named = true
		a.sim.addLocked(a.began, "note", text)
	}
}

func (a *attempt) Recipient(address string) error {
	sim := a.sim
	sim.mu.Lock()
	defer sim.mu.Unlock()
	if sim.view.Scenario != "recipient" || sim.view.Finished {
		return nil
	}
	a.nameLocked(firstAttempt)
	sim.addLocked(time.Now(), "note", "To "+printable(address, 254))
	if sim.view.Left > 0 && (sim.view.Recipient == "" || strings.EqualFold(sim.view.Recipient, address)) {
		sim.view.Left = 0
		a.refused = true
		sim.addLocked(time.Now(), "rejected", "550 rejected")
		return &smtp.SMTPError{Code: 550, EnhancedCode: smtp.EnhancedCode{5, 1, 1}, Message: "No such mailbox"}
	}
	sim.addLocked(time.Now(), "accepted", "250 accepted")
	return nil
}

func (a *attempt) Message(m *model.Message, hold func(time.Duration) error) error {
	wait, err := a.judge(messageID(m))
	if wait == 0 {
		return err
	}
	if err := hold(time.Duration(wait) * time.Second); err != nil {
		a.sim.mu.Lock()
		defer a.sim.mu.Unlock()
		a.sim.addLocked(time.Now(), "note", fmt.Sprintf("Your app hung up after %d s", int(time.Since(a.began).Seconds())))
		return err
	}
	return nil
}

func (a *attempt) judge(id string) (wait int, err error) {
	sim := a.sim
	sim.mu.Lock()
	defer sim.mu.Unlock()
	text := firstAttempt
	if id != "" {
		if sim.seen[id] {
			text = repeatAttempt
		} else if len(sim.seen) < maxSeenIDs {
			sim.seen[id] = true
		}
	}
	a.nameLocked(text)
	if sim.view.Left == 0 {
		return 0, nil
	}
	switch sim.view.Scenario {
	case "reject":
		sim.view.Left--
		sim.view.Finished = sim.view.Left == 0
		sim.addLocked(time.Now(), "rejected", "451 rejected")
		return 0, &smtp.SMTPError{Code: 451, EnhancedCode: smtp.EnhancedCode{4, 3, 0}, Message: "Try again later"}
	case "drop":
		sim.view.Left, sim.view.Finished = 0, true
		sim.addLocked(time.Now(), "rejected", "421 connection closed")
		return 0, capture.ErrDrop
	case "delay":
		sim.view.Left = 0
		a.held = sim.view.Seconds
		unit := "seconds"
		if a.held == 1 {
			unit = "second"
		}
		sim.addLocked(time.Now(), "note", fmt.Sprintf("Holding for %d %s", a.held, unit))
		return a.held, nil
	}
	return 0, nil
}

func (a *attempt) End(stored bool) {
	sim := a.sim
	sim.mu.Lock()
	defer sim.mu.Unlock()
	switch {
	case stored && a.held > 0:
		sim.addLocked(time.Now(), "accepted", fmt.Sprintf("250 accepted after %d s", a.held))
	case stored && (sim.view.Scenario != "recipient" || sim.view.Finished):
		sim.addLocked(time.Now(), "accepted", "250 accepted")
	}
	// These two finish with the transaction, not with the failure itself.
	if a.held > 0 || a.refused {
		sim.view.Finished = true
	}
}

// messageID ignores angle brackets and spaces, which some libraries vary.
func messageID(m *model.Message) string {
	for name, values := range m.Headers {
		if strings.EqualFold(name, "Message-ID") && len(values) == 1 && len(values[0]) <= 998 {
			return strings.Trim(strings.TrimSpace(values[0]), "<>")
		}
	}
	return ""
}

var _ capture.Script = (*simulation)(nil)

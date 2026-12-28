package server

import (
	"log"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
	"mailcatcher/internal/update"
)

const (
	commandLife = 10 * time.Minute
	pollLimit   = 25 // seconds
	// A listener reports about every 20 seconds, and every 3 during a command.
	onlineFor   = 45 * time.Second
	answerFor   = 4 * time.Second
	lostAfter   = 25 * time.Second
	maxResults  = 4
	maxDetail   = 300
	maxHours    = 24 * 366
	maxReported = 1 << 50
	commandsKey = "commands"
)

// Report is what a listener says about itself in each heartbeat. An older
// listener sends none of it.
type Report struct {
	Version          string    `json:"version"`
	StartedAt        time.Time `json:"startedAt"`
	DiskFree         int64     `json:"diskFree"`
	CapturedToday    int       `json:"capturedToday"`
	RetentionSeconds int64     `json:"retentionSeconds"`
	Managed          bool      `json:"managed"`
}

// tidy bounds a report. A strange value must never stop mail from syncing.
func (r *Report) tidy() *Report {
	if r == nil || !update.ValidVersion(r.Version) {
		return nil
	}
	c := *r
	c.StartedAt = c.StartedAt.UTC()
	if year := c.StartedAt.Year(); year < 1 || year > 9999 {
		c.StartedAt = time.Time{}
	}
	c.DiskFree = min(max(0, c.DiskFree), maxReported)
	c.CapturedToday = min(max(0, c.CapturedToday), 1<<30)
	c.RetentionSeconds = min(max(0, c.RetentionSeconds), maxReported)
	return &c
}

// commandResult is a listener's progress on one command. Sequence orders
// heartbeats that overtake each other.
type commandResult struct {
	ID       string                 `json:"id"`
	Sequence int64                  `json:"sequence"`
	State    string                 `json:"state"`
	Percent  int                    `json:"percent,omitempty"`
	From     string                 `json:"from,omitempty"`
	To       string                 `json:"to,omitempty"`
	Detail   string                 `json:"detail,omitempty"`
	Steps    []model.DiagnosticStep `json:"steps,omitempty"`
}

// remoteCommand belongs to one grant. Pairing again gives a workstation a new
// ID and a new grant, so an old command can never reach it.
type remoteCommand struct {
	Command  model.Command
	Grant    string
	Sequence int64
	Picked   bool // the listener has answered for this command
}

func (s *Server) fleetRoutes(mux *http.ServeMux) {
	if !s.cfg.Relay {
		return
	}
	mux.HandleFunc("POST /v1/workstations/{id}/commands", s.allow("reader", s.createCommand))
	mux.HandleFunc("GET /v1/workstations/{id}/commands/{command}", s.allow("reader", s.readCommand))
	mux.HandleFunc("GET /v1/uploader/commands", s.allow("uploader", s.nextCommand))
}

// features tells clients and listeners what this service understands. An older
// service omits the list, so nobody sends it a field it would reject.
func (s *Server) features() []string {
	list := []string{"actions", "changes", "fixes", "fleet", "library", "runNumber"}
	if !s.cfg.Relay {
		list = append(list, "simulate")
	}
	return append(list, "templates")
}

func finished(state string) bool {
	return state == "done" || state == "restored" || state == "failed"
}

// printable makes text from another computer safe to show on one line.
func printable(text string, limit int) string {
	text = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || r == unicode.ReplacementChar {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(text, " "))
	if len(text) > limit {
		text = strings.ToValidUTF8(text[:limit], "")
	}
	return strings.TrimSpace(text)
}

func (s *Server) workstationLocked(id string) (string, Device, bool) {
	for grant, d := range s.devices {
		if d.ID == id && d.Role == "uploader" {
			return grant, d, true
		}
	}
	return "", Device{}, false
}

func (s *Server) lastContactLocked(d Device) time.Time {
	if s.pollers[d.ID] != nil {
		return time.Now()
	}
	last, _ := time.Parse(time.RFC3339Nano, d.LastSeen)
	return last
}

func (s *Server) createCommand(w http.ResponseWriter, r *http.Request, _ Device) {
	var in struct {
		Kind  string `json:"kind"`
		Hours int    `json:"hours"`
	}
	if !decode(w, r, &in, 1024) {
		return
	}
	switch {
	case in.Kind != "update" && in.Kind != "diagnose" && in.Kind != "retention":
		fail(w, 400, "Choose update, diagnose or retention.")
		return
	case in.Hours != 0 && in.Kind != "retention":
		fail(w, 400, "Only retention takes hours.")
		return
	case in.Hours < 0 || in.Hours > maxHours:
		fail(w, 400, "Keep mail for at least 1 hour.")
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	grant, d, ok := s.workstationLocked(r.PathValue("id"))
	if !ok {
		fail(w, 404, "That workstation is no longer paired.")
		return
	}
	now := time.Now().UTC()
	switch {
	case d.Report == nil:
		fail(w, 409, d.Name+" runs a version of Mailcatcher that can't be managed from here. Update it on that computer first.")
		return
	case now.Sub(s.lastContactLocked(d)) > onlineFor:
		fail(w, 409, d.Name+" is offline. Try again when it's back.")
		return
	case !d.Managed:
		fail(w, 409, "Remote management is off on "+d.Name+". Run sudo mcatch service enable-management on that computer.")
		return
	}
	if c := s.commands[d.ID]; c != nil {
		s.settleLocked(c, d, now)
		if !finished(c.Command.State) {
			respond(w, 409, object{"error": d.Name + " is still busy with another command. Wait for it to finish.", "command": c.Command})
			return
		}
	}
	c := &remoteCommand{Grant: grant, Command: model.Command{
		ID: store.Random(16), Workstation: d.ID, Kind: in.Kind, Hours: in.Hours, State: "queued", CreatedAt: now, UpdatedAt: now,
	}}
	if in.Kind == "update" {
		c.Command.From = d.Version
	}
	previous := s.commands[d.ID]
	s.commands[d.ID] = c
	if err := s.db.Save(commandsKey, s.commands); err != nil {
		if s.commands[d.ID] = previous; previous == nil {
			delete(s.commands, d.ID)
		}
		fail(w, 500, "Could not save this command.")
		return
	}
	s.wakePollerLocked(d.ID)
	respond(w, 201, c.Command)
}

func (s *Server) readCommand(w http.ResponseWriter, r *http.Request, _ Device) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, d, ok := s.workstationLocked(r.PathValue("id"))
	c := s.commands[r.PathValue("id")]
	if !ok || c == nil || c.Command.ID != r.PathValue("command") {
		fail(w, 404, "That command is gone. The workstation may have been paired again.")
		return
	}
	s.settleLocked(c, d, time.Now().UTC())
	respond(w, 200, c.Command)
}

func (c *remoteCommand) set(state, detail string, now time.Time) {
	c.Command.State, c.Command.Detail, c.Command.UpdatedAt = state, detail, now
	c.Command.Percent = 0
}

// settleLocked accounts for silence. The relay cannot see a restart, so it
// says only what it knows: waiting for an answer, then no answer.
func (s *Server) settleLocked(c *remoteCommand, d Device, now time.Time) {
	state := c.Command.State
	if finished(state) || state == "lost" {
		return
	}
	// After its own restart the relay gives everyone time to report again.
	last := s.lastContactLocked(d)
	if last.Before(s.fleet.started) {
		last = s.fleet.started
	}
	silent, age := now.Sub(last), now.Sub(c.Command.CreatedAt)
	switch {
	case !c.Picked && age > commandLife:
		c.set("failed", d.Name+" didn't pick this up within ten minutes. Check that it's online, then try again.", now)
	case !c.Picked:
		return
	case c.Command.Kind != "update" && silent > onlineFor:
		c.set("failed", d.Name+" stopped answering. Try again when it's back.", now)
	case c.Command.Kind == "update" && silent > lostAfter:
		c.set("lost", d.Name+" isn't answering, so its version can't be confirmed yet.", now)
	case state == "restarting" && silent > answerFor:
		c.set("checking", "", now)
	default:
		return
	}
	s.saveCommandsLocked()
}

func (s *Server) saveCommandsLocked() {
	if err := s.db.Save(commandsKey, s.commands); err != nil {
		log.Printf("could not save command progress: %v", err)
	}
}

var commandStates = map[string][]string{
	"update":    {"queued", "waiting", "downloading", "verifying", "restarting", "checking", "done", "restoring", "restored", "failed"},
	"diagnose":  {"checking", "done", "failed"},
	"retention": {"checking", "done", "failed"},
}

// progressLocked applies a heartbeat. The grant was checked by the caller, so
// a listener can only ever answer for its own command.
func (s *Server) progressLocked(d Device, grant string, results []commandResult) {
	c := s.commands[d.ID]
	if c == nil || c.Grant != grant || finished(c.Command.State) {
		return
	}
	now := time.Now().UTC()
	i := slices.IndexFunc(results[:min(len(results), maxResults)], func(r commandResult) bool { return r.ID == c.Command.ID })
	if i < 0 {
		// A heartbeat sent before the listener took the command also lacks it.
		// Wait out that overlap before deciding the listener forgot.
		forgotten := c.Picked && now.Sub(c.Command.UpdatedAt) > lostAfter
		if d.Report != nil && (forgotten || c.Command.State == "lost") {
			c.resolve(d, now)
			s.saveCommandsLocked()
		}
		return
	}
	in := results[i]
	stale := in.Sequence < c.Sequence || in.Sequence == c.Sequence && c.Picked && c.Command.State != "lost"
	if stale || d.Report == nil || !slices.Contains(commandStates[c.Command.Kind], in.State) {
		return
	}
	c.Picked, c.Sequence = true, in.Sequence
	c.set(in.State, printable(in.Detail, maxDetail), now)
	c.Command.Percent = min(max(0, in.Percent), 100)
	c.Command.Steps = tidySteps(in.Steps)
	if c.Command.Kind == "update" {
		if update.ValidVersion(in.To) {
			c.Command.To = in.To
		}
		// The reported version decides, not the claim.
		if in.State == "done" && d.Version != c.Command.To || in.State == "restored" && d.Version != c.Command.From {
			c.set("failed", d.Name+" is running "+d.Version+". Check it on that computer.", now)
		}
	}
	s.saveCommandsLocked()
}

// resolve ends a lost update when the workstation is back without a record of
// it. Only the version it now runs can say what happened.
func (c *remoteCommand) resolve(d Device, now time.Time) {
	switch {
	case c.Command.Kind != "update":
		c.set("failed", d.Name+" restarted before it finished. Try again.", now)
	case d.Version == c.Command.To || update.Newer(d.Version, c.Command.From):
		c.set("done", "", now)
		c.Command.To = d.Version
	case d.Version == c.Command.From && d.StartedAt.After(c.Command.CreatedAt):
		c.set("restored", "", now)
	default:
		c.set("failed", d.Name+" is still on "+d.Version+". Try again.", now)
	}
}

func tidySteps(steps []model.DiagnosticStep) []model.DiagnosticStep {
	names, states := []string{"smtp", "capture", "space", "upload", "clock"}, []string{"waiting", "running", "ok", "problem"}
	var out []model.DiagnosticStep
	for _, step := range steps[:min(len(steps), len(names))] {
		if slices.Contains(names, step.Name) && slices.Contains(states, step.State) {
			step.Detail = printable(step.Detail, maxDetail)
			step.Hours = min(max(0, step.Hours), maxHours)
			step.Frees = min(max(0, step.Frees), maxReported)
			out = append(out, step)
		}
	}
	return out
}

func (s *Server) wakePollerLocked(id string) {
	if wake := s.pollers[id]; wake != nil {
		select {
		case wake <- struct{}{}:
		default:
		}
	}
}

// dropCommandLocked forgets a revoked workstation and ends its open poll.
func (s *Server) dropCommandLocked(id string) {
	s.wakePollerLocked(id)
	if s.commands[id] != nil {
		delete(s.commands, id)
		s.saveCommandsLocked()
	}
}

// nextCommand holds the request open until there is something to do. The
// command stays queued until the listener reports on it, so a lost reply is
// sent again.
func (s *Server) nextCommand(w http.ResponseWriter, r *http.Request, d Device) {
	wait := 0
	if raw := r.URL.Query().Get("wait"); raw != "" {
		var err error
		if wait, err = strconv.Atoi(raw); err != nil || wait < 0 || wait > pollLimit {
			fail(w, 400, "wait must be 0 through 25 seconds")
			return
		}
	}
	grant := digest(bearer(r))
	timer := time.NewTimer(time.Duration(wait) * time.Second)
	defer timer.Stop()
	wake := make(chan struct{}, 1)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.wakePollerLocked(d.ID) // A newer poll replaces one left by a restart.
	s.pollers[d.ID] = wake
	defer func() {
		if s.pollers[d.ID] == wake {
			delete(s.pollers, d.ID)
		}
	}()
	for expired := false; ; {
		// Revoking or pairing again can happen while this request waits.
		current, ok := s.devices[grant]
		if !ok || current.ID != d.ID {
			fail(w, 401, "device revoked")
			return
		}
		current.LastSeen = time.Now().UTC().Format(time.RFC3339Nano)
		s.devices[grant] = current
		if s.pollers[d.ID] != wake {
			break
		}
		if c := s.commands[d.ID]; c != nil && c.Grant == grant && !c.Picked && c.Command.State == "queued" {
			if left := commandLife - time.Since(c.Command.CreatedAt); left > 0 {
				respond(w, 200, object{"command": c.Command, "expiresIn": int(left.Seconds())})
				return
			}
		}
		if expired {
			break
		}
		s.mu.Unlock()
		select {
		case <-wake:
		case <-timer.C:
			expired = true
		case <-r.Context().Done():
			expired = true
		case <-s.ctx.Done():
			expired = true
		}
		s.mu.Lock()
	}
	respond(w, 200, object{"command": nil})
}

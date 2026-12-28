package server

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"slices"
	"sync"
	"syscall"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
	"mailcatcher/internal/update"
)

const (
	maxRunNumber   = 1 << 30
	maxRunCounters = 1024

	keepaliveEvery = 3 * time.Second
	helperStuck    = 6 * time.Minute

	retentionKey = "retention-hours"
	activeKey    = "command"
	todayKey     = "captured-today"
	numbersKey   = "run-numbers"
)

// How long to wait for the update helper before asking it again.
var helperSilence = 20 * time.Second

// Management is this computer's side of remote updates. An administrator turns
// it on there. The listener can only ask. It never names a version or a file.
type Management interface {
	Enabled() bool
	Request(id string) error
	// Progress returns the helper's last status, for whichever request it was.
	Progress() (model.Command, bool)
	Cancel()
}

// fleetWork is what a listener keeps for its relay.
type fleetWork struct {
	started time.Time

	mu       sync.Mutex
	features map[string]bool // what the relay behind token advertised
	token    string
	active   *activeCommand
	probe    string // secret of the test email in flight
	today    capturedToday
	unsaved  bool
}

// activeCommand is saved, because an update restarts this process halfway.
type activeCommand struct {
	Command  model.Command
	Station  string // this workstation's ID on the relay that sent it
	Sequence int64
	Expires  time.Time // when a command that has not started gives up
	Asked    time.Time // when the update helper was asked
	Seen     time.Time // the helper's status that was last acted on
}

// capturedToday outlives the mail itself, which can expire within the day.
type capturedToday struct {
	Day   string
	Count int
	At    time.Time // everything captured up to here is in Count
}

type heartbeatReply struct {
	Edits    []store.TagEdit
	Marks    []store.MarkEdit
	DeviceID string
	Features []string
	Time     time.Time
}

func localDay(at time.Time) string { return at.Local().Format(time.DateOnly) }

func (s *Server) loadFleetWork() error {
	load := func(key string, value any) error {
		if err := s.db.Load(key, value); err != nil && !errors.Is(err, store.ErrMissing) {
			return err
		}
		return nil
	}
	f := &s.fleet
	hours := 0
	if err := errors.Join(load(retentionKey, &hours), load(activeKey, &f.active), load(todayKey, &f.today)); err != nil {
		return err
	}
	// The configured time stays the limit, also if it got shorter since.
	if keep := time.Duration(hours) * time.Hour; hours > 0 && keep < s.cfg.Retention {
		if err := s.db.SetRetention(keep); err != nil {
			return err
		}
	}
	now := time.Now()
	if f.today.Day == localDay(now) {
		f.today.Count += s.db.CapturedSince(f.today.At.Add(1))
	} else {
		y, m, d := now.Date()
		f.today = capturedToday{Day: localDay(now), Count: s.db.CapturedSince(time.Date(y, m, d, 0, 0, 0, 0, time.Local))}
	}
	f.today.At, f.unsaved = now, true
	return nil
}

func (s *Server) countToday(at time.Time) {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	if day := localDay(at); s.fleet.today.Day != day {
		s.fleet.today = capturedToday{Day: day}
	}
	s.fleet.today.Count++
	s.fleet.today.At = at
	s.fleet.unsaved = true
}

func (s *Server) saveToday() {
	if s.cfg.Relay {
		return
	}
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	if s.fleet.unsaved && s.db.Save(todayKey, s.fleet.today) == nil {
		s.fleet.unsaved = false
	}
}

// nextRunNumber counts up per project. The caller holds s.mu.
func (s *Server) nextRunNumber(project string) (int, error) {
	type counter struct {
		Number int
		Used   time.Time
	}
	counters := map[string]counter{}
	if err := s.db.Load(numbersKey, &counters); err != nil && !errors.Is(err, store.ErrMissing) {
		return 0, err
	}
	// Any local program can start a run, so project names need a limit.
	if _, known := counters[project]; !known && len(counters) >= maxRunCounters {
		oldest := ""
		for name, c := range counters {
			if oldest == "" || c.Used.Before(counters[oldest].Used) {
				oldest = name
			}
		}
		delete(counters, oldest)
	}
	number := min(counters[project].Number+1, maxRunNumber)
	counters[project] = counter{number, time.Now().UTC()}
	return number, s.db.Save(numbersKey, counters)
}

func (s *Server) advertised(relay upstream, feature string) bool {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	return s.fleet.token == relay.Token && s.fleet.features[feature]
}

// learn remembers what a relay understands. It reports whether fleet is new.
func (s *Server) learn(relay upstream, features []string) bool {
	known := map[string]bool{}
	for _, name := range features[:min(len(features), 64)] {
		known[name] = true
	}
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	had := s.fleet.token == relay.Token && s.fleet.features["fleet"]
	s.fleet.token, s.fleet.features = relay.Token, known
	return known["fleet"] && !had
}

var reportFields = []string{"version", "startedAt", "diskFree", "capturedToday", "retentionSeconds", "managed", "results"}

// addReport only runs for a relay that advertised fleet. Older ones reject
// fields they don't know, and the whole heartbeat with them.
func (s *Server) addReport(relay upstream, body object) (id string, sequence int64) {
	if !s.advertised(relay, "fleet") {
		return "", 0
	}
	free, _, _ := diskSpace(s.cfg.Dir)
	body["version"], body["startedAt"], body["diskFree"] = s.cfg.version, s.fleet.started, free
	body["retentionSeconds"] = int64(s.db.Retention() / time.Second)
	body["managed"] = s.cfg.Manage != nil && s.cfg.Manage.Enabled()
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	body["capturedToday"] = 0
	if s.fleet.today.Day == localDay(time.Now()) {
		body["capturedToday"] = s.fleet.today.Count
	}
	if a := s.fleet.active; a != nil && s.cfg.Manage != nil {
		c := a.Command
		body["results"] = []commandResult{{c.ID, a.Sequence, c.State, c.Percent, c.From, c.To, c.Detail, slices.Clone(c.Steps)}}
		return c.ID, a.Sequence
	}
	return "", 0
}

// beat sends one heartbeat and works out what the relay understands.
func (s *Server) beat(ctx context.Context, relay upstream, body object, reply *heartbeatReply) (int, error) {
	id, sequence := s.addReport(relay, body)
	status, err := relay.request(ctx, "/v1/heartbeat", body, reply)
	if status == http.StatusBadRequest && s.advertised(relay, "fleet") {
		// An older relay took this one's place. Say only what it knows.
		s.learn(relay, nil)
		for _, field := range reportFields {
			delete(body, field)
		}
		status, err = relay.request(ctx, "/v1/heartbeat", body, reply)
	}
	if err != nil {
		return status, err
	}
	s.acknowledge(id, sequence)
	if s.learn(relay, reply.Features) {
		_, _ = s.report(ctx, relay)
	}
	return status, nil
}

func (s *Server) report(ctx context.Context, relay upstream) (reply heartbeatReply, err error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	_, err = s.beat(ctx, relay, object{"pending": s.db.Pending(), "expiredUploads": s.db.ExpiredUploads()}, &reply)
	return
}

func (s *Server) acknowledge(id string, sequence int64) {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	if a := s.fleet.active; a != nil && a.Command.ID == id && a.Sequence == sequence && finished(a.Command.State) {
		s.dropActiveLocked()
	}
}

func (s *Server) dropActiveLocked() {
	s.fleet.active = nil
	if err := s.db.Forget(activeKey); err != nil {
		log.Printf("could not clear the finished command: %v", err)
	}
}

func (s *Server) activeCommand() (activeCommand, bool) {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	if s.fleet.active == nil {
		return activeCommand{}, false
	}
	return *s.fleet.active, true
}

func (s *Server) saveActiveLocked() {
	if err := s.db.Save(activeKey, s.fleet.active); err != nil {
		log.Printf("could not save command progress: %v", err)
	}
}

func (s *Server) advance(change func(*activeCommand)) {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	if s.fleet.active == nil {
		return
	}
	change(s.fleet.active)
	s.fleet.active.Sequence++
	s.saveActiveLocked()
}

func (s *Server) setCommand(state, detail string) {
	s.advance(func(a *activeCommand) {
		a.Command.State, a.Command.Detail, a.Command.Percent = state, detail, 0
	})
}

func pause(ctx context.Context, wait time.Duration) {
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-ctx.Done():
	case <-timer.C:
	}
}

// commandLoop runs only in the installed listener. Without an administrator's
// consent on this computer it never asks a relay for work.
func (s *Server) commandLoop() {
	if s.cfg.Manage == nil {
		return
	}
	managed := s.cfg.Manage.Enabled()
	for s.ctx.Err() == nil {
		if on := s.cfg.Manage.Enabled(); on != managed {
			managed = on
			s.notify() // Tell the relay now, not at the next heartbeat.
		}
		s.commandTurn(managed)
	}
}

func (s *Server) commandRelay() (relay upstream, ctx context.Context, cancel context.CancelFunc, ok bool) {
	s.syncer.mu.Lock()
	defer s.syncer.mu.Unlock()
	relay = s.syncer.config
	usable := slices.Contains([]string{"connecting", "connected", "offline"}, s.syncer.state)
	if !usable || relay.Token == "" || relay.DeviceID == "" || relay.Paused || !s.advertised(relay, "fleet") {
		return relay, nil, nil, false
	}
	ctx, cancel = context.WithCancel(s.ctx)
	s.syncer.commands = cancel
	return relay, ctx, cancel, true
}

var commandID = regexp.MustCompile(`^[A-Za-z0-9_-]{16,32}$`)

func (s *Server) commandTurn(managed bool) {
	relay, ctx, cancel, ok := s.commandRelay()
	if !ok {
		pause(s.ctx, 500*time.Millisecond)
		return
	}
	defer cancel()
	if a, busy := s.activeCommand(); busy {
		if a.Station != relay.DeviceID {
			// It came from an earlier pairing. That grant is gone.
			s.cfg.Manage.Cancel()
			s.fleet.mu.Lock()
			s.dropActiveLocked()
			s.fleet.mu.Unlock()
			return
		}
		if !finished(a.Command.State) {
			s.runCommand(ctx, relay, a)
		}
		if _, err := s.report(ctx, relay); err != nil {
			pause(ctx, time.Second)
		}
		return
	}
	if !managed {
		pause(ctx, time.Second)
		return
	}
	var next struct {
		Command   *model.Command
		ExpiresIn int
	}
	status, err := relay.request(ctx, "/v1/uploader/commands?wait=20", nil, &next)
	if err != nil {
		if status == http.StatusUnauthorized || status == http.StatusForbidden {
			s.notify() // The next heartbeat settles what the relay thinks of us.
		}
		pause(ctx, time.Second)
		return
	}
	if next.Command == nil || !commandID.MatchString(next.Command.ID) || ctx.Err() != nil {
		return
	}
	left := time.Duration(min(max(0, next.ExpiresIn), int(commandLife/time.Second))) * time.Second
	s.fleet.mu.Lock()
	s.fleet.active = &activeCommand{Station: relay.DeviceID, Expires: time.Now().Add(left), Command: model.Command{
		ID: next.Command.ID, Kind: next.Command.Kind, Hours: next.Command.Hours, From: s.cfg.version, State: "queued",
	}}
	s.saveActiveLocked()
	s.fleet.mu.Unlock()
}

func (s *Server) runCommand(ctx context.Context, relay upstream, a activeCommand) {
	started := a.Sequence > 0
	switch {
	case a.Command.Kind == "update":
		s.runUpdate(ctx, relay)
	case started:
		s.setCommand("failed", "Mailcatcher restarted before it finished. Try again.")
	case !s.cfg.Manage.Enabled():
		s.setCommand("failed", "Remote management was turned off on this workstation.")
	case a.Command.Kind == "diagnose":
		s.diagnose(ctx, relay)
	case a.Command.Kind == "retention":
		detail, err := s.changeRetention(a.Command.Hours)
		if err != nil {
			s.setCommand("failed", err.Error())
			return
		}
		s.setCommand("done", detail)
	default:
		s.setCommand("failed", "This workstation's Mailcatcher doesn't know that command. Update it first.")
	}
}

// openRuns describes what an update would interrupt. Empty means nothing.
func (s *Server) openRuns() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.expireLocked()
	if len(s.runs) > 1 {
		return fmt.Sprintf("%d runs", len(s.runs))
	}
	for _, r := range s.runs {
		return fmt.Sprintf("run %d", r.number)
	}
	return ""
}

// runUpdate asks the root helper, then passes its progress on. After the
// restart the new process continues here from the saved command.
func (s *Server) runUpdate(ctx context.Context, relay upstream) {
	manage := s.cfg.Manage
	moved, tries := time.Now(), 0
	var sent time.Time
	var sequence int64 = -1
	for ; ctx.Err() == nil; pause(ctx, 200*time.Millisecond) {
		a, ok := s.activeCommand()
		if !ok || finished(a.Command.State) {
			manage.Cancel()
			return
		}
		p, known := manage.Progress()
		news := known && p.ID == a.Command.ID && p.UpdatedAt.After(a.Seen)
		switch now := time.Now(); {
		case a.Asked.IsZero():
			if runs := s.openRuns(); runs != "" {
				s.waitFor(a, runs)
			} else if !manage.Enabled() {
				s.setCommand("failed", "Remote management was turned off on this workstation.")
			} else if err := manage.Request(a.Command.ID); err != nil {
				log.Printf("could not ask for an update: %v", err)
				s.setCommand("failed", "The listener couldn't write its request. Check the free space on this workstation.")
			} else {
				s.advance(func(a *activeCommand) { a.Asked = now })
				moved = now
			}
		case news:
			moved = now
			s.follow(p)
		case !a.Seen.After(a.Asked) && now.Sub(moved) > helperSilence:
			// File events can be missed, so a new request file goes first.
			if tries++; tries < 3 && manage.Request(a.Command.ID) == nil {
				moved = now
				continue
			}
			s.setCommand("failed", "The update helper didn't start. Run sudo mcatch service enable-management on this workstation again.")
		case now.Sub(moved) > helperStuck:
			if update.Newer(s.cfg.version, a.Command.From) {
				s.advance(func(a *activeCommand) { a.Command.State, a.Command.To = "done", s.cfg.version })
			} else {
				s.setCommand("failed", "The update stopped partway. This workstation is still on "+s.cfg.version+".")
			}
		}
		a, _ = s.activeCommand()
		if a.Sequence != sequence || time.Since(sent) >= keepaliveEvery {
			if _, err := s.report(ctx, relay); err == nil {
				sequence = a.Sequence
			}
			sent = time.Now()
		}
	}
}

func (s *Server) waitFor(a activeCommand, runs string) {
	detail := "Waits for " + runs + " to finish"
	if time.Now().After(a.Expires) {
		s.setCommand("failed", "Gave up after ten minutes, because a test was still running. Try again when it finishes.")
	} else if a.Command.State != "waiting" || a.Command.Detail != detail {
		s.setCommand("waiting", detail)
	}
}

func (s *Server) follow(p model.Command) {
	if !slices.Contains(commandStates["update"], p.State) {
		return
	}
	// The helper checked the service from outside. This process also knows
	// which version it is.
	if p.State == "done" && p.To != s.cfg.version || p.State == "restored" && p.From != s.cfg.version {
		p.State, p.Detail = "failed", "This workstation is running "+s.cfg.version+"."
	}
	s.advance(func(a *activeCommand) {
		a.Seen = p.UpdatedAt
		a.Command.State, a.Command.Percent, a.Command.Detail = p.State, p.Percent, p.Detail
		if p.To != "" {
			a.Command.To = p.To
		}
		if p.State == "waiting" {
			// A run started while the update was on its way. Ask again after it.
			a.Asked = time.Time{}
		}
	})
}

// changeRetention applies at once and survives a restart. Zero hours goes back
// to the configured time.
func (s *Server) changeRetention(hours int) (string, error) {
	limit, current := s.cfg.Retention, s.db.Retention()
	keep := time.Duration(hours) * time.Hour
	if hours == 0 {
		keep = limit
	}
	if keep > limit || hours < 0 {
		return "", fmt.Errorf("This workstation keeps mail for up to %s.", span(limit))
	}
	if waiting := s.db.PendingOlder(keep); keep < current && waiting > 0 {
		return "", fmt.Errorf("%s older than %s still have to reach the relay. Try again once they have uploaded.", count(waiting, "email"), span(keep))
	}
	var err error
	if keep == limit {
		err = s.db.Forget(retentionKey)
	} else {
		err = s.db.Save(retentionKey, hours)
	}
	if err == nil {
		err = s.db.SetRetention(keep)
	}
	if err == nil {
		err = s.db.Prune()
	}
	if err != nil {
		log.Printf("could not change retention: %v", err)
		return "", errors.New("The new setting couldn't be saved. Check the free space on this workstation.")
	}
	detail := "Keeping mail for " + span(keep) + "."
	if freed := s.reclaim(); freed > 0 {
		detail += " Freed " + bytesText(freed) + "."
	}
	return detail, nil
}

// reclaim makes the database file smaller when that is worth a short pause.
func (s *Server) reclaim() int64 {
	usage, err := s.db.Usage()
	free, _, diskErr := diskSpace(s.cfg.Dir)
	if err != nil || diskErr != nil || usage.Spare < 16<<20 || usage.Spare < usage.File/4 || usage.File-usage.Spare+spareRoom > free {
		return 0
	}
	freed, err := s.db.Compact()
	if err != nil {
		log.Printf("could not shrink the inbox file: %v", err)
	}
	return freed
}

func diskSpace(dir string) (free, total int64, err error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(dir, &st); err != nil {
		return 0, 0, err
	}
	return int64(st.Bavail) * int64(st.Bsize), int64(st.Blocks) * int64(st.Bsize), nil
}

func count(n int, noun string) string {
	if n == 1 {
		return "1 " + noun
	}
	return fmt.Sprintf("%d %ss", n, noun)
}

func span(d time.Duration) string {
	hours := int(d / time.Hour)
	switch {
	case hours >= 24 && hours%24 == 0:
		return count(hours/24, "day")
	case hours >= 1:
		return count(hours, "hour")
	default:
		return count(max(1, int(d/time.Minute)), "minute")
	}
}

// bytesText matches how both desktop systems show free space.
func bytesText(n int64) string {
	value, unit := float64(n), "bytes"
	for _, next := range []string{"KB", "MB", "GB", "TB"} {
		if value < 1000 {
			break
		}
		value, unit = value/1000, next
	}
	if value < 10 && unit != "bytes" {
		return fmt.Sprintf("%.1f %s", value, unit)
	}
	return fmt.Sprintf("%.0f %s", value, unit)
}

package server

import (
	"context"
	"crypto/subtle"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/smtp"
	"slices"
	"time"

	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

const (
	lowSpace     = 2_000_000_000 // bytes
	spareRoom    = 64 << 20      // left free while the inbox file is copied
	clockLimit   = 5 * time.Second
	probeKey     = "diagnostic"
	probeHeader  = "X-Mailcatcher-Diagnostic"
	probeAddress = "diagnostics@mailcatcher.invalid"
)

// diagnose follows an email's path. Every step measures the real thing, and a
// failed step does not stop the ones after it.
func (s *Server) diagnose(ctx context.Context, relay upstream) {
	checks := []struct {
		name string
		run  func(context.Context, upstream) model.DiagnosticStep
	}{{"smtp", s.checkSMTP}, {"capture", s.checkCapture}, {"space", s.checkSpace}, {"upload", s.checkUpload}, {"clock", s.checkClock}}
	steps := make([]model.DiagnosticStep, len(checks))
	for i, c := range checks {
		steps[i] = model.DiagnosticStep{Name: c.name, State: "waiting"}
	}
	show := func(state string) {
		s.advance(func(a *activeCommand) { a.Command.State, a.Command.Steps = state, slices.Clone(steps) })
	}
	for i, c := range checks {
		steps[i].State = "running"
		show("checking")
		_, _ = s.report(ctx, relay)
		if ctx.Err() != nil {
			return
		}
		limited, cancel := context.WithTimeout(ctx, 20*time.Second)
		steps[i] = c.run(limited, relay)
		cancel()
		steps[i].Name = c.name
	}
	show("done")
}

func good(format string, args ...any) model.DiagnosticStep {
	return model.DiagnosticStep{State: "ok", Detail: fmt.Sprintf(format, args...)}
}

func problem(format string, args ...any) model.DiagnosticStep {
	return model.DiagnosticStep{State: "problem", Detail: fmt.Sprintf(format, args...)}
}

func millis(since time.Time) int64 { return max(1, time.Since(since).Milliseconds()) }

func (s *Server) dialSMTP(ctx context.Context) (*smtp.Client, error) {
	conn, err := (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "tcp", s.SMTPAddress())
	if err != nil {
		return nil, err
	}
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	c, err := smtp.NewClient(conn, "localhost")
	if err == nil {
		err = c.Hello("localhost")
	}
	if err != nil {
		conn.Close()
		return nil, err
	}
	return c, nil
}

func (s *Server) checkSMTP(ctx context.Context, _ upstream) model.DiagnosticStep {
	began := time.Now()
	c, err := s.dialSMTP(ctx)
	if err != nil {
		return problem("%s didn't answer. Restart Mailcatcher on this workstation.", s.SMTPAddress())
	}
	took := millis(began)
	_ = c.Quit()
	return good("Accepted in %d ms", took)
}

// deliverMain is the everyday port. It also recognizes the test email.
func (s *Server) deliverMain() func(*model.Message) error {
	next := s.deliver("", "", "")
	return func(m *model.Message) error {
		if s.isProbe(m) {
			return s.captureProbe(m)
		}
		return next(m)
	}
}

func (s *Server) isProbe(m *model.Message) bool {
	values := m.Headers[probeHeader]
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	return s.fleet.probe != "" && len(values) == 1 && subtle.ConstantTimeCompare([]byte(values[0]), []byte(s.fleet.probe)) == 1
}

// captureProbe writes, reads back and removes the test email. It goes through
// the same encryption and disk as real mail but never enters the inbox, so
// nothing can list, upload, announce or remember it.
func (s *Server) captureProbe(m *model.Message) error {
	err := s.db.Save(probeKey, m)
	var back model.Message
	if err == nil {
		err = s.db.Load(probeKey, &back)
	}
	if err == nil && back.Source != m.Source {
		err = errors.New("the stored test email differs")
	}
	return errors.Join(err, s.db.Forget(probeKey))
}

func (s *Server) checkCapture(ctx context.Context, _ upstream) model.DiagnosticStep {
	secret := store.Random(24)
	s.fleet.mu.Lock()
	s.fleet.probe = secret
	s.fleet.mu.Unlock()
	defer func() {
		s.fleet.mu.Lock()
		s.fleet.probe = ""
		s.fleet.mu.Unlock()
	}()
	began := time.Now()
	c, err := s.dialSMTP(ctx)
	if err != nil {
		return problem("Not tested, because the SMTP port didn't answer.")
	}
	defer c.Close()
	err = c.Mail(probeAddress)
	if err == nil {
		err = c.Rcpt(probeAddress)
	}
	if err == nil {
		w, dataErr := c.Data()
		if err = dataErr; err == nil {
			fmt.Fprintf(w, "From: %s\r\nTo: %[1]s\r\nSubject: Mailcatcher diagnostics\r\n%s: %s\r\n\r\nA test email. It is removed right away.\r\n", probeAddress, probeHeader, secret)
			err = w.Close()
		}
	}
	if err != nil {
		return problem("The test email couldn't be saved. Check the free space on this workstation.")
	}
	return good("Captured in %d ms, then removed", millis(began))
}

func (s *Server) checkSpace(context.Context, upstream) model.DiagnosticStep {
	free, _, err := diskSpace(s.cfg.Dir)
	if err != nil {
		return problem("Couldn't read the free space.")
	}
	return s.judgeSpace(free)
}

func (s *Server) judgeSpace(free int64) model.DiagnosticStep {
	if free >= lowSpace {
		return good("%s left", bytesText(free))
	}
	step := problem("%s left", bytesText(free))
	hours, frees, held := s.shorterRetention(free, lowSpace-free)
	if step.Hours, step.Frees = hours, frees; hours == 0 {
		step.Detail += fmt.Sprintf(". Mailcatcher uses %s, so clear space elsewhere on this disk", bytesText(held))
	}
	return step
}

// shorterRetention finds the longest time that still frees enough. It never
// suggests one that would delete mail the relay doesn't have yet.
func (s *Server) shorterRetention(free, need int64) (hours int, frees, held int64) {
	current := s.db.Retention()
	var choices []int
	for day := min(int((current-1)/(24*time.Hour)), 60); day > 0; day-- {
		choices = append(choices, day*24)
	}
	ages := []time.Duration{}
	for _, h := range append(choices, 12, 6, 3, 1) {
		if age := time.Duration(h) * time.Hour; age < current {
			ages = append(ages, age)
		}
	}
	usage, err := s.db.Usage(ages...)
	if err != nil {
		return 0, 0, 0
	}
	for i, age := range ages {
		frees := usage.Spare + usage.Older[i]
		// Making the file smaller first needs room for what stays.
		fits := usage.File-frees+spareRoom <= free
		if frees >= need && fits && s.db.CanCompact() && s.db.PendingOlder(age) == 0 {
			return int(age / time.Hour), frees, usage.File
		}
	}
	return 0, 0, usage.File
}

// checkUpload sends an email that expired long ago. The relay reads it and
// answers 410 before it stores anything, so the whole route gets tested.
func (s *Server) checkUpload(ctx context.Context, relay upstream) model.DiagnosticStep {
	at := time.Unix(1, 0).UTC()
	expired := transfer{Origin: store.Random(32), ID: store.NewID(at), CapturedAt: at, Revision: 1, Raw: []byte("Subject: Mailcatcher diagnostics\r\n\r\n")}
	began := time.Now()
	status, err := relay.request(ctx, "/v1/upload?history=1", expired, nil)
	switch {
	case status == http.StatusGone:
		return good("%d ms", millis(began))
	case status == http.StatusUnauthorized || status == http.StatusForbidden:
		return problem("The relay no longer accepts this workstation. Pair it again.")
	case status == 0 && err != nil:
		return problem("Couldn't reach the relay. Check this workstation's network.")
	default:
		return problem("The relay answered HTTP %d. Check the proxy in front of it.", status)
	}
}

func (s *Server) checkClock(ctx context.Context, relay upstream) model.DiagnosticStep {
	sent := time.Now()
	reply, err := s.report(ctx, relay)
	received := time.Now()
	if err != nil || reply.Time.IsZero() {
		return problem("Couldn't read the relay's clock.")
	}
	// The relay read its clock about halfway through the request.
	middle := sent.Add(received.Sub(sent) / 2)
	return judgeClock(middle.Round(0).Sub(reply.Time))
}

func judgeClock(ahead time.Duration) model.DiagnosticStep {
	apart, side := ahead, "ahead of"
	if ahead < 0 {
		apart, side = -ahead, "behind"
	}
	if apart <= clockLimit {
		return good("%.1f s apart", apart.Seconds())
	}
	text := fmt.Sprintf("%.0f s", apart.Seconds())
	if apart >= 2*time.Minute {
		text = span(apart)
	}
	return problem("%s %s the relay. Turn on automatic time on this workstation.", text, side)
}

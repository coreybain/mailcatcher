// Package capture accepts local development mail and inspects it without
// delivering the message, following links or fetching external resources.
package capture

import (
	"errors"
	"io"
	"net"
	"time"

	"github.com/emersion/go-smtp"

	"mailcatcher/internal/model"
)

const MaxMessageBytes = 10 << 20

// Bound concurrent payloads across the default listener and all test runs.
var inFlight = make(chan struct{}, 4)

// Serve owns a loopback listener until it is closed. Each accepted message goes
// to deliver, which must persist it before returning nil. Run identity belongs
// to the listener, never to a client-supplied header.
func Serve(l net.Listener, deliver func(*model.Message) error) error {
	addr, ok := l.Addr().(*net.TCPAddr)
	if !ok || !addr.IP.IsLoopback() {
		l.Close()
		return errors.New("SMTP requires a loopback TCP address")
	}
	s := smtp.NewServer(smtp.BackendFunc(func(*smtp.Conn) (smtp.Session, error) {
		return &session{deliver: deliver}, nil
	}))
	s.Domain = "localhost"
	s.MaxMessageBytes = MaxMessageBytes
	s.MaxRecipients = 100
	s.MaxLineLength = 64 << 10 // Some templates and embedded assets arrive unfolded.
	s.ReadTimeout = 45 * time.Second
	s.WriteTimeout = 15 * time.Second
	s.EnableSMTPUTF8 = true
	defer s.Close()
	if err := s.Serve(l); !errors.Is(err, net.ErrClosed) {
		return err
	}
	return nil
}

type session struct {
	deliver    func(*model.Message) error
	from       string
	recipients []string
	started    time.Time
}

func (s *session) Logout() error { return nil }

func (s *session) Reset() {
	s.from = ""
	s.recipients = nil
	s.started = time.Time{}
}

func (s *session) Mail(from string, _ *smtp.MailOptions) error {
	s.Reset()
	s.started = time.Now()
	s.from = from
	return nil
}

func (s *session) Rcpt(to string, _ *smtp.RcptOptions) error {
	s.recipients = append(s.recipients, to)
	return nil
}

// Queue brief bursts without buffering every message body in memory.
func waitForSlot(timeout time.Duration) error {
	select {
	case inFlight <- struct{}{}:
		return nil
	case <-time.After(timeout):
		return &smtp.SMTPError{Code: 452, EnhancedCode: smtp.EnhancedCode{4, 3, 1}, Message: "Busy, retry this message"}
	}
}

func (s *session) Data(r io.Reader) error {
	if err := waitForSlot(10 * time.Second); err != nil {
		return err
	}
	defer func() { <-inFlight }()
	raw, err := io.ReadAll(io.LimitReader(r, MaxMessageBytes+1))
	if errors.Is(err, smtp.ErrDataTooLarge) || len(raw) > MaxMessageBytes {
		return smtp.ErrDataTooLarge
	}
	if err != nil {
		return &smtp.SMTPError{Code: 451, EnhancedCode: smtp.EnhancedCode{4, 4, 2}, Message: "Incomplete transfer"}
	}
	msg := Parse(raw, s.from, s.recipients)
	msg.SMTPMillis = time.Since(s.started).Milliseconds()
	if err := s.deliver(msg); err != nil {
		return &smtp.SMTPError{Code: 451, EnhancedCode: smtp.EnhancedCode{4, 3, 0}, Message: "Could not save message"}
	}
	return nil
}

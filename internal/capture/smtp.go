// Package capture accepts local development mail and inspects it without
// delivering the message, following links or fetching external resources.
package capture

import (
	"errors"
	"io"
	"net"
	"sync"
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
	return ServeScript(l, deliver, nil)
}

// Script makes a temporary port misbehave on purpose. Begin returns the script
// for one attempt to send. The everyday listeners never have one.
type Script interface{ Begin() Attempt }

// Attempt answers each stage of one transaction. An error becomes the reply.
type Attempt interface {
	Recipient(address string) error
	// Message sees the parsed email before it is stored. ErrDrop answers 421
	// and closes the connection. The script may use hold to wait.
	Message(m *model.Message, hold func(time.Duration) error) error
	// End reports whether the email was stored. It always runs, also when the
	// sender gives up before the email itself.
	End(stored bool)
}

var (
	ErrDrop = errors.New("drop the connection")
	// ErrHungUp means the sender left while the script held its email.
	ErrHungUp = errors.New("the sender closed the connection")
)

// ServeScript is Serve with a script for every transaction.
func ServeScript(l net.Listener, deliver func(*model.Message) error, script Script) error {
	addr, ok := l.Addr().(*net.TCPAddr)
	if !ok || !addr.IP.IsLoopback() {
		l.Close()
		return errors.New("SMTP requires a loopback TCP address")
	}
	if script != nil {
		l = heldListener{l}
	}
	s := smtp.NewServer(smtp.BackendFunc(func(c *smtp.Conn) (smtp.Session, error) {
		return &session{deliver: deliver, script: script, conn: c.Conn()}, nil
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

	script  Script
	conn    net.Conn
	mu      sync.Mutex // The server can log out while a script waits.
	attempt Attempt
}

func (s *session) current() Attempt {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.attempt
}

func (s *session) Logout() error {
	s.end(false)
	return nil
}

func (s *session) end(stored bool) {
	s.mu.Lock()
	attempt := s.attempt
	s.attempt = nil
	s.mu.Unlock()
	if attempt != nil {
		attempt.End(stored)
	}
}

func (s *session) Reset() {
	s.end(false)
	s.from = ""
	s.recipients = nil
	s.started = time.Time{}
}

func (s *session) Mail(from string, _ *smtp.MailOptions) error {
	s.Reset()
	s.started = time.Now()
	s.from = from
	if s.script != nil {
		attempt := s.script.Begin()
		s.mu.Lock()
		s.attempt = attempt
		s.mu.Unlock()
	}
	return nil
}

func (s *session) Rcpt(to string, _ *smtp.RcptOptions) error {
	if attempt := s.current(); attempt != nil {
		if err := attempt.Recipient(to); err != nil {
			return err
		}
	}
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
	held := true
	release := func() {
		if held {
			held = false
			<-inFlight
		}
	}
	defer release()
	raw, err := io.ReadAll(io.LimitReader(r, MaxMessageBytes+1))
	if errors.Is(err, smtp.ErrDataTooLarge) || len(raw) > MaxMessageBytes {
		return smtp.ErrDataTooLarge
	}
	if err != nil {
		return &smtp.SMTPError{Code: 451, EnhancedCode: smtp.EnhancedCode{4, 4, 2}, Message: "Incomplete transfer"}
	}
	msg := Parse(raw, s.from, s.recipients)
	msg.SMTPMillis = time.Since(s.started).Milliseconds()
	if attempt := s.current(); attempt != nil {
		// A script can wait. Other listeners share these slots.
		release()
		if err := s.follow(attempt, msg); err != nil {
			return err
		}
	}
	if err := s.deliver(msg); err != nil {
		return &smtp.SMTPError{Code: 451, EnhancedCode: smtp.EnhancedCode{4, 3, 0}, Message: "Could not save message"}
	}
	s.end(true)
	return nil
}

func (s *session) follow(attempt Attempt, msg *model.Message) error {
	err := attempt.Message(msg, s.conn.(*heldConn).hold)
	if errors.Is(err, ErrDrop) {
		// The library cannot close after a reply, so answer here.
		_ = s.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		_, _ = io.WriteString(s.conn, "421 4.3.2 Closing connection\r\n")
		s.conn.Close()
	}
	return err
}

// heldConn notices a sender that hangs up while a script holds its email. A
// byte read while waiting goes back to the SMTP server.
type heldListener struct{ net.Listener }

func (l heldListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return &heldConn{Conn: c}, nil
}

type heldConn struct {
	net.Conn
	early []byte
}

func (c *heldConn) Read(b []byte) (int, error) {
	if len(c.early) > 0 && len(b) > 0 {
		n := copy(b, c.early)
		c.early = c.early[n:]
		return n, nil
	}
	return c.Conn.Read(b)
}

func (c *heldConn) hold(wait time.Duration) error {
	until := time.Now().Add(wait)
	if err := c.SetReadDeadline(until); err != nil {
		return ErrHungUp
	}
	var b [1]byte
	n, err := c.Conn.Read(b[:])
	if n == 1 {
		c.early = append(c.early, b[0])
		time.Sleep(time.Until(until))
		return nil
	}
	if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
		return c.SetReadDeadline(time.Time{})
	}
	return ErrHungUp
}

package capture

import (
	"errors"
	"fmt"
	"io"
	"net"
	"net/smtp"
	"net/textproto"
	"slices"
	"strings"
	"testing"
	"time"

	gosmtp "github.com/emersion/go-smtp"

	"mailcatcher/internal/model"
)

func startListener(t *testing.T, deliver func(*model.Message) error) *smtp.Client {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- Serve(l, deliver) }()
	t.Cleanup(func() {
		l.Close()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(5 * time.Second):
			t.Error("SMTP listener did not shut down")
		}
	})
	conn, err := net.DialTimeout("tcp", l.Addr().String(), 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	client, err := smtp.NewClient(conn, "localhost")
	if err != nil {
		t.Fatal(err)
	}
	if err := client.Hello("localhost"); err != nil {
		t.Fatal(err)
	}
	return client
}

func submit(t *testing.T, client *smtp.Client, raw string) error {
	t.Helper()
	w, err := client.Data()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(w, raw); err != nil {
		t.Fatal(err)
	}
	return w.Close()
}

func TestSMTPTransactions(t *testing.T) {
	saved := make(chan *model.Message, 2)
	client := startListener(t, func(m *model.Message) error {
		saved <- m
		return nil
	})
	raw := headers + "\r\n.One\r\n..Two\r\n.\r\nstill here\r\n"
	for _, tc := range []struct {
		from       string
		recipients []string
	}{
		{"bounce@dev.test", []string{"visible@dev.test", "hidden@dev.test"}},
		{"", []string{"other@dev.test"}},
	} {
		if err := client.Mail(tc.from); err != nil {
			t.Fatal(err)
		}
		for _, to := range tc.recipients {
			if err := client.Rcpt(to); err != nil {
				t.Fatal(err)
			}
		}
		time.Sleep(3 * time.Millisecond)
		if err := submit(t, client, raw); err != nil {
			t.Fatal(err)
		}
		select {
		case m := <-saved:
			if m.MailFrom != tc.from || !slices.Equal(m.RcptTo, tc.recipients) || m.Source != raw || m.Size != int64(len(raw)) || m.SMTPMillis < 2 {
				t.Errorf("incorrect SMTP transaction: from %q to %q in %d ms, source %q", m.MailFrom, m.RcptTo, m.SMTPMillis, m.Source)
			}
		default:
			t.Fatal("server acknowledged message before persistence")
		}
	}
	if err := client.Quit(); err != nil {
		t.Fatal(err)
	}
}

func TestSMTPFailures(t *testing.T) {
	client := startListener(t, func(m *model.Message) error { return errors.New("private details") })
	if err := client.Text.PrintfLine("MAIL FROM:<test@dev.test> SIZE=%d", MaxMessageBytes+1); err != nil {
		t.Fatal(err)
	}
	if _, _, err := client.Text.ReadResponse(552); err != nil {
		t.Fatal(err)
	}
	if err := client.Mail("hello@dev.test"); err != nil {
		t.Fatal(err)
	}
	if err := client.Rcpt("recipient@dev.test"); err != nil {
		t.Fatal(err)
	}
	err := submit(t, client, headers+"\r\nHello\r\n")
	var status *textproto.Error
	if !errors.As(err, &status) || status.Code != 451 || strings.Contains(status.Msg, "private details") {
		t.Fatalf("expected a temporary failure without storage details, got %v", err)
	}
}

func TestSMTPBurstAcrossRuns(t *testing.T) {
	const count = 10
	saved := make(chan string, count)
	writers := make([]io.WriteCloser, count)
	// Begin every DATA transaction before finishing any of them. The first
	// four occupy the shared slots while all the other runs are submitting.
	for i := range writers {
		client := startListener(t, func(m *model.Message) error {
			saved <- m.Text
			return nil
		})
		if err := client.Mail("hello@dev.test"); err != nil {
			t.Fatal(err)
		}
		if err := client.Rcpt("recipient@dev.test"); err != nil {
			t.Fatal(err)
		}
		w, err := client.Data()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fmt.Fprintf(w, "%s\r\nrun-%d\r\n", headers, i); err != nil {
			t.Fatal(err)
		}
		writers[i] = w
	}
	results := make(chan error, count)
	for _, w := range writers {
		go func() { results <- w.Close() }()
	}
	for range count {
		if err := <-results; err != nil {
			t.Error(err)
		}
	}
	if len(saved) != count {
		t.Fatalf("saved %d of %d messages", len(saved), count)
	}
	var got []string
	for range count {
		got = append(got, <-saved)
	}
	slices.Sort(got)
	for i, text := range got {
		if text != fmt.Sprintf("run-%d\r\n", i) {
			t.Fatalf("unexpected messages: %q", got)
		}
	}
}

func TestSlotTimeout(t *testing.T) {
	for range cap(inFlight) {
		inFlight <- struct{}{}
		defer func() { <-inFlight }()
	}
	const wait = 10 * time.Millisecond
	start := time.Now()
	err := waitForSlot(wait)
	var status *gosmtp.SMTPError
	if !errors.As(err, &status) || status.Code != 452 || time.Since(start) < wait {
		t.Fatalf("expected a temporary SMTP failure after waiting for capacity, got %v", err)
	}
}

type wildcardListener struct {
	net.Listener
	closed bool
}

func (*wildcardListener) Addr() net.Addr { return &net.TCPAddr{IP: net.IPv4zero} }
func (l *wildcardListener) Close() error { l.closed = true; return nil }

func TestRequiresLoopback(t *testing.T) {
	l := new(wildcardListener)
	if err := Serve(l, nil); err == nil || !l.closed {
		t.Fatal("expected a non-loopback socket to be rejected and closed")
	}
}

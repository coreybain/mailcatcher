package server

import (
	"fmt"
	"net"
	"net/smtp"
	"net/textproto"
	"slices"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/model"
)

func init() { simulationPort = 0 }

func smtpSend(addr, from string, to []string, raw string) error {
	return smtp.SendMail(addr, nil, from, to, []byte(raw))
}

func email(id string) string {
	return "Message-ID: " + id + "\r\nSubject: Your quote\r\n\r\nhi\r\n"
}

func (i *instance) simulate(t *testing.T, body object) (sim model.Simulation, addr string) {
	t.Helper()
	i.request(t, "POST", "simulations", i.owner, body, 201, &sim)
	return sim, fmt.Sprintf("%s:%d", sim.Host, sim.Port)
}

func (i *instance) simulated(t *testing.T, id string) (sim model.Simulation) {
	t.Helper()
	i.request(t, "GET", "simulations/"+id, i.owner, nil, 200, &sim)
	return
}

func lines(sim model.Simulation) (out []string) {
	for _, e := range sim.Log {
		out = append(out, e.Kind+": "+e.Text)
	}
	return
}

func code(err error) int {
	if e, ok := err.(*textproto.Error); ok {
		return e.Code
	}
	return 0
}

func TestSimulateReject(t *testing.T) {
	box := start(t, Config{Name: "Mac"})
	sim, addr := box.simulate(t, object{"scenario": "reject", "count": 2})
	if sim.Left != 2 || sim.Count != 2 || sim.Finished || time.Until(sim.ExpiresAt) > simulationLength || len(sim.Log) != 0 {
		t.Fatal(sim)
	}
	try := func(id string) int { return code(smtpSend(addr, "a@one.test", []string{"b@one.test"}, email(id))) }
	if got := []int{try("<one@app>"), try("<two@app>"), try("<one@app>")}; !slices.Equal(got, []int{451, 451, 0}) {
		t.Fatal(got)
	}
	got := box.simulated(t, sim.ID)
	if !got.Finished || got.Left != 0 || !slices.Equal(lines(got), []string{
		"note: Attempt from localhost", "rejected: 451 rejected",
		"note: Attempt from localhost", "rejected: 451 rejected", // a different email, so not "same"
		"note: Attempt, same Message-ID", "accepted: 250 accepted",
	}) {
		t.Fatal(got)
	}
	if m := box.messages(t, box.owner); len(m) != 1 || m[0].Subject != "Your quote" {
		t.Fatal("accepted mail is captured as usual", m)
	}
}

func TestSimulateDelay(t *testing.T) {
	box := start(t, Config{Name: "Mac"})
	sim, addr := box.simulate(t, object{"scenario": "delay", "seconds": 1})
	began := time.Now()
	held := make(chan error, 1)
	go func() { held <- smtpSend(addr, "a@one.test", []string{"b@one.test"}, email("<one@app>")) }()
	eventually(t, func() bool { return len(box.simulated(t, sim.ID).Log) == 2 })
	send(t, box.SMTPAddress(), "ordinary") // The everyday port keeps its pace.
	if time.Since(began) > 900*time.Millisecond {
		t.Fatal("the delay slowed the ordinary port")
	}
	if err := <-held; err != nil || time.Since(began) < time.Second {
		t.Fatal(err, time.Since(began))
	}
	if got := box.simulated(t, sim.ID); !got.Finished || !slices.Equal(lines(got), []string{"note: Attempt from localhost", "note: Holding for 1 second", "accepted: 250 accepted after 1 s"}) {
		t.Fatal(got)
	}

	// An app that gives up first must not appear to have succeeded.
	sim, addr = box.simulate(t, object{"scenario": "delay", "seconds": 30})
	conn, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprint(conn, "HELO x\r\nMAIL FROM:<a@one.test>\r\nRCPT TO:<b@one.test>\r\nDATA\r\n")
	eventually(t, func() bool {
		b := make([]byte, 512)
		n, _ := conn.Read(b)
		return strings.Contains(string(b[:n]), "354")
	})
	fmt.Fprint(conn, email("<two@app>")+".\r\n")
	eventually(t, func() bool { return len(box.simulated(t, sim.ID).Log) == 2 })
	conn.Close()
	eventually(t, func() bool { return box.simulated(t, sim.ID).Finished })
	if got := lines(box.simulated(t, sim.ID)); len(got) != 3 || !strings.HasPrefix(got[2], "note: Your app hung up after") {
		t.Fatal(got)
	}
	if len(box.messages(t, box.owner)) != 2 {
		t.Fatal("captured an email that its sender gave up on")
	}
}

func TestSimulateRecipient(t *testing.T) {
	box := start(t, Config{Name: "Mac"})
	sim, addr := box.simulate(t, object{"scenario": "recipient", "recipient": "sam@westlake.test"})
	c, err := smtp.Dial(addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	deliver := func() []int {
		var codes []int
		if err := c.Mail("a@one.test"); err != nil {
			t.Fatal(err)
		}
		for _, to := range []string{"Sam@westlake.test", "dana@harbour.test"} {
			codes = append(codes, code(c.Rcpt(to)))
		}
		w, err := c.Data()
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprint(w, email("<one@app>"))
		return append(codes, code(w.Close()))
	}
	if got := deliver(); !slices.Equal(got, []int{550, 0, 0}) {
		t.Fatal(got)
	}
	want := []string{"note: Attempt from localhost", "note: To Sam@westlake.test", "rejected: 550 rejected", "note: To dana@harbour.test", "accepted: 250 accepted"}
	if got := box.simulated(t, sim.ID); !got.Finished || !slices.Equal(lines(got), want) {
		t.Fatal(got)
	}
	if got := deliver(); !slices.Equal(got, []int{0, 0, 0}) {
		t.Fatal(got)
	}
	want = append(want, "note: Attempt, same Message-ID", "accepted: 250 accepted")
	if got := lines(box.simulated(t, sim.ID)); !slices.Equal(got, want) {
		t.Fatal(got)
	}
	m := box.messages(t, box.owner)
	if len(m) != 2 || !slices.Equal(m[1].RcptTo, []string{"dana@harbour.test"}) {
		t.Fatal(m)
	}
}

func TestSimulateDrop(t *testing.T) {
	box := start(t, Config{Name: "Mac"})
	sim, addr := box.simulate(t, object{"scenario": "drop"})
	c, err := smtp.Dial(addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := c.Mail("a@one.test"); err != nil {
		t.Fatal(err)
	}
	if err := c.Rcpt("b@one.test"); err != nil {
		t.Fatal(err)
	}
	w, err := c.Data()
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprint(w, email("<one@app>"))
	if err := w.Close(); code(err) != 421 {
		t.Fatal(err)
	}
	if err := c.Noop(); err == nil {
		t.Fatal("the connection stayed open")
	}
	if err := smtpSend(addr, "a@one.test", []string{"b@one.test"}, email("<one@app>")); err != nil {
		t.Fatal(err)
	}
	if got := box.simulated(t, sim.ID); !got.Finished || !slices.Equal(lines(got), []string{
		"note: Attempt from localhost", "rejected: 421 connection closed", "note: Attempt, same Message-ID", "accepted: 250 accepted",
	}) {
		t.Fatal(got)
	}
}

func TestSimulationLifecycle(t *testing.T) {
	box := start(t, Config{Name: "Mac"})
	for _, body := range []object{
		{"scenario": "reject", "count": 101}, {"scenario": "reject", "count": -1}, {"scenario": "delay", "seconds": 121},
		{"scenario": "recipient", "recipient": "Sam <sam@one.test>"}, {"scenario": "recipient", "recipient": "a@b\r\nx"}, {"scenario": ""},
	} {
		box.request(t, "POST", "simulations", box.owner, body, 400, nil)
	}
	sim, addr := box.simulate(t, object{"scenario": "reject", "count": 1})
	var busy struct{ ID string }
	box.request(t, "POST", "simulations", box.owner, object{"scenario": "drop"}, 409, &busy)
	if busy.ID != sim.ID {
		t.Fatal(busy)
	}
	if err := smtpSend(addr, "a@one.test", []string{"b@one.test"}, "Subject: no ID\r\n\r\n"); code(err) != 451 {
		t.Fatal(err)
	}
	// Without a Message-ID there is nothing to call the same.
	if err := smtpSend(addr, "a@one.test", []string{"b@one.test"}, "Subject: no ID\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	if got := lines(box.simulated(t, sim.ID)); got[2] != "note: Attempt from localhost" {
		t.Fatal(got)
	}
	// A finished one makes way for the next.
	next, addr := box.simulate(t, object{"scenario": "drop"})
	box.request(t, "GET", "simulations/"+sim.ID, box.owner, nil, 404, nil)
	box.request(t, "DELETE", "simulations/"+next.ID, box.owner, nil, 200, nil)
	if conn, err := net.Dial("tcp", addr); err == nil {
		conn.Close()
		t.Fatal("the port stayed open")
	}
	send(t, box.SMTPAddress(), "ordinary")
}

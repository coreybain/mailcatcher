package capture

import (
	"fmt"
	"strings"
	"testing"

	"mailcatcher/internal/model"
)

type customer struct {
	name, address, reference, date, total, path string
	rows                                        [][2]string
}

var (
	priya = customer{"Priya Shah", "priya@northside.test", "Q-2041", "11 January", "$4,620", "/q/2041", [][2]string{{"Switchboard upgrade", "$2,850"}, {"LED workshop lights", "$1,350"}, {"Site visit and testing", "$420"}}}
	kit   = customer{"Jean-Luc van der Berg", "jl.vanderberg+test@westlake.example", "Q-17", "3 May 2027", "$89.00", "/q/17?ref=abc", [][2]string{{"New tap", "$89.00"}}}
)

func quoteMail(c customer, change func(string) string) *model.Message {
	first, _, _ := strings.Cut(c.name, " ")
	var rows strings.Builder
	for i, row := range c.rows {
		fmt.Fprintf(&rows, `<tr style="background:%s"><td>%s</td><td>%d</td><td align="right">%s</td></tr>`, []string{"#ffffff", "#f6f6f6"}[i%2], row[0], i+1, row[1])
	}
	body := `<div style="display:none">Open your quote ` + c.reference + `</div>
<table width="600"><tr><td><img src="https://cdn.quote.test/logo.png" alt="Harbour Electrical logo"></td><td>Quote ` + c.reference + `</td></tr></table>
<h1 style="color:#17202e">Your quote is ready, ` + first + `</h1>
<p>Hi ` + c.name + `, thanks for showing us around on Thursday.</p>
<p>` + first + `’s copy went to ` + c.address + `. Valid until ` + c.date + `.</p>
<table>` + rows.String() + `<tr><td>Total</td><td></td><td>` + c.total + `</td></tr></table>
<a href="https://app.quote.test` + c.path + `" style="background:#d9560a;color:#ffffff;padding:11px 20px">Review quote</a>
<p>Harbour Electrical, 14 Wharf Road.</p>`
	raw := "From: Harbour Electrical <quotes@quote.test>\r\nTo: " + c.name + " <" + c.address + ">\r\nSubject: Quote " + c.reference + "\r\n" +
		"MIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nQuote " + c.reference + "\r\n" +
		"--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" + body + "\r\n--b--\r\n"
	if change != nil {
		raw = change(raw)
	}
	return Parse([]byte(raw), "quotes@quote.test", []string{c.address})
}

func TestLayoutIgnoresTheRecipient(t *testing.T) {
	a, b := quoteMail(priya, nil), quoteMail(kit, nil)
	if a.Layout == "" || a.Layout != b.Layout {
		t.Errorf("one template gave two layouts:\n%s\n%s", skeleton(a), skeleton(b))
	}
	if a.Digest == "" || a.Digest == b.Digest {
		t.Error("different content must have different digests")
	}
	if again := quoteMail(priya, func(raw string) string { return "Message-ID: <other@quote.test>\r\n" + raw }); again.Digest != a.Digest || again.MessageID != "other@quote.test" {
		t.Error("the same content must have the same digest")
	}
}

func skeleton(m *model.Message) string {
	mask := NewMask(m)
	var out strings.Builder
	Open(m).Body.Walk(func(n *Node) bool {
		if n.Tag == "" {
			out.WriteString(mask.Text(tidy(n.Text)) + "|")
		}
		return true
	})
	return out.String()
}

func TestLayoutKeepsTheDesign(t *testing.T) {
	base := quoteMail(priya, nil).Layout
	swap := func(old, new string) func(string) string {
		return func(raw string) string {
			if !strings.Contains(raw, old) {
				t.Fatalf("nothing to change: %q", old)
			}
			return strings.Replace(raw, old, new, 1)
		}
	}
	for name, change := range map[string]func(string) string{
		"new logo":        swap("logo.png", "badge.png"),
		"logo removed":    swap(`<img src="https://cdn.quote.test/logo.png" alt="Harbour Electrical logo">`, ""),
		"colour":          swap("#d9560a", "#2f6fd6"),
		"padding":         swap("11px 20px", "9px 16px"),
		"fixed sentence":  swap("thanks for showing us around", "thank you for the tour"),
		"button words":    swap("Review quote", "View quote"),
		"link host":       swap("app.quote.test", "staging.quote.test"),
		"label":           swap("<td>Total</td>", "<td>Total with GST</td>"),
		"another section": swap("<p>Harbour", "<p>Need a hand? Reply to this email.</p><p>Harbour"),
		"no plain text":   swap("\r\nContent-Type: text/plain\r\n\r\nQuote Q-2041", "\r\nContent-Type: text/plain\r\n\r\n"),
		"style block":     swap("<div style", "<style>.x{color:red}</style><div style"),
	} {
		if m := quoteMail(priya, change); m.Layout == base || m.Layout == "" {
			t.Errorf("%s did not change the layout", name)
		}
	}
}

func TestMaskText(t *testing.T) {
	mask := NewMask(&model.Message{From: "Harbour Electrical <quotes@harbour.test>", To: "Priya Shah <priya@northside.test>", RcptTo: []string{"booking@harbour.test"}})
	for _, tc := range [][2]string{
		{"Hi Priya Shah, it’s Priya’s turn", "Hi @name, it’s @name turn"},
		{"Total $4,620.00 due 11 January 2027", "Total # due #"},
		{"Total €4.620,00 due Mon, Jan 11", "Total # due #"},
		{"Paid USD 40 at 10:42 am AEST", "Paid # at #"},
		{"1 guest", "# guest"},
		{"3 guests", "# guest"},
		{"Your booking with Harbour", "Your booking with Harbour"},
		{"See https://app.quote.test/q/1?t=abc now", "See app.quote.test now"},
		{"You may march on", "You may march on"},
	} {
		if got := mask.Text(tc[0]); got != tc[1] {
			t.Errorf("%q became %q, want %q", tc[0], got, tc[1])
		}
	}
}

func TestPreheader(t *testing.T) {
	for _, tc := range []struct {
		name, body, text string
		explicit         bool
	}{
		{"hidden", `<div style="display:none;max-height:0;overflow:hidden">Three items, $4,620&nbsp;&zwnj;&nbsp;&zwnj;</div><h1>Your quote</h1>`, "Three items, $4,620", true},
		{"one pixel", `<span style="font-size:1px;color:#ffffff">Ready to review</span><h1>Your quote</h1>`, "Ready to review", true},
		{"style block", `<style>.preheader{display:none}</style><span class="preheader">Ready to review</span><h1>Your quote</h1>`, "Ready to review", true},
		{"first words", `<style>p{color:red}</style><h1>Your quote</h1><p>Thanks for <b>waiting</b>.</p>`, "Your quote Thanks for waiting.", false},
		{"hidden later", `<h1>Your quote</h1><div style="display:none">Mobile only</div>`, "Your quote", false},
		{"alt text", `<img src="cid:a" alt="Harbour logo"><h1>Your quote</h1>`, "Harbour logo Your quote", false},
		{"hidden after a logo", `<img src="cid:a" alt="Harbour logo"><div style="display:none">Three items</div><h1>Your quote</h1>`, "Three items", true},
		{"only padding", `<div style="display:none">&nbsp;&zwnj;</div><h1>Your quote</h1>`, "Your quote", false},
	} {
		if p := parseEmail(email("Quote", tc.body)).Preheader; p == nil || p.Text != tc.text || p.Explicit != tc.explicit {
			t.Errorf("%s: %+v", tc.name, p)
		}
	}
	if p := parseEmail(plainEmail("Quote", "\nHi Priya,\nReady.\n")).Preheader; p == nil || p.Text != "Hi Priya," || p.Explicit {
		t.Errorf("plain text: %+v", p)
	}
	if m := parseEmail(email("Quote", "<img src='https://cdn.test/a.png' alt=''>")); m.Preheader != nil {
		t.Errorf("a picture has no words: %+v", m.Preheader)
	}
}

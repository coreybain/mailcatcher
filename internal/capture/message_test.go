package capture

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"

	"mailcatcher/internal/model"
)

const headers = "From: =?UTF-8?Q?Ren=C3=A9?= <hello@dev.test>\r\n" +
	"To: Booking <bookings@dev.test>\r\n" +
	"Reply-To: support@dev.test\r\n" +
	"Date: Wed, 10 Jun 2026 09:41:02 +1000\r\n" +
	"Message-ID: <booking-1@dev.test>\r\n" +
	"Subject: =?UTF-8?Q?Your_booking_=E2=9C=93?=\r\n"

func requireFinding(t *testing.T, m *model.Message, rule, severity string) {
	t.Helper()
	for _, f := range m.Findings {
		if f.Rule == rule && f.Severity == severity {
			if f.Location == "" || f.Message == "" || (severity != "passed" && f.Fix == "") {
				t.Errorf("incomplete finding: %+v", f)
			}
			return
		}
	}
	t.Errorf("missing %s %s in %+v", severity, rule, m.Findings)
}

func TestParseMIME(t *testing.T) {
	const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVQI12NgAAIAAAUAAarVyFEAAAAASUVORK5CYII="
	const link = "https://booking.test/manage?ref=HL-2841&lang=en"
	raw := headers + strings.Join([]string{
		"X-Mailcatcher-Project: Harbour",
		"X-Mailcatcher-Experiment: cabin-confirmation",
		"X-Mailcatcher-Template: booking-compact",
		"X-Mailcatcher-Tags: CheckOut, Booking, checkout",
		"X-Mailcatcher-Tags: Variant-B",
		"X-Mailcatcher-Run: unrelated",
		"MIME-Version: 1.0",
		"Content-Type: multipart/mixed; boundary=outer", "",
		"--outer",
		"Content-Type: multipart/related; boundary=related", "",
		"--related",
		"Content-Type: multipart/alternative; boundary=inner", "",
		"--inner",
		"Content-Type: text/plain; charset=iso-8859-1",
		"Content-Transfer-Encoding: quoted-printable", "",
		"Caf=E9 (" + strings.ReplaceAll(link, "=", "=3D") + ").",
		"--inner",
		"Content-Type: text/html; charset=UTF-8", "",
		"<img alt=\"\" src=\"cid:icon%40dev.test\"><a href=\"https://booking.test/manage?ref=HL-2841&amp;lang=en\">Manage</a>",
		"--inner--",
		"--related",
		"Content-Type: image/png; name=logo.png",
		"Content-ID: <icon@dev.test>",
		"Content-Transfer-Encoding: base64", "",
		png, "--related--",
		"--outer",
		"Content-Type: text/plain",
		"Content-Disposition: attachment; filename*=utf-8''..%2Fr%C3%A9sum%C3%A9.txt",
		"Content-Transfer-Encoding: base64", "",
		"aGVsbG8=", "--outer--", "",
	}, "\r\n")
	rcpts := []string{"bookings@dev.test", "blind@dev.test"}
	m := Parse([]byte(raw), "bounce@dev.test", rcpts)
	rcpts[0] = "mutated"
	if m.Source != raw || m.SourceBytes != nil || m.Size != int64(len(raw)) || m.Run != "" || m.Workstation != "" {
		t.Fatal("source changed or untrusted run was assigned")
	}
	if m.Subject != "Your booking ✓" || m.From != "René <hello@dev.test>" || m.To != "Booking <bookings@dev.test>" || m.ReplyTo != "support@dev.test" || m.MailFrom != "bounce@dev.test" || !slices.Equal(m.RcptTo, []string{"bookings@dev.test", "blind@dev.test"}) {
		t.Fatal("message and envelope headers were not decoded separately")
	}
	if m.Project != "Harbour" || m.Experiment != "cabin-confirmation" || m.Template != "booking-compact" || !slices.Equal(m.Tags, []string{"checkout", "booking", "variant-b"}) {
		t.Errorf("metadata: %q %q %q %q", m.Project, m.Experiment, m.Template, m.Tags)
	}
	if m.Text != "Café ("+link+")." || !slices.Equal(m.Links, []string{link}) || m.Images != 1 {
		t.Errorf("unexpected text, link count or images: %q %q %d", m.Text, m.Links, m.Images)
	}
	if !strings.Contains(m.HTML, "data:image/png;base64,"+png) || !strings.Contains(m.HTML, "Manage") || strings.Contains(m.HTML, "href") {
		t.Errorf("unexpected preview: %s", m.HTML)
	}
	if len(m.Attachments) != 2 {
		t.Fatalf("got %d attachments", len(m.Attachments))
	}
	wantPlain := model.MIMEPart{Location: "Body.1.1.1", Type: "text/plain", Encoding: "quoted-printable", Charset: "iso-8859-1"}
	if len(m.Parts) != 7 || m.Parts[0].Type != "multipart/mixed" || m.Parts[3] != wantPlain || m.Parts[5].Encoding != "base64" {
		t.Errorf("unexpected MIME tree: %+v", m.Parts)
	}
	picture, file := m.Attachments[0], m.Attachments[1]
	pixels, _ := base64.StdEncoding.DecodeString(png)
	if picture.CID != "icon@dev.test" || picture.Name != "logo.png" || picture.Type != "image/png" || !bytes.Equal(picture.Data, pixels) || file.Name != "résumé.txt" || file.Size != 5 || string(file.Data) != "hello" {
		t.Fatalf("unexpected attachment metadata or payload")
	}
	for _, f := range m.Findings {
		if f.Severity == "error" || f.Severity == "warning" {
			t.Error(f)
		}
	}
	requireFinding(t, m, "mime.no_plain_text", "passed")
	requireFinding(t, m, "image.missing_alt", "passed")
	requireFinding(t, m, "image.missing_cid", "passed")
}

func TestEightBitSource(t *testing.T) {
	raw := []byte(headers + "Content-Type: text/plain; charset=iso-8859-1\r\nContent-Transfer-Encoding: 8bit\r\n\r\nCaf\xe9")
	m := Parse(raw, "", nil)
	encoded, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	var saved model.Message
	if err := json.Unmarshal(encoded, &saved); err != nil {
		t.Fatal(err)
	}
	if saved.Text != "Café" || !bytes.Equal(saved.SourceBytes, raw) {
		t.Errorf("8-bit message did not round-trip through JSON")
	}
}

func TestBookingInspection(t *testing.T) {
	for _, host := range []string{"localhost", "accounts.LOCALHOST.", "127.0.0.2", "[::1]"} {
		t.Run(host, func(t *testing.T) {
			raw := headers + "Content-Type: text/html\r\n\r\n" + fmt.Sprintf("<a href=\"http://%s:8080/view?ref=HL-2841\">View</a>", host)
			m := Parse([]byte(raw), "", nil)
			var warnings []string
			for _, f := range m.Findings {
				switch f.Severity {
				case "error":
					t.Errorf("unexpected error: %+v", f)
				case "warning":
					warnings = append(warnings, f.Rule)
				}
			}
			if !slices.Equal(warnings, []string{"link.localhost", "mime.no_plain_text"}) {
				t.Errorf("unexpected warnings: %q", warnings)
			}
			for _, policy := range []string{"auth.spf", "auth.dkim", "auth.dmarc"} {
				requireFinding(t, m, policy, "unchecked")
			}
		})
	}
}

func TestInspectIssues(t *testing.T) {
	raw := "Subject: Hi {{first_name}}\r\nContent-Type: text/html\r\n\r\n<img src='cid:missing'>"
	m := Parse([]byte(raw), "", nil)
	for _, rule := range []string{"header.from", "header.date", "image.missing_cid"} {
		requireFinding(t, m, rule, "error")
	}
	for _, rule := range []string{"header.message_id", "template.unexpanded", "image.missing_alt"} {
		requireFinding(t, m, rule, "warning")
	}
}

func TestUnreadableMessages(t *testing.T) {
	for _, tc := range []struct{ rule, raw string }{
		{"header.format", "bad header\r\n\r\nHello"},
		{"header.size", "X-Text: " + strings.Repeat("a", maxHeaderBytes) + "\r\n\r\nHello"},
		{"mime.boundary", headers + "Content-Type: multipart/related\r\n\r\nHello"},
		{"mime.boundary", headers + "Content-Type: multipart/mixed; boundary=a\r\n\r\n--a\r\n\r\nUnclosed"},
		{"mime.encoding", headers + "Content-Transfer-Encoding: unknown\r\n\r\nHello"},
		{"mime.decode", headers + "Content-Transfer-Encoding: base64\r\n\r\n%==!"},
		{"mime.charset", headers + "Content-Type: text/plain; charset=invalid\r\n\r\nHello"},
		{"mime.charset", headers + "\r\nHello\xff"},
		{"mime.content_type", headers + "Content-Type: text/plain; charset\r\n\r\nHello"},
		{"mime.limit", headers + "Content-Type: multipart/mixed; boundary=a\r\n\r\n" + strings.Repeat("--a\r\n\r\nHi\r\n", maxParts) + "--a--\r\n"},
	} {
		t.Run(tc.rule, func(t *testing.T) {
			m := Parse([]byte(tc.raw), "", nil)
			if m.Source != tc.raw {
				t.Fatal("original source lost")
			}
			requireFinding(t, m, tc.rule, "error")
			requireFinding(t, m, "inspection.incomplete", "unchecked")
		})
	}
}

func TestHTMLIsStatic(t *testing.T) {
	raw := headers + "Content-Type: text/html\r\n\r\n" +
		"<html><head><base href='https://remote.test'><style>body{background:url(remote.test)}</style>" +
		"<meta http-equiv='refresh' content='0; URL=https://remote.test'><script>ignored()</script></head>" +
		"<body onload='ignored()'><iframe src='https://remote.test'></iframe>" +
		"<div style='color: rgb(20,30,40); padding: 12px 0; background:url(https://remote.test); display:block'>" +
		"<img src='https://remote.test/image' alt='Logo' srcset='https://remote.test/other 2x' onerror='ignored()'>" +
		"<img src='data:image/svg+xml,ignored' alt='Inline'>" +
		"<a href='https://booking.test' ping='https://remote.test'>View &amp; pay</a>" +
		"<a href='javascript:ignored()'>Other</a>" +
		"<form action='https://remote.test'><input type=submit></form>" +
		"<svg><image href='https://remote.test'/></svg>" +
		"<p title='&quot; onload=&quot;ignored'>A &lt;test&gt;</p></div></body></html>"
	m := Parse([]byte(raw), "", nil)
	for _, bad := range []string{"<script", "<style", "<iframe", "<meta", "<base", "<form", "<input", "<svg", "<image", "remote.test", "href=", "javascript:", "src=", "srcset=", "url(", "onerror=", " onload=\"", "<test>"} {
		if strings.Contains(m.HTML, bad) {
			t.Errorf("found %q in %s", bad, m.HTML)
		}
	}
	for _, good := range []string{"color:rgb(20,30,40);", "padding:12px 0;", "display:block;", "View &amp; pay", "A &lt;test&gt;"} {
		if !strings.Contains(m.HTML, good) {
			t.Errorf("missing %q in %s", good, m.HTML)
		}
	}
	if !slices.Equal(m.Links, []string{"https://booking.test"}) || m.Images != 2 {
		t.Errorf("links or images: %q %d", m.Links, m.Images)
	}
	requireFinding(t, m, "link.unsupported", "warning")
}

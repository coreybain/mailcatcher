package diff

import (
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/net/html"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

type version struct {
	logo, line, text                             bool
	total, host, path, reference, expiry, button string
	banner, aside                                bool
	title, call                                  string
	pad                                          int
}

// The mock-up's quote email, version by version, as an email would be built.
func quote(n int) version {
	v := version{total: "$4,200", host: "app.quote.cloud", path: "/q/2038", reference: "Q-2038", expiry: "8 January", button: "background:#2f6fd6;padding:9px 16px", text: true, pad: 48000}
	if n > 13 {
		v = version{logo: true, line: true, total: "$4,620", host: "staging.quote.cloud", path: "/q/2041", reference: "Q-2041", expiry: "11 January", button: "background:#d9560a;padding:11px 20px", pad: 42000}
	}
	v.banner, v.aside, v.title, v.call = n > 10, n > 9, "Your quote is ready", "View quote"
	if n > 11 {
		v.title = "Your quote is ready, Priya"
	}
	if n > 8 {
		v.call = "Review quote"
	}
	return v
}

func (v version) html() string {
	when := func(on bool, s string) string {
		if on {
			return s
		}
		return ""
	}
	cell := `<td style="border-top:1px solid #e4e7ec;padding:9px 0">`
	row := func(a, b, c string) string {
		return `<tr>` + cell + a + `</td>` + cell + b + `</td>` + cell + c + `</td></tr>`
	}
	return `<body style="margin:0;background:#ffffff"><table width="620" align="center"><tr><td style="padding:22px 26px">
<table width="100%"><tr><td>` + when(v.logo, `<img src="https://cdn.quote.cloud/harbour-logo.png" width="24" height="24" alt="Harbour Electrical logo"> `) + `<b style="font-size:15px;color:#14233c">Harbour Electrical</b></td><td align="right" style="font-size:12.5px;color:#5a6473">Quote ` + v.reference + `</td></tr></table>
` + when(v.banner, `<img src="https://cdn.quote.cloud/workshop.jpg" width="560" height="150" alt="Workshop with new lighting">`) + `
<table><tr><td><h1 style="font-size:25px;margin:18px 0 8px">` + v.title + `</h1><p style="color:#5a6473">Thanks for showing us around on Thursday. This covers everything we talked about for the workshop.</p></td>
` + when(v.aside, `<td style="background:#f5f7fa;padding:14px;font-size:12.5px"><b>Dana Okafor</b><br>dana@harbour.test<br>Valid until `+v.expiry+`</td>`) + `</tr></table>
<table width="100%">` + row("Switchboard upgrade", "1", "$2,850") + row("LED workshop lights", "12", "$1,350") + when(v.line, row("Site visit and testing", "1", "$420")) +
		`<tr style="font-weight:700;font-size:17px"><td>Total</td><td></td><td>` + v.total + `</td></tr></table>
<a href="https://` + v.host + v.path + `" style="display:inline-block;color:#ffffff;font-weight:700;border-radius:7px;` + v.button + `">` + v.call + `</a>
<p style="font-size:11px;color:#a9a9ae">Harbour Electrical, 14 Wharf Road. You received this because you asked for a quote. Prices include GST.</p>
</td></tr></table></body>`
}

func send(subject, plain, body string, extra string) *model.Message {
	raw := "From: Harbour Electrical <quotes@quote.cloud>\r\nTo: Priya Shah <priya@northside.test>\r\nSubject: " + subject + "\r\n" + extra + "MIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary=b\r\n\r\n"
	if plain != "" {
		raw += "--b\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n" + plain + "\r\n"
	}
	raw += "--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" + body + "\r\n--b--\r\n"
	return capture.Parse([]byte(raw), "quotes@quote.cloud", []string{"priya@northside.test"})
}

func (v version) message() *model.Message {
	plain := ""
	if v.text {
		plain = "Your quote is ready. Total " + v.total
	}
	m := send("Your quote from Harbour Electrical is ready", plain, v.html(), "")
	m.Size = int64(v.pad)
	return m
}

func line(c model.Change) string {
	s := c.Op + " | " + c.Title
	if c.Before+c.After != "" {
		s += " | " + c.Before + " -> " + c.After
	}
	return s
}

func find(t *testing.T, changes []model.Change, id string) model.Change {
	t.Helper()
	for _, c := range changes {
		if c.ID == id {
			return c
		}
	}
	t.Fatalf("no %s in %+v", id, changes)
	return model.Change{}
}

func words(t *testing.T, m *model.Message, path string) string {
	t.Helper()
	root, err := html.Parse(strings.NewReader("<!doctype html><html><head></head><body>" + m.HTML + "</body></html>"))
	if err != nil {
		t.Fatal(err)
	}
	node := root.LastChild.LastChild
	for step := range strings.SplitSeq(path, ".") {
		if path == "" {
			break
		}
		var index int
		fmt.Sscan(step, &index)
		child := node.FirstChild
		for ; child != nil; child = child.NextSibling {
			if child.Type == html.ElementNode {
				if index == 0 {
					break
				}
				index--
			}
		}
		if node = child; node == nil {
			t.Fatalf("no element at %s", path)
		}
	}
	out := node.Data + ":"
	for n := range node.Descendants() {
		if n.Type == html.TextNode {
			out += " " + n.Data
		}
	}
	return strings.Join(strings.Fields(out), " ")
}

func TestQuoteVersions(t *testing.T) {
	before, after := quote(13).message(), quote(14).message()
	changes := Compare(before, after)
	var got []string
	for _, c := range changes {
		got = append(got, line(c))
	}
	want := []string{
		"removed | Plain-text version removed",
		"changed | Quote number is | Q-2038 -> Q-2041",
		"changed | Expiry date is | 8 January -> 11 January",
		"changed | Total is | $4,200 -> $4,620",
		"changed | Review quote opens staging.quote.cloud | app.quote.cloud -> staging.quote.cloud",
		"changed | Button is orange, with more padding",
		"added | Company logo added",
		"added | Site visit and testing, $420",
		"changed | Size is | 48 KB -> 42 KB",
	}
	if !slices.Equal(got, want) {
		t.Fatalf("got\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	total := find(t, changes, "text:total")
	if total.Name != "Total" || total.Label != "Was $4,200" || !slices.Equal(total.Kinds, []string{"content"}) {
		t.Errorf("total: %+v", total)
	}
	if got := words(t, after, total.Path); got != "tr: Total $4,620" {
		t.Errorf("total path: %s", got)
	}
	if got := words(t, before, total.BeforePath); got != "tr: Total $4,200" {
		t.Errorf("total before: %s", got)
	}
	opens := find(t, changes, "button:link")
	if opens.Detail != "Was app.quote.cloud. The path is the same." || opens.Name != "Button destination" || words(t, after, opens.Path) != "a: Review quote" {
		t.Errorf("destination: %+v", opens)
	}
	if style := find(t, changes, "button:style"); !slices.Equal(style.Kinds, []string{"colour", "spacing"}) || style.Label != "Colour and padding" || style.Name != "Button style" {
		t.Errorf("style: %+v", style)
	}
	logo := find(t, changes, "added:logo")
	if words(t, after, logo.Path) != "img:" || logo.BeforePath != "" || !slices.Equal(logo.Kinds, []string{"images"}) {
		t.Errorf("logo: %+v", logo)
	}
	if item := find(t, changes, "added:line-items"); words(t, after, item.Path) != "tr: Site visit and testing 1 $420" || item.Name != "Line items" {
		t.Errorf("line: %+v", item)
	}
	if size := find(t, changes, "size"); size.Kinds == nil || len(size.Kinds) != 0 {
		t.Errorf("size: %+v", size)
	}
}

// The sample inbox's own quote emails, with attached pictures shown as blocks.
func TestSampleQuotes(t *testing.T) {
	read := func(n int, plain string, pictures ...string) *model.Message {
		body, err := os.ReadFile(fmt.Sprintf("testdata/quote%d.html", n))
		if err != nil {
			t.Fatal(err)
		}
		raw := "From: Harbour Electrical <quotes@quote.cloud>\r\nTo: Priya Shah <priya@northside.test>\r\nSubject: Quote\r\nMIME-Version: 1.0\r\nContent-Type: multipart/related; boundary=r\r\n\r\n"
		if plain != "" {
			raw += "--r\r\nContent-Type: text/plain\r\n\r\n" + plain + "\r\n"
		}
		raw += "--r\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" + string(body) + "\r\n"
		for _, name := range pictures {
			raw += "--r\r\nContent-Type: image/png\r\nContent-ID: <" + name + ">\r\n\r\n\x89PNG\r\n\x1a\n" + name + "\r\n"
		}
		m := capture.Parse([]byte(raw+"--r--\r\n"), "", nil)
		m.Size = int64(61-n) * 1000
		return m
	}
	before, after := read(13, "Your quote is ready.", "banner"), read(14, "", "logo", "banner")
	changes := Compare(before, after)
	var got []string
	for _, c := range changes {
		got = append(got, line(c))
	}
	want := []string{
		"removed | Plain-text version removed",
		"changed | Quote number is | Q-2038 -> Q-2041",
		"changed | Expiry date is | 8 January -> 11 January",
		"changed | Total is | $4,200 -> $4,620",
		"changed | Review quote opens staging.quote.cloud | app.quote.cloud -> staging.quote.cloud",
		"changed | Button is orange, with more padding",
		"added | Company logo added",
		"added | Site visit and testing, $420",
		"changed | Size is | 48 KB -> 47 KB",
	}
	if !slices.Equal(got, want) {
		t.Fatalf("got\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if logo := find(t, changes, "added:logo"); words(t, after, logo.Path) != "img:" || logo.Label != "Added" || !slices.Equal(logo.Kinds, []string{"images"}) {
		t.Errorf("logo: %+v", logo)
	}
}

func TestDestinationIDs(t *testing.T) {
	body := func(host string) string {
		at := `href="https://` + host + `/a"`
		return `<a ` + at + ` style="display:block"><img style="display:block" src="https://cdn.shop.test/logo.png" alt="Logo"></a><p>See <a ` + at + `>terms</a>.</p><a ` + at + `>Help</a>` +
			`<div><a ` + at + ` style="background:#111;color:#fff">Pay</a></div><div><a ` + at + ` style="background:#111;color:#fff">View</a></div>`
	}
	var ids []string
	for _, c := range Compare(send("Test", "Hi", body("app.shop.test"), ""), send("Test", "Hi", body("staging.shop.test"), "")) {
		if c.ID == "size" {
			continue
		}
		ids = append(ids, c.ID)
		if c.Before != "app.shop.test" || c.After != "staging.shop.test" || !strings.HasSuffix(c.Title, " opens staging.shop.test") {
			t.Errorf("%+v", c)
		}
	}
	if want := []string{"link:logo", "link:terms", "link:help", "button:link", "button:link:2"}; !slices.Equal(ids, want) {
		t.Errorf("got %q, want %q", ids, want)
	}
}

func TestOlderQuoteVersions(t *testing.T) {
	got := map[string]string{}
	for _, c := range Compare(quote(8).message(), quote(13).message()) {
		got[c.ID] = line(c)
	}
	for id, want := range map[string]string{
		"button:label":          "changed | Button says | View quote -> Review quote",
		"text:title":            "changed | Title now uses the customer’s name",
		"added:picture":         "added | Picture added",
		"added:contact-details": "added | Contact details added",
	} {
		if got[id] != want {
			t.Errorf("%s: %q, want %q", id, got[id], want)
		}
	}
	if len(got) != 4 {
		t.Errorf("%d changes: %v", len(got), got)
	}
	back := Compare(quote(14).message(), quote(13).message())
	if back[0].Op != "removed" || back[1].Op != "removed" || back[len(back)-1].ID != "size" {
		t.Errorf("wrong order: %+v", back)
	}
	if same := Compare(quote(14).message(), quote(14).message()); len(same) != 0 {
		t.Errorf("no changes expected: %+v", same)
	}
}

func TestIDsSurviveOtherValues(t *testing.T) {
	ids := func(total, reference, item string) (out []string) {
		v := quote(14)
		v.total, v.reference = total, reference
		next := v.message()
		next = send("Your quote from Harbour Electrical is ready", "", strings.Replace(v.html(), "Site visit and testing", item, 1), "")
		for _, c := range Compare(quote(13).message(), next) {
			out = append(out, c.ID)
		}
		return out
	}
	a, b := ids("$4,620", "Q-2041", "Site visit and testing"), ids("$19.00", "Q-7", "New tap")
	if !slices.Equal(a, b) {
		t.Errorf("an ignored value would come back:\n%v\n%v", a, b)
	}
}

func TestSmallChanges(t *testing.T) {
	const base = `<div style="max-width:600px;background:#ffffff"><h1>Your order</h1><p style="color:#333333;font-size:14px">Hi Priya, your parcel is on its way.</p><p>Read our <a href="https://shop.test/terms">terms</a>.</p><p>Arriving 12 June. 2 items, $40.00.</p><table><tr><td style="background:#1f6fe5;padding:10px 20px"><a href="https://shop.test/o/123?t=abc" style="color:#ffffff">Track parcel</a></td></tr></table><img src="https://cdn.shop.test/map.png" width="300" alt="Map"></div>`
	for _, tc := range []struct{ name, old, new, want string }{
		{"wording", "is on its way", "has left our store", "changed | Text says | …Priya, your parcel is on its way. -> …Priya, your parcel has left our store."},
		{"title", "Your order", "Your parcel", "changed | Title says | Your order -> Your parcel"},
		{"date", "12 June", "14 June", "changed | Date is | 12 June -> 14 June"},
		{"count", "2 items", "3 items", "changed | Number of items is | 2 -> 3"},
		{"amount", "$40.00", "$45.00", "changed | Amount is | $40.00 -> $45.00"},
		{"text colour", "color:#333333", "color:#d9560a", "changed | Text is orange"},
		{"text size", "font-size:14px", "font-size:16px", "changed | Text is larger"},
		{"cell colour", "background:#1f6fe5", "background:#1b7a37", "changed | Button is green"},
		{"cell padding", "padding:10px 20px", "padding:8px 16px", "changed | Button has less padding"},
		{"darker", "background:#1f6fe5", "background:#1759b8", "changed | Button is a darker blue"},
		{"page path", "shop.test/o/123", "shop.test/parcels/123", "changed | Track parcel opens | shop.test/o/… -> shop.test/parcels/…"},
		{"inline link", "https://shop.test/terms", "https://old.shop.test/terms", "changed | terms opens old.shop.test | shop.test -> old.shop.test"},
		{"link without TLS", "https://shop.test/terms", "http://shop.test/terms", "changed | terms no longer uses HTTPS"},
		{"other token", "123?t=abc", "456?t=xyz", ""},
		{"picture", "map.png", "route.png", "changed | Picture is different"},
		{"picture size", `width="300"`, `width="200"`, "changed | Picture is smaller"},
		{"section width", "max-width:600px", "max-width:480px", "changed | Section is narrower"},
		{"section background", "background:#ffffff", "background:#f5f7fa", "changed | Section background is light grey"},
		{"another wrapper", "<h1>Your order</h1>", "<div><div><h1>Your order</h1></div></div>", ""},
		{"button added", "<img", `<a href="https://shop.test/help" style="background:#eee">Get help</a><img`, "added | Button “Get help” added"},
		{"section added", "<img", `<div><h2>Need a hand?</h2><p>Our team is here.</p></div><img`, "added | “Need a hand?” section added"},
		{"line removed", "<p>Read our <a href=\"https://shop.test/terms\">terms</a>.</p>", "", "removed | “Read our terms.” removed"},
		{"small gap", "font-size:14px", "font-size:14px;padding:3px 0", ""},
		{"larger gap", "font-size:14px", "font-size:14px;padding:6px 0", "changed | Section has more padding"},
		{"gap beside something new", `<p style="color:#333333;font-size:14px">`, `<img src="https://cdn.shop.test/logo.png" alt="Shop logo" style="display:block"><p style="color:#333333;font-size:14px;padding-left:12px">`, "added | Company logo added"},
		{"block picture", `<img src="https://cdn.shop.test/map.png"`, `<img style="display:block" src="https://cdn.shop.test/route.png"`, "changed | Picture is different"},
		{"block link", `<p>Read our <a href="https://shop.test/terms">terms</a>.</p>`, `<p>Read our <a href="https://shop.test/terms">terms</a>.</p><a href="https://shop.test/help" style="display:block;padding:8px"><span style="display:block">Get help</span></a>`, "added | Button “Get help” added"},
		{"moved", `<h1>Your order</h1><p style="color:#333333;font-size:14px">Hi Priya, your parcel is on its way.</p>`, `<p style="color:#333333;font-size:14px">Hi Priya, your parcel is on its way.</p><h1>Your order</h1>`, "changed | “Your order” moved"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if !strings.Contains(base, tc.old) {
				t.Fatal("nothing to change")
			}
			var got []string
			for _, c := range Compare(send("Order", "Hi", base, ""), send("Order", "Hi", strings.Replace(base, tc.old, tc.new, 1), "")) {
				if c.ID != "size" {
					got = append(got, line(c))
				}
				if c.Name == "" || c.Kinds == nil {
					t.Errorf("incomplete: %+v", c)
				}
			}
			if strings.Join(got, "\n") != tc.want {
				t.Errorf("got\n%s\nwant\n%s", strings.Join(got, "\n"), tc.want)
			}
		})
	}
}

func TestAttachmentsAndHeaders(t *testing.T) {
	file := func(name, data string) model.Attachment {
		return model.Attachment{Name: name, Type: "application/pdf", Data: []byte(data), Size: int64(len(data))}
	}
	a, b := send("Quote Q-1", "Hi", "<p>Hi</p>", ""), send("Quote Q-2", "Hi", "<p>Hi</p>", "")
	a.Attachments = []model.Attachment{file("Quote-Q-1.pdf", "one"), file("terms.pdf", "old"), file("map.pdf", "map")}
	b.Attachments = []model.Attachment{file("Quote-Q-2.pdf", "two"), file("terms.pdf", "newer"), file("plan.pdf", "plan")}
	var got []string
	for _, c := range Compare(a, b) {
		got = append(got, line(c))
	}
	want := []string{"removed | map.pdf removed", "changed | Subject is | Quote Q-1 -> Quote Q-2", "changed | Attachment is | Quote-Q-1.pdf -> Quote-Q-2.pdf", "changed | terms.pdf has new contents", "added | plan.pdf added"}
	if !slices.Equal(got, want) {
		t.Errorf("got\n%s", strings.Join(got, "\n"))
	}
}

func TestOldAndPlainCaptures(t *testing.T) {
	// A capture from before this release, without its original or new fields.
	old := &model.Message{Subject: "Order", HTML: `<p>Total $40.00</p>`, Text: "Total $40.00"}
	next := send("Order", "Total $45.00", `<p>Total $45.00</p>`, "")
	if got := Compare(old, next); line(got[0]) != "changed | Total is | $40.00 -> $45.00" {
		t.Errorf("%+v", got)
	}
	hidden := `<div style="display:none">Three items</div>` + quote(14).html()
	stored, fresh := send("Order", "Hi", hidden, ""), send("Order", "Hi", hidden, "")
	stored.Preheader, stored.Layout, stored.Digest, stored.Action = nil, "", "", nil
	if got := Compare(stored, fresh); len(got) != 0 || stored.Preheader != nil {
		t.Errorf("an older capture of the same email: %+v", got)
	}
	a, b := &model.Message{Text: "Hi\nTotal: $40.00\nBye"}, &model.Message{Text: "Hi\nTotal: $45.00\nSee you\nBye"}
	if got := Compare(a, b); len(got) != 2 || line(got[0]) != "changed | Total is | $40.00 -> $45.00" || line(got[1]) != "added | “See you” added" || got[0].Path != "" {
		t.Errorf("%+v", got)
	}
	if got := Compare(&model.Message{}, &model.Message{}); got == nil || len(got) != 0 {
		t.Errorf("an empty list, not null: %+v", got)
	}
}

func TestLargeEmailsAreBounded(t *testing.T) {
	body := func(seed string) string {
		var out strings.Builder
		for i := range 12000 {
			fmt.Fprintf(&out, `<table><tr><td style="color:#%03d"><p>%s paragraph %d about nothing much</p><a href="https://%s.test/%d">Open %d</a></td></tr></table>`, i%900+100, seed, i, seed, i, i)
		}
		return out.String()
	}
	a, b := send("Big", "Hi", body("one"), ""), send("Big", "Hi", body("two"), "")
	start := time.Now()
	changes := Compare(a, b)
	took := time.Since(start)
	t.Logf("%d KB against %d KB in %v", a.Size/1000, b.Size/1000, took.Round(time.Millisecond))
	// Normally about half a second. This only has to catch work that runs away.
	if took > 40*time.Second {
		t.Errorf("took %v", took)
	}
	if len(changes) > maxChanges {
		t.Errorf("%d changes", len(changes))
	}
	seen := map[string]bool{}
	for _, c := range changes {
		if seen[c.ID] {
			t.Errorf("%s twice", c.ID)
		}
		seen[c.ID] = true
	}
	if last := changes[len(changes)-1]; len(changes) == maxChanges && last.ID != "more" && last.ID != "size" {
		t.Errorf("a cut list must say so: %+v", last)
	}
}

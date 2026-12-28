package capture

import (
	"encoding/base64"
	"fmt"
	"strings"
	"testing"
	"time"

	"golang.org/x/net/html"

	"mailcatcher/internal/model"
)

// Broken markup that the HTML parser repairs, moves or duplicates.
const tangled = `<p>One<div>Two</div></p><b><p>Bold</b> still</p>
<table>Stray<tr><td><a href="https://a.test/1">First<td><a href="https://a.test/2">Second</a></table>
<a href="https://a.test/3">Open <a href="https://a.test/4">Closed</a>
<font color=red><font color=red><font color=red><font color=red><p>Deep</font></p>
<ul><li>A<li>B<ul><li>C</ul></ul><img src="https://cdn.test/a.png" alt="Pic"><center><i>End`

// The app resolves a path in the document without marks. Every element must be
// in the same place with them.
func TestMarksDoNotMoveElements(t *testing.T) {
	m := parseEmail(email("Test", tangled))
	doc := Open(m)
	count := 0
	doc.Body.Walk(func(n *Node) bool {
		if n.Tag == "" {
			return true
		}
		count++
		found := element(t, m, n.Path())
		var words strings.Builder
		n.Walk(func(c *Node) bool { words.WriteString(c.Text); return true })
		if n.Tag != found.Data || tidy(words.String()) != content(found) {
			t.Errorf("%s: %s %q, but the preview has %s %q", n.Path(), n.Tag, tidy(words.String()), found.Data, content(found))
		}
		return true
	})
	if count < 25 {
		t.Errorf("only %d elements", count)
	}
	targets := map[string]string{}
	doc.Body.Walk(func(n *Node) bool {
		if n.Link != "" && n.Words() != "" {
			targets[n.Words()] += n.Link
		}
		return true
	})
	if targets["First"] != "https://a.test/1" || targets["Closed"] != "https://a.test/4" {
		t.Errorf("links moved: %v", targets)
	}
	if strings.Contains(m.HTML, markKey) {
		t.Error("marks reached the preview")
	}
}

func TestImportantStylesReachThePreview(t *testing.T) {
	m := parseEmail(email("Test", `<p style="color:#fff !important; background: #111!important; width:expression(1) !important">Hi</p>`))
	if !strings.Contains(m.HTML, `style="color:#fff;background:#111;"`) {
		t.Error(m.HTML)
	}
}

func TestOldCapturesOpen(t *testing.T) {
	doc := Open(&model.Message{HTML: `<div><p>Only the preview was kept</p></div>`})
	if doc == nil || doc.Body.Words() != "Only the preview was kept" {
		t.Errorf("%+v", doc)
	}
	if doc := Open(&model.Message{Text: "Hi"}); doc != nil {
		t.Error("no HTML means no document")
	}
}

func TestHostileMarkupIsBounded(t *testing.T) {
	var crossed strings.Builder
	for i := range 60000 {
		fmt.Fprintf(&crossed, "<p><font color=%d>a", i)
	}
	picture := base64.StdEncoding.EncodeToString(append([]byte("\x89PNG\r\n\x1a\n"), make([]byte, 3<<20)...))
	for name, body := range map[string]string{
		"crossed formatting": crossed.String(),
		"deep":               strings.Repeat("<div>", 5000) + "Hi",
		"nested tables":      strings.Repeat("<table><tr><td>", 120) + strings.Repeat("Hi $4.00 ", 50000),
		"long text":          strings.Repeat("Your code 482913 for card 4242 4242 4242 on 11 January. ", 60000),
		"many links":         strings.Repeat(`<a href="https://a.test/v?token=abcdef">Verify email</a> `, 40000),
		"unclosed styles":    strings.Repeat("<style>.a{color:red", 50000),
		"large picture":      `<img alt="" src="data:image/png;base64,` + picture + `">`,
	} {
		t.Run(name, func(t *testing.T) {
			raw := email("Verify your email", body)
			start := time.Now()
			m := parseEmail(raw)
			// Normally under a second. This only has to catch work that runs away.
			if took := time.Since(start); took > 40*time.Second {
				t.Errorf("took %v", took)
			} else {
				t.Logf("%d KB in %v, %d findings, layout %q", len(raw)/1000, took.Round(time.Millisecond), len(m.Findings), m.Layout)
			}
			if m.Source != raw {
				t.Error("original lost")
			}
		})
	}
	if _, err := html.Parse(strings.NewReader(strings.Repeat("<div>", 5000))); err == nil {
		t.Error("the parser no longer limits depth, so walking a document needs its own limit")
	}
}

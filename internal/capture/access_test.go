package capture

import (
	"math"
	"strings"
	"testing"

	"golang.org/x/net/html"

	"mailcatcher/internal/model"
)

func TestContrast(t *testing.T) {
	for _, tc := range []struct {
		a, b string
		want float64
	}{
		{"#000", "#fff", 21}, {"#777777", "#ffffff", 4.48}, {"#767676", "white", 4.54}, {"#ff0000", "#ffffff", 4.0},
		{"rgb(0, 0, 255)", "#ffffff", 8.59}, {"#a9a9ae", "#ffffff", 2.34}, {"#66666d", "#ffffff", 5.70}, {"#ffffff", "#ffffff", 1},
		{"hsl(0, 100%, 50%)", "#fff", 4.0},
	} {
		a, okA := parseColor(tc.a)
		b, okB := parseColor(tc.b)
		if got := contrast(a, b); !okA || !okB || math.Abs(got-tc.want) > .01 {
			t.Errorf("%s on %s: %.2f, want %.2f", tc.a, tc.b, got, tc.want)
		}
	}
	for _, tc := range []struct {
		text, background string
		need             float64
	}{{"#a9a9ae", "#ffffff", 4.5}, {"#d9560a", "#ffffff", 4.5}, {"#6c7079", "#18191c", 4.5}, {"#ffd54a", "#ffffff", 3}, {"#808080", "#808080", 4.5}} {
		text, _ := parseColor(tc.text)
		background, _ := parseColor(tc.background)
		c := passing(text, background, tc.need)
		if got := contrast(c, background); got < tc.need || got > tc.need+1 {
			t.Errorf("%s on %s became %s at %.2f", tc.text, tc.background, c.Hex(), got)
		}
		was, saturation, _ := text.HSL()
		if hue, _, _ := c.HSL(); saturation > .1 && math.Abs(hue-was) > 3 {
			t.Errorf("%s changed hue from %.0f to %.0f", tc.text, was, hue)
		}
	}
}

func findings(m *model.Message, rule, severity string) (out []model.Finding) {
	for _, f := range m.Findings {
		if f.Rule == rule && f.Severity == severity {
			out = append(out, f)
		}
	}
	return out
}

// element follows a path in the document the app builds around the preview.
func element(t *testing.T, m *model.Message, path string) *html.Node {
	t.Helper()
	root, err := html.Parse(strings.NewReader("<!doctype html>\n<html><head>\n<style>a{}</style></head><body>" + m.HTML + "</body></html>"))
	if err != nil {
		t.Fatal(err)
	}
	node := root.LastChild.LastChild
	if path == "" {
		return node
	}
	for step := range strings.SplitSeq(path, ".") {
		index := 0
		for _, d := range step {
			index = index*10 + int(d-'0')
		}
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
			t.Fatalf("no element at %s in %s", path, m.HTML)
		}
	}
	return node
}

func content(n *html.Node) string {
	var out strings.Builder
	for c := range n.Descendants() {
		if c.Type == html.TextNode {
			out.WriteString(c.Data)
		}
	}
	return tidy(out.String())
}

func TestAccessFindings(t *testing.T) {
	m := parseEmail(email("Quote", `<body bgcolor="#ffffff"><p>Hello
<table><tr><td style="color:#17202e">Fine</td></tr><div>Misplaced</div>
<tr><td style="color:#a9a9ae !important;font-size:11px"><span>You received this because you asked.</span></td></tr></table>
<table><tr><td background="https://cdn.test/photo.jpg"><b style="color:#fff">Over a photo</b></td></tr></table>
<a href="https://a.test/1">Click here</a> <a href="https://a.test/2"><img src="https://cdn.test/x.png"></a>
<td><font color="#cccccc">Loose cell</font>`))
	low := findings(m, "a11y.contrast", "warning")
	if len(low) != 2 {
		t.Fatalf("contrast: %+v", low)
	}
	f := low[0]
	if f.Message != "Footer text is hard to read" || f.Detail["ratio"] != "2.3" || f.Detail["color"] != "#a9a9ae" || f.Detail["background"] != "#ffffff" || f.Detail["needs"] != "4.5" {
		t.Errorf("finding: %+v", f)
	}
	for _, tc := range []struct{ path, words string }{{f.Path, "You received this because you asked."}, {low[1].Path, "Loose cell"}} {
		if got := content(element(t, m, tc.path)); got != tc.words {
			t.Errorf("path %s holds %q, want %q", tc.path, got, tc.words)
		}
	}
	if small := findings(m, "a11y.small_text", "warning"); len(small) != 1 || small[0].Message != "Footer text is 11 px" {
		t.Errorf("small text: %+v", small)
	}
	photo := findings(m, "a11y.contrast", "unchecked")
	if len(photo) != 1 || content(element(t, m, photo[0].Path)) != "Over a photo" {
		t.Errorf("picture: %+v", photo)
	}
	vague := findings(m, "a11y.link_text", "warning")
	if len(vague) != 2 || content(element(t, m, vague[0].Path)) != "Click here" || vague[1].Location != "HTML · link 2" {
		t.Errorf("link text: %+v", vague)
	}
	if missing := findings(m, "image.missing_alt", "warning"); len(missing) != 1 || element(t, m, missing[0].Path).Data != "img" {
		t.Errorf("an older rule needs a path too: %+v", missing)
	}
	if len(findings(m, "a11y.contrast", "passed")) != 0 {
		t.Error("passed with problems outstanding")
	}
}

func TestContrastInheritance(t *testing.T) {
	for _, tc := range []struct{ name, body, severity string }{
		{"dark cell", `<table><tr><td bgcolor="#111827"><p style="color:#fff">Hi</p></td></tr></table>`, "passed"},
		{"default text on a dark table", `<table bgcolor="111827"><tr><td><p>Hi there</p></td></tr></table>`, "warning"},
		{"body colours", `<body style="background:#111827;color:#ffffff"><p>Hi</p>`, "passed"},
		{"large text needs less", `<p style="color:#8a8a8a;font-size:24px">Hi</p>`, "passed"},
		{"bold large text needs less", `<h2 style="color:#8a8a8a;font-size:19px">Hi</h2>`, "passed"},
		{"half transparent", `<p style="color:rgba(0,0,0,0.3)">Hi</p>`, "warning"},
		{"style block background", `<style>.dark{background:#111}</style><div class="dark"><p style="color:#fff">Hi</p></div>`, "unchecked"},
		{"style block colour", `<style>.muted{color:#999}</style><p class="muted">Hi</p>`, "unchecked"},
		{"inline beats style block", `<style>p{color:#999}</style><p style="color:#111">Hi</p>`, "passed"},
		{"another appearance", `<style>@media (prefers-color-scheme: dark){p{color:#fff}}</style><p>Hi</p>`, "passed"},
		{"gradient", `<div style="background:linear-gradient(#fff,#000)"><p>Hi</p></div>`, "unchecked"},
		{"solid over a picture", `<div style="background:url(https://a.test/b.png)"><p style="background:#fff;color:#111">Hi</p></div>`, "passed"},
		{"see-through over a picture", `<div style="background-image:url(https://a.test/b.png)"><p style="background:rgba(0,0,0,.5);color:#fff">Hi</p></div>`, "unchecked"},
	} {
		m := parseEmail(email("Test", tc.body))
		for _, severity := range []string{"warning", "unchecked", "passed"} {
			if got := len(findings(m, "a11y.contrast", severity)); (got > 0) != (severity == tc.severity) {
				t.Errorf("%s: %d %s, want %s", tc.name, got, severity, tc.severity)
			}
		}
	}
	hidden := parseEmail(email("Test", `<div style="color:#ffffff">White on white preheader</div><p>Hi</p>`))
	if len(findings(hidden, "a11y.contrast", "warning")) != 0 {
		t.Error("a hidden preheader isn't a contrast problem")
	}
}

func TestRepeatsAreOneFinding(t *testing.T) {
	m := parseEmail(email("Test", strings.Repeat(`<p style="color:#aaaaaa;font-size:10px">Grey</p>`, 120)))
	low := findings(m, "a11y.contrast", "warning")
	if len(low) != 1 || low[0].Detail["count"] != "120" || len(strings.Fields(low[0].Detail["paths"])) != maxPaths || low[0].Path != "0" {
		t.Errorf("%+v", low)
	}
}

func TestFindingLimit(t *testing.T) {
	m := parseEmail(email("Test", strings.Repeat(`<img src="cid:none"><p style="color:#aaa">Grey</p>`, 400)))
	if last := m.Findings[len(m.Findings)-1]; len(m.Findings) != 257 || last.Rule != "inspection.limit" || last.Path != "" {
		t.Errorf("%d findings, last %+v", len(m.Findings), last)
	}
}

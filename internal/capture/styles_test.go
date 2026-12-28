package capture

import (
	"strings"
	"testing"

	"mailcatcher/internal/model"
)

func dressed(t *testing.T, body string) *model.Message {
	t.Helper()
	m := Parse([]byte(headers+"Content-Type: text/html\r\n\r\n"+body), "", nil)
	if m.Styles != nil || strings.Contains(m.HTML, "class=") {
		t.Fatalf("a capture must not store styles: %q", m.HTML)
	}
	Dress(m)
	return m
}

func TestDressKeepsPhoneAndDarkRules(t *testing.T) {
	m := dressed(t, `<html><head><style type="text/css">
<!-- /* reset */
@import url("https://tracker.test/a.css");
.col, #side { width: 178px }
a:link { color: #0055aa }
@media only screen and (max-width:600px) { .col { display:block !important; width:100% !important } }
@media (max-device-width: 30em), print { .col { padding: 0 } }
@media (prefers-color-scheme: dark) { .page { background-color:#111111 !important } }
--></style></head><body class="page other" bgcolor="#f4f4f4" onload="x()">
<table><tr><td class="col extra" id="side">Hi</td></tr></table></body></html>`)
	want := ".col,#side{width:178px;}\na{color:#0055aa;}\n@media (max-width:600px){.col{display:block!important;width:100%!important;}}\n@media (max-width:480px){.col{padding:0;}}\n"
	if m.Styles == nil || m.Styles.CSS != want {
		t.Fatalf("css = %q, want %q", m.Styles, want)
	}
	if want := ".page{background-color:#111111!important;}\n"; m.Styles.Dark != want {
		t.Errorf("dark = %q, want %q", m.Styles.Dark, want)
	}
	if b := m.Styles.Body; len(b) != 2 || b["class"] != "page" || b["bgcolor"] != "#f4f4f4" {
		t.Errorf("body = %v", b)
	}
	if !strings.Contains(m.HTML, `<td class="col" id="side">`) {
		t.Errorf("html = %q", m.HTML)
	}
}

func TestDressRefusesUnsafeRules(t *testing.T) {
	m := dressed(t, `<style media="print">.a{color:red}</style><style>
.a{background:url(https://tracker.test/x);color:red;position:fixed;content:"x";behavior:url(#x)}
.b{color:\72 ed;font-family:"Open;width:10px}
.c</style><p>x</p>
<style>@supports (display:grid){.a{color:blue}} @font-face{font-family:x;src:url(x)}
.a:hover,.d\3c,.e<i>,.f[title="</b>"]{color:green}
.g:not(.h{color:green}
@media tv{.a{color:blue}} @media screen and (hover:hover){.a{color:blue}} @media not print{.a{color:blue}}
.i{height:100vh;width:calc(100% - 20px);width:calc(var(--x))}</style><p class="a i">x</p>`)
	if want := ".a{color:red;}\n.b{width:10px;}\n.i{height:720px;width:calc(100% - 20px);}\n"; m.Styles == nil || m.Styles.CSS != want || m.Styles.Dark != "" {
		t.Errorf("styles = %+v, want %q", m.Styles, want)
	}
	if strings.ContainsAny(m.Styles.CSS+m.Styles.Dark, `<\@`) {
		t.Errorf("unsafe character in %q", m.Styles.CSS)
	}
}

func TestDressLimits(t *testing.T) {
	m := dressed(t, "<style>"+strings.Repeat(".a{color:red}\n", 30_000)+"</style><style>"+strings.Repeat("{", 100_000)+"</style><p class=a>x</p>")
	if n := len(m.Styles.CSS); n == 0 || n > maxStyles {
		t.Errorf("kept %d bytes", n)
	}
	if m := dressed(t, "<p class=a>x</p>"); m.Styles != nil || strings.Contains(m.HTML, "class") {
		t.Errorf("an email with no style block should stay as it was: %q", m.HTML)
	}
}

func TestStagingLinks(t *testing.T) {
	m := Parse([]byte(headers+`Content-Type: text/html

<a href="https://staging.quote.test/a">A</a><a href="https://staging.quote.test/b">B</a><a href="https://app-qa.shop.test/">C</a>
<a href="https://qa.com">D</a><a href="https://backstage.shop.test">E</a><a href="https://app.shop.test/staging">F</a>`), "", nil)
	got := map[string]string{}
	for _, f := range m.Findings {
		if f.Rule == "link.staging" {
			got[f.Detail["host"]] = f.Detail["links"]
			if f.Path == "" || f.Severity != "warning" {
				t.Errorf("finding = %+v", f)
			}
		}
	}
	if len(got) != 2 || got["staging.quote.test"] != "2" || got["app-qa.shop.test"] != "1" {
		t.Errorf("staging links = %v", got)
	}
	if model.CountsByDefault("link.staging") {
		t.Error("a new check must not fail older tests")
	}
}

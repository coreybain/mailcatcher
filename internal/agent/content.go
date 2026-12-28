package agent

import (
	"net/mail"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/net/html"
	"golang.org/x/net/html/atom"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

var (
	embedded = regexp.MustCompile(`data:[a-zA-Z0-9.+/-]{1,64}(?:;[a-zA-Z0-9=.+-]{1,64}){0,4},[a-zA-Z0-9+/=%._~-]*`)
	webLink  = regexp.MustCompile(`(?i)https?://[^[:space:]<>"']+`)
)

// clean removes characters a person would not see, which is where hidden
// instructions like to live, and cuts the text to max bytes.
func clean(s string, max int) string {
	s = strings.Map(func(r rune) rune {
		switch {
		case r == '\n' || r == '\t':
			return r
		case r == '\r', unicode.IsControl(r), unicode.Is(unicode.Cf, r), r >= 0xE0000 && r <= 0xE0FFF, r >= 0xFE00 && r <= 0xFE0F, r == 0x034F, r == utf8.RuneError:
			return -1
		}
		return r
	}, s)
	return cut(s, max)
}

func line(s string, max int) string {
	return cut(strings.Join(strings.Fields(clean(s, 4*max)), " "), max)
}

func cut(s string, max int) string {
	if len(s) <= max {
		return s
	}
	for max > 0 && !utf8.RuneStart(s[max]) {
		max--
	}
	return s[:max] + "…"
}

// shortLink keeps the parts that come from a template: the host and the fixed
// words in the path. Anything that could sign someone in is dropped.
func shortLink(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return "[link]"
	}
	if u.Scheme == "mailto" || u.Scheme == "tel" {
		return u.Scheme + ":…"
	}
	parts := strings.Split(u.EscapedPath(), "/")
	for i, part := range parts {
		if part != "" && !fixedPart(part) {
			parts[i] = "…"
		}
	}
	out := strings.Join(parts, "/")
	if u.Host != "" {
		out = u.Scheme + "://" + u.Host + out
	}
	if u.RawQuery != "" || u.Fragment != "" {
		out += "?…"
	}
	return out
}

func fixedPart(s string) bool {
	if len(s) > 40 || strings.ContainsAny(s, "@=:") {
		return false
	}
	if len(s) > 3 && strings.ContainsAny(s, "0123456789") {
		return false
	}
	// Words are lowercase. A long run of mixed case is a token.
	return len(s) < 16 || strings.ToLower(s) == s
}

func shortenLinks(s string) string { return webLink.ReplaceAllStringFunc(s, shortLink) }

// mask hides values from an agent wherever they appear in an email.
type mask []hidden

type hidden struct {
	find *regexp.Regexp
	with string
}

// split matches a value even when the email puts tags or spaces inside it, as
// many do with a code.
func split(value string) string {
	var out strings.Builder
	for i, r := range value {
		if i > 0 {
			out.WriteString(`(?:<[^<>]{0,400}>|[\s-]|&nbsp;|\x{a0})*`)
		}
		char := regexp.QuoteMeta(string(r))
		if escaped := html.EscapeString(string(r)); escaped != string(r) {
			char = "(?:" + char + "|" + regexp.QuoteMeta(escaped) + ")"
		}
		out.WriteString(char)
	}
	return out.String()
}

// masking leaves out secrets always, and the recipient when the person who
// made the request left them out.
func masking(m *model.Message, recipient bool) mask {
	var out mask
	add := func(pattern, with string) {
		if find, err := regexp.Compile(pattern); err == nil {
			out = append(out, hidden{find, with})
		}
	}
	add(`-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)`, "[private key]")
	for _, secret := range capture.Secrets(m) {
		if len(secret.Value) <= 256 {
			add(`(^|[^\pL\d])`+split(secret.Value)+`($|[^\pL\d])`, "${1}"+secret.Label+"${2}")
		}
	}
	if !recipient {
		return out
	}
	for _, address := range recipients(m) {
		add(`(?i)`+regexp.QuoteMeta(address), "[recipient]")
	}
	for _, name := range capture.NewMask(m).Names() {
		add(`(?i)(^|[^\pL])`+strings.ReplaceAll(regexp.QuoteMeta(name), " ", `\s+`)+`($|[^\pL])`, "${1}[name]${2}")
	}
	return out
}

// readable prepares email text or HTML that leaves the service for an agent.
func readable(s string, hide mask) string {
	s = shortenLinks(embedded.ReplaceAllString(s, "[embedded image]"))
	for _, h := range hide {
		s = h.find.ReplaceAllString(s, h.with)
		s = h.find.ReplaceAllString(s, h.with) // Two in a row share the character between them.
	}
	return s
}

func recipients(m *model.Message) []string {
	seen := map[string]bool{}
	var list []string
	add := func(s string) {
		if s = strings.ToLower(strings.TrimSpace(s)); len(s) > 3 && strings.Contains(s, "@") && !seen[s] {
			seen[s] = true
			list = append(list, s)
		}
	}
	for _, s := range m.RcptTo {
		add(s)
	}
	parsed, _ := mail.ParseAddressList(m.To)
	for _, a := range parsed {
		add(a.Address)
	}
	return list
}

// body parses sanitized HTML the way the app displays it, so an element path
// means the same thing in both.
func body(fragment string) *html.Node {
	doc, err := html.Parse(strings.NewReader("<!doctype html><html><head></head><body>" + embedded.ReplaceAllString(fragment, "[embedded image]") + "</body></html>"))
	if err != nil {
		return nil
	}
	var find func(*html.Node) *html.Node
	find = func(n *html.Node) *html.Node {
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			if c.DataAtom == atom.Body {
				return c
			}
			if found := find(c); found != nil {
				return found
			}
		}
		return nil
	}
	return find(doc)
}

func element(root *html.Node, path string) *html.Node {
	if root == nil || path == "" {
		return root
	}
	for step := range strings.SplitSeq(path, ".") {
		n, err := strconv.Atoi(step)
		if err != nil {
			return nil
		}
		child := root.FirstChild
		for ; child != nil; child = child.NextSibling {
			if child.Type == html.ElementNode {
				if n == 0 {
					break
				}
				n--
			}
		}
		if child == nil {
			return nil
		}
		root = child
	}
	return root
}

func render(n *html.Node) string {
	var out strings.Builder
	if html.Render(&out, n) != nil {
		return ""
	}
	return out.String()
}

var dates = regexp.MustCompile(`^(?i:jan(uary)?|feb(ruary)?|mar(ch)?|apr(il)?|may|june?|july?|aug(ust)?|sept?(ember)?|oct(ober)?|nov(ember)?|dec(ember)?|(mon|tues|wednes|thurs|fri|satur|sun)day|am|pm)$`)

// phrases splits text into runs of words that look fixed. Numbers, addresses,
// dates and the recipient's name change with every send. Quotes, dashes and
// ampersands are often written as entities, so a search should not cross them.
func phrases(text string, names []string) []string {
	var out, run []string
	words := strings.Fields(text)
	flush := func() {
		s := strings.Trim(strings.Join(run, " "), ".,:;!?()[]… ")
		// One word is worth a search only when it stands alone, like a label.
		if len(run) > 1 && len(s) >= 6 || len(run) == 1 && len(words) == 1 && utf8.RuneCountInString(s) >= 4 {
			out = append(out, s)
		}
		run = nil
	}
	size := 0
	for _, word := range words {
		bare := strings.ToLower(strings.TrimFunc(word, func(r rune) bool { return !unicode.IsLetter(r) }))
		varies := strings.IndexFunc(word, func(r rune) bool {
			return unicode.IsDigit(r) || unicode.Is(unicode.Sc, r) || strings.ContainsRune("@'\"&<>{}|=/\\", r) ||
				r > 0x7F && !unicode.IsLetter(r) && !unicode.IsMark(r)
		}) >= 0
		if varies || dates.MatchString(bare) || slices.Contains(names, bare) {
			flush()
			size = 0
			continue
		}
		if size += len(word) + 1; size > 80 {
			flush()
			size = len(word) + 1
		}
		run = append(run, word)
	}
	flush()
	return out
}

// searchStrings finds fixed text in the chosen part, then around it. An agent
// can look for these in a codebase to find the template.
func searchStrings(part, root *html.Node, fix *model.FixRequest, m *model.Message) []string {
	var names []string
	for _, word := range strings.FieldsFunc(m.To+" "+strings.Join(m.RcptTo, " "), func(r rune) bool { return !unicode.IsLetter(r) }) {
		if len(word) > 2 {
			names = append(names, strings.ToLower(word))
		}
	}
	seen := map[string]bool{}
	fresh := func(texts []string) (found []string) {
		for _, text := range texts {
			for _, phrase := range phrases(clean(text, 4000), names) {
				changed := slices.ContainsFunc(fix.Email.Changes, func(c model.Change) bool {
					return c.Op == "changed" && strings.Contains(c.After, phrase)
				})
				if key := strings.ToLower(phrase); !changed && !seen[key] {
					seen[key] = true
					found = append(found, phrase)
				}
			}
		}
		slices.SortStableFunc(found, func(a, b string) int { return len(b) - len(a) })
		return found
	}
	var out []string
	take := func(found []string, max int) { out = append(out, found[:min(max, len(found))]...) }
	if part == nil {
		take(fresh([]string{fix.Selection.Text}), 6)
	} else {
		take(fresh(texts(part)), 6)
		for n := part; n != root && len(out) < 4; {
			n = n.Parent
			take(fresh(texts(n)), 3)
		}
	}
	take(fresh([]string{m.Subject}), 1)
	return out
}

// texts returns each text node by itself, because markup between two of them
// would break a search for both.
func texts(root *html.Node) (out []string) {
	var walk func(*html.Node)
	walk = func(n *html.Node) {
		if len(out) > 2000 {
			return
		}
		if n.Type == html.TextNode {
			out = append(out, n.Data)
		}
		for _, a := range n.Attr {
			if a.Key == "alt" || a.Key == "title" {
				out = append(out, a.Val)
			}
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			walk(c)
		}
	}
	walk(root)
	return out
}

const (
	maxFixText  = 8 << 10
	maxFixHTML  = 32 << 10
	maxFixLinks = 64
	maxFixFacts = 64
)

// FillFix replaces what a client said about an email with what the service
// knows, and returns text to search a codebase for. The client keeps its say on
// the selection and on the few facts only it has. A client that leaves out the
// recipient asks for the recipient to stay out.
func FillFix(fix *model.FixRequest, m *model.Message) []string {
	e := &fix.Email
	hide := masking(m, e.To == "")
	if e.To != "" {
		e.To = m.To
	}
	e.MessageID, e.Project, e.From = m.ID, m.Project, m.From
	e.CapturedAt, e.Workstation = m.CapturedAt, m.Workstation
	e.Run, e.RunName, e.RunNumber, e.Tags = m.Run, m.RunName, m.RunNumber, m.Tags
	e.Subject = readable(m.Subject, hide)
	if m.Template != "" {
		e.Template = m.Template
	}
	e.Links = nil
	for _, link := range m.Links {
		if short := shortLink(link); len(e.Links) < maxFixLinks && !slices.Contains(e.Links, short) {
			e.Links = append(e.Links, short)
		}
	}
	e.Findings = nil
	for _, near := range []bool{true, false} {
		for _, f := range m.Findings {
			if f.Severity != "passed" && !strings.HasPrefix(f.Rule, "auth.") && onPart(fix.Selection, f.Path) == near && len(e.Findings) < maxFixFacts {
				f.Detail = measured(f.Detail)
				e.Findings = append(e.Findings, f)
			}
		}
	}
	for i := range e.Changes {
		c := &e.Changes[i]
		for _, s := range []*string{&c.Title, &c.Before, &c.After, &c.Detail, &c.Label, &c.Name} {
			*s = readable(*s, hide)
		}
	}
	root := body(m.HTML)
	var part *html.Node
	if m.HTML != "" && fix.Selection.Path != "" {
		if part = element(root, fix.Selection.Path); part != nil {
			fix.Selection.HTML = render(part)
		}
	} else if m.HTML != "" && fix.Selection.Kind != "text" {
		part = root
	}
	search := searchStrings(part, root, fix, m)
	fix.Selection.Text = cut(readable(fix.Selection.Text, hide), maxFixText)
	fix.Selection.HTML = cut(readable(fix.Selection.HTML, hide), maxFixHTML)
	return search
}

// onPart reports whether path is the selected element, inside it, or inside a
// dragged area.
func onPart(sel model.FixSelection, path string) bool {
	if path == "" {
		return false
	}
	return slices.ContainsFunc(append([]string{sel.Path}, sel.Within...), func(p string) bool {
		return p != "" && (path == p || strings.HasPrefix(path, p+"."))
	})
}

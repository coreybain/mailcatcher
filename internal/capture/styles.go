package capture

import (
	"regexp"
	"strconv"
	"strings"

	"golang.org/x/net/html"

	"mailcatcher/internal/model"
)

// Dress adds the email's own style rules to a message about to be shown, and
// the class names those rules look for to its HTML. It reads the source, so it
// works for any capture. The result is for display and is never stored.
func Dress(m *model.Message) {
	raw := m.SourceBytes
	if len(raw) == 0 {
		raw = []byte(m.Source)
	}
	if len(raw) == 0 || m.HTML == "" {
		return
	}
	p := read(raw, m.MailFrom, m.RcptTo, nil, true)
	if p.msg.HTML != "" && p.msg.Styles != nil {
		m.HTML, m.Styles = p.msg.HTML, p.msg.Styles
	}
}

const maxStyles = 128 << 10

// readStyles finds every style block before the preview is written, because a
// block may come after the elements it describes.
func (p *parser) readStyles() {
	if !strings.Contains(strings.ToLower(p.htmlBody), "<style") {
		return
	}
	var css cleanCSS
	z := html.NewTokenizer(strings.NewReader(p.htmlBody))
	inside, media := false, ""
	for {
		switch z.Next() {
		case html.ErrorToken:
			p.named = css.names
			if css.normal.Len()+css.dark.Len() > 0 {
				p.msg.Styles = &model.Styles{CSS: css.normal.String(), Dark: css.dark.String()}
			}
			return
		case html.StartTagToken:
			t := z.Token()
			if inside = t.Data == "style"; inside {
				media, _ = attr(t, "media")
			}
		case html.TextToken:
			if inside {
				css.read(string(z.Raw()), media)
			}
		case html.EndTagToken:
			inside = false
		}
	}
}

// cleanCSS is rebuilt from parts that were each checked. Nothing else from the
// email reaches it, so it can't load, position or script anything.
type cleanCSS struct {
	normal, dark strings.Builder
	names        map[string]bool // ".class" and "#id" of every selector kept
}

func (c *cleanCSS) read(css, media string) {
	if len(css) > maxSheet {
		css = css[:maxSheet]
	}
	query, dark, ok := widths(media)
	if !ok {
		return
	}
	eachRule(css, func(selector, body string) {
		rest, ok := strings.CutPrefix(strings.ToLower(selector), "@media")
		if !ok {
			c.rule(query, dark, selector, body)
			return
		}
		inner, night, ok := widths(rest)
		if !ok {
			return
		}
		if query != "" && inner != "" {
			// Both must hold. Lists of alternatives don't combine simply.
			if strings.Contains(query+inner, ",") {
				return
			}
			inner = query + " and " + inner
		} else {
			inner += query
		}
		eachRule(body, func(selector, body string) { c.rule(inner, dark || night, selector, body) })
	})
}

// eachRule calls visit for each top-level rule.
func eachRule(css string, visit func(selector, body string)) {
	css = strings.NewReplacer("<!--", "", "-->", "").Replace(cssComment.ReplaceAllString(css, ""))
	for {
		open := strings.IndexByte(css, '{')
		if open < 0 {
			return
		}
		selector := css[:open]
		if i := strings.LastIndexAny(selector, ";}"); i >= 0 {
			selector = selector[i+1:]
		}
		end, depth := open, 0
		for ; end < len(css); end++ {
			if css[end] == '{' {
				depth++
			} else if css[end] == '}' {
				if depth--; depth == 0 {
					break
				}
			}
		}
		if end == len(css) {
			return
		}
		visit(strings.TrimSpace(selector), css[open+1:end])
		css = css[end+1:]
	}
}

var (
	simpleSelector = regexp.MustCompile(`^[a-zA-Z0-9_.#*>+~\s\[\]=^$|"':()-]+$`)
	pseudo         = regexp.MustCompile(`::?[a-zA-Z-]+`)
	named          = regexp.MustCompile(`[.#][a-zA-Z_-][a-zA-Z0-9_-]*`)
	quotedValue    = regexp.MustCompile(`"[^"]*"|'[^']*'`)
	// Pseudo-classes that mean the same in a still picture of the email.
	stillPseudo = map[string]bool{
		":root": true, ":link": true, ":not": true, ":first-child": true, ":last-child": true, ":only-child": true, ":nth-child": true,
		":first-of-type": true, ":last-of-type": true, ":nth-of-type": true,
	}
)

func (c *cleanCSS) rule(media string, dark bool, selectors, body string) {
	style := declarations(body, true)
	if style == "" || strings.HasPrefix(selectors, "@") {
		return
	}
	var kept []string
	for selector := range strings.SplitSeq(selectors, ",") {
		selector = strings.Join(strings.Fields(selector), " ")
		bare := quotedValue.ReplaceAllString(selector, "")
		if !simpleSelector.MatchString(selector) || strings.ContainsAny(bare, `"'`) ||
			strings.Count(bare, "(") != strings.Count(bare, ")") || strings.Count(bare, "[") != strings.Count(bare, "]") {
			continue
		}
		still := true
		for _, name := range pseudo.FindAllString(bare, -1) {
			still = still && stillPseudo[strings.ToLower(name)]
		}
		if still {
			// The preview's links have no address, so ":link" would miss them.
			if selector = strings.ReplaceAll(selector, ":link", ""); selector != "" {
				kept = append(kept, selector)
			}
		}
	}
	out := &c.normal
	if dark {
		out = &c.dark
	}
	if len(kept) == 0 || c.normal.Len()+c.dark.Len()+len(selectors)+len(style)+len(media) > maxStyles {
		return
	}
	if c.names == nil {
		c.names = map[string]bool{}
	}
	for _, selector := range kept {
		for _, name := range named.FindAllString(selector, -1) {
			c.names[name] = true
		}
		// [class~="x"] and [id=x] look at the attribute, so keep all of it.
		if strings.Contains(selector, "[class") {
			c.names["[class"] = true
		}
		if strings.Contains(selector, "[id") {
			c.names["[id"] = true
		}
	}
	if media != "" {
		out.WriteString("@media " + media + "{")
	}
	out.WriteString(strings.Join(kept, ",") + "{" + style + "}")
	if media != "" {
		out.WriteString("}")
	}
	out.WriteString("\n")
}

var (
	condition = regexp.MustCompile(`^\(\s*(min|max)-(?:device-)?width\s*:\s*(\d*\.?\d+)(px|em|rem)?\s*\)$`)
	scheme    = regexp.MustCompile(`^\(\s*prefers-color-scheme\s*:\s*(dark|light)\s*\)$`)
	always    = regexp.MustCompile(`^\(\s*(?:-webkit-min-device-pixel-ratio|min-resolution|color|-webkit-text-size-adjust)\b[^()]*\)$`)
)

// widths rewrites a media query as plain width conditions in pixels, and says
// whether it is for dark mode. The preview's own width stands in for the
// screen's. It refuses queries for print, one mail app or anything else.
func widths(query string) (string, bool, bool) {
	query = strings.Join(strings.Fields(strings.ToLower(query)), " ")
	if query == "" {
		return "", false, true
	}
	var out []string
	dark, matched, anyWidth := false, false, false
	for part := range strings.SplitSeq(query, ",") {
		var conditions []string
		ok, night := true, false
		for _, term := range strings.Split(strings.ReplaceAll(strings.TrimPrefix(strings.TrimSpace(part), "only "), ")and", ") and"), " and") {
			switch term = strings.TrimSpace(term); {
			case term == "screen" || term == "all" || always.MatchString(term):
			case scheme.MatchString(term):
				night = night || scheme.FindStringSubmatch(term)[1] == "dark"
			case condition.MatchString(term):
				m := condition.FindStringSubmatch(term)
				n, err := strconv.ParseFloat(m[2], 64)
				if err != nil || m[3] == "" && n != 0 {
					ok = false
					break
				}
				if m[3] == "em" || m[3] == "rem" {
					n *= 16
				}
				conditions = append(conditions, "("+m[1]+"-width:"+strconv.FormatFloat(n, 'f', -1, 64)+"px)")
			default:
				ok = false
			}
		}
		if !ok {
			continue
		}
		matched, dark = true, dark || night
		anyWidth = anyWidth || len(conditions) == 0
		out = append(out, strings.Join(conditions, " and "))
	}
	if anyWidth {
		out = nil
	}
	return strings.Join(out, ","), dark, matched
}

var (
	calculated = regexp.MustCompile(`^calc\((?:[0-9.%+*/ ()-]|px|em|rem|pt|vw)+\)$`)
	windowUnit = regexp.MustCompile(`(?i)(\d*\.?\d+)[dsl]?v(?:h|b|max)\b`)
)

// typicalWindow stands in for the height of a mail window, because the preview
// is as tall as the email.
const typicalWindow = 720

// declarations preserves simple email typography and layout. No escapes,
// comments, variables, resource references or functions other than colors and
// arithmetic can pass. A style block keeps its priorities, which phone rules
// need to win over the element's own styles.
func declarations(input string, block bool) string {
	var out strings.Builder
	for decl := range strings.SplitSeq(input, ";") {
		key, value, ok := strings.Cut(decl, ":")
		key = strings.ToLower(strings.TrimSpace(key))
		plain := strings.TrimSpace(important.ReplaceAllString(value, ""))
		if !ok || !properties[key] {
			continue
		}
		if block {
			plain = windowUnit.ReplaceAllStringFunc(plain, func(s string) string {
				n, _ := strconv.ParseFloat(windowUnit.FindStringSubmatch(s)[1], 64)
				return strconv.FormatFloat(n*typicalWindow/100, 'f', -1, 64) + "px"
			})
			// An open quote would swallow the rules after it.
			if strings.ContainsAny(quotedValue.ReplaceAllString(plain, ""), `"'`) {
				continue
			}
		}
		if !literal.MatchString(plain) && !color.MatchString(plain) && !(block && calculated.MatchString(plain)) {
			continue
		}
		out.WriteString(key + ":" + plain)
		if block && important.MatchString(value) {
			out.WriteString("!important")
		}
		out.WriteByte(';')
	}
	return out.String()
}

// styledAttributes keeps the class names and ID that a kept rule looks for.
func (p *parser) styledAttributes(attrs []html.Attribute) []html.Attribute {
	safe := safeAttributes(attrs)
	if !p.dressed || len(p.named) == 0 {
		return safe
	}
	for _, a := range attrs {
		if a.Key != "class" && a.Key != "id" {
			continue
		}
		mark := map[string]string{"class": ".", "id": "#"}[a.Key]
		var kept []string
		for name := range strings.FieldsSeq(a.Val) {
			if (p.named[mark+name] || p.named["["+a.Key]) && identifier.MatchString(name) {
				kept = append(kept, name)
			}
		}
		if len(kept) > 0 {
			safe = append(safe, html.Attribute{Key: a.Key, Val: strings.Join(kept, " ")})
		}
	}
	return safe
}

var identifier = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,128}$`)

// dressBody hands over the body's own attributes, which the preview's HTML has
// no element for.
func (p *parser) dressBody(attrs []html.Attribute) {
	if !p.dressed {
		return
	}
	for _, a := range p.styledAttributes(attrs) {
		if p.msg.Styles == nil {
			p.msg.Styles = &model.Styles{}
		}
		if p.msg.Styles.Body == nil {
			p.msg.Styles.Body = map[string]string{}
		}
		p.msg.Styles.Body[a.Key] = a.Val
	}
}

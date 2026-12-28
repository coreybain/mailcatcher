package capture

import (
	"regexp"
	"strings"
)

// ruled says which properties a style block sets on an element. These checks
// don't work out which rule wins, so anything set there can't be measured.
type ruled struct{ color, background, picture, size, hidden bool }

func (r ruled) or(o ruled) ruled {
	return ruled{r.color || o.color, r.background || o.background, r.picture || o.picture, r.size || o.size, r.hidden || o.hidden}
}

// sheet is keyed by the last part of a selector: "td", ".button" or "#footer".
type sheet map[string]ruled

const maxSheet = 256 << 10

var cssComment = regexp.MustCompile(`(?s)/\*.*?\*/`)

func readSheet(css string) sheet {
	if len(css) > maxSheet {
		css = css[:maxSheet]
	}
	css = strings.NewReplacer("<!--", "", "-->", "").Replace(cssComment.ReplaceAllString(css, ""))
	rules := sheet{}
	for css != "" {
		open := strings.IndexByte(css, '{')
		if open < 0 {
			break
		}
		selector := strings.TrimSpace(css[:open])
		if i := strings.LastIndexByte(selector, ';'); i >= 0 {
			selector = strings.TrimSpace(selector[i+1:])
		}
		// A media query describes another appearance, so skip the whole of it.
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
			break
		}
		if !strings.HasPrefix(selector, "@") {
			rules.add(selector, declared(css[open+1:end]))
		}
		css = css[end+1:]
	}
	return rules
}

var lastPart = regexp.MustCompile(`[.#]?[a-z0-9_-]+`)

func (s sheet) add(selectors string, r ruled) {
	if r == (ruled{}) {
		return
	}
	for selector := range strings.SplitSeq(strings.ToLower(selectors), ",") {
		words := strings.FieldsFunc(selector, func(c rune) bool {
			return c == ' ' || c == '>' || c == '+' || c == '~' || c == '\n' || c == '\t' || c == '\r'
		})
		if len(words) == 0 {
			continue
		}
		last := words[len(words)-1]
		if strings.ContainsAny(last, ":[*") {
			continue
		}
		parts := lastPart.FindAllString(last, 8)
		for _, part := range parts {
			// In "a.button" the class is what narrows the rule.
			if part[0] != '.' && part[0] != '#' && len(parts) > 1 {
				continue
			}
			s[part] = s[part].or(r)
		}
	}
}

func (s sheet) match(tag, class string) (r ruled) {
	if len(s) == 0 {
		return r
	}
	r = s[tag]
	for _, name := range strings.Fields(class) {
		r = r.or(s[name])
	}
	return r
}

func declared(css string) (r ruled) {
	m := inspectStyle(css)
	r = ruled{picture: m.picture, hidden: m.hidden}
	for decl := range strings.SplitSeq(css, ";") {
		key, _, _ := strings.Cut(decl, ":")
		switch strings.ToLower(strings.TrimSpace(key)) {
		case "color":
			r.color = true
		case "background", "background-color":
			r.background = true
		case "font", "font-size":
			r.size = true
		}
	}
	return r
}

var picture = regexp.MustCompile(`(?i)(?:url|gradient)\s*\(`)

// inspectStyle finds what the sanitized style leaves out.
func inspectStyle(style string) (m mark) {
	var clipped, flat bool
	for decl := range strings.SplitSeq(style, ";") {
		key, value, ok := strings.Cut(decl, ":")
		if !ok {
			continue
		}
		key = strings.ToLower(strings.TrimSpace(key))
		value = strings.ToLower(strings.TrimSpace(important.ReplaceAllString(value, "")))
		safe := literal.MatchString(value) || color.MatchString(value)
		zero := strings.TrimRight(value, "px%emrt") == "0"
		switch key {
		case "color":
			m.color = !safe
		case "background", "background-color", "background-image":
			if picture.MatchString(value) {
				m.picture = true
			} else if key != "background-image" {
				m.background = !safe
			}
		case "font", "font-size":
			m.size = !safe
		case "display":
			m.hidden = value == "none"
		case "visibility":
			m.hidden = m.hidden || value == "hidden"
		case "opacity":
			m.hidden = m.hidden || value == "0"
		case "max-height", "height":
			flat = flat || zero
		case "overflow":
			clipped = value == "hidden"
		}
	}
	m.hidden = m.hidden || flat && clipped
	return m
}

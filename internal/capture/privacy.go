package capture

import (
	"math"
	"net/mail"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"mailcatcher/internal/model"
)

// passage is a line of the email with the element that holds it.
type passage struct {
	text string
	node *Node // nil outside the HTML
}

const (
	maxPassages    = 5000
	maxPassageText = 4096
	maxPassageAll  = 256 << 10 // far past what anyone reads, and still quick
)

// passages splits the email into the lines a reader sees.
func passages(doc *Document) []passage {
	if doc == nil {
		return nil
	}
	var out []passage
	var line strings.Builder
	var first *Node
	total := 0
	flush := func() {
		if text := clip(tidy(line.String()), maxPassageText); text != "" && len(out) < maxPassages {
			out = append(out, passage{text, first})
			total += len(text)
		}
		line.Reset()
		first = nil
	}
	var visit func(*Node)
	visit = func(n *Node) {
		if n.Hidden || total > maxPassageAll {
			return
		}
		if n.Tag == "" {
			if first == nil && strings.TrimSpace(n.Text) != "" {
				first = n.Parent
			} else if first != nil && tidy(n.Text) != "" {
				first = common(first, n.Parent)
			}
			line.WriteString(n.Text)
			return
		}
		edge := n.Tag == "br" || block(n)
		if edge {
			flush()
		}
		for _, c := range n.Children {
			visit(c)
		}
		if edge {
			flush()
		}
	}
	visit(doc.Body)
	flush()
	return out
}

func common(a, b *Node) *Node {
	above := map[*Node]bool{}
	for n := a; n != nil; n = n.Parent {
		above[n] = true
	}
	for n := b; n != nil; n = n.Parent {
		if above[n] {
			return n
		}
	}
	return a
}

func clip(s string, limit int) string {
	if len(s) <= limit {
		return s
	}
	return strings.ToValidUTF8(s[:limit], "")
}

func textLines(text string) []passage {
	var out []passage
	total := 0
	for line := range strings.Lines(text) {
		if len(out) >= maxPassages || total > maxPassageAll {
			break
		}
		if line = clip(tidy(line), maxPassageText); line != "" {
			out = append(out, passage{text: line})
			total += len(line)
		}
	}
	return out
}

var (
	// Only prefixes that a provider gives to private keys.
	knownKey = regexp.MustCompile(`\b(?:(sk_live_|sk_test_|rk_live_|rk_test_|whsec_|ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|glpat-|xox[abprs]-|xapp-|sk-ant-|sk-proj-|npm_|dop_v1_|shpat_|shpss_|hf_|pypi-)[A-Za-z0-9_\-]{12,}|(SG\.)[A-Za-z0-9_\-]{16,}\.[A-Za-z0-9_\-]{16,}|(AKIA|ASIA)[A-Z0-9]{16}\b|(AIza)[A-Za-z0-9_\-]{35}|(sk-)[A-Za-z0-9]{32,})`)
	// The same shape with a product's own name, such as studio_live_.
	namedKey   = regexp.MustCompile(`\b([a-z][a-z0-9]{1,20}_(?:live|test|prod|secret|sk)_)([A-Za-z0-9]{12,})`)
	privateKey = regexp.MustCompile(`-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----`)
	keyLabel   = regexp.MustCompile(`(?i)\b(?:api|access|secret|private|auth|client|signing|webhook|bearer)[ _-]?(?:key|token|secret)s?\b`)
	keyValue   = regexp.MustCompile(`[A-Za-z0-9_\-+/=]{20,}`)
	webAddress = regexp.MustCompile(`(?i)\b(?:https?://|www\.)\S+`)

	passwordLabel = regexp.MustCompile(`(?i)\bpassword\b\s*(?:is\s*:?|:|=)\s*(\S+)`)
	passwordOnly  = regexp.MustCompile(`(?i)^(?:your |new |temporary |initial |default )*password:?$`)
	longDigits    = regexp.MustCompile(`\b\d(?:[ -]?\d){12,18}\b`)
	grouped       = regexp.MustCompile(`^\d{4}([ -])\d{4}[ -]\d{4}[ -]\d{4}(?:[ -]\d{1,3})?$|^3\d{3}[ -]\d{6}[ -]\d{5}$`)
	cardWord      = regexp.MustCompile(`(?i)\b(?:card|visa|mastercard|amex|american express|debit|credit)\b`)
	cardEnding    = regexp.MustCompile(`(?i)(?:\b(?:ending|ends|last (?:four|4)(?: digits)?)(?: (?:in|with|is))?:?|[•*x]{2,}[ -]?)\s*\d{4}\b`)
	cardExpiry    = regexp.MustCompile(`(?i)\bexp(?:iry|ires|iration)?(?: date)?\b[.: ]*(?:0[1-9]|1[0-2])\s*/\s*(?:20)?\d{2}(?:[^/\d]|$)`)
	birthDate     = regexp.MustCompile(`(?i)\b(?:date of birth|birth ?date|d\.?o\.?b\.?)\b\s*(?:is|:|-)?\s*(?:\d{1,4}[-/. ]|\d{1,2}(?:st|nd|rd|th)? [a-z]{3,9}|[a-z]{3,9} \d{1,2})`)
	identity      = regexp.MustCompile(`(?i)\b(?:social security|ssn|tax file number|tfn|passport|national insurance|medicare|driver['’]?s? licen[cs]e)\b(?: (?:number|no\.?))?\s*(?:is|:|-)?\s*([a-z]{0,2}\d[\d -]{5,}\d[a-z]?)\b`)
)

// inspectPrivacy looks for details that shouldn't travel by email. It reports
// what kind of thing it found and where, and never the value.
func (p *parser) inspectPrivacy(doc *Document) {
	m := p.msg
	shown := passages(doc)
	written := textLines(m.Text)
	places := []struct {
		name, where string
		lines       []passage
	}{
		{"HTML", "the email body", shown},
		{"Plain text", "the email body", written},
		{"Subject", "the subject", []passage{{text: clip(tidy(m.Subject), maxPassageText)}}},
	}
	if len(shown) > 0 {
		places[1].where = "the plain-text version"
	}
	name := recipientName(m)
	reported := map[string]bool{}
	for _, place := range places {
		var found groups
		report := func(key string, n *Node, f model.Finding) {
			if reported[key] {
				return
			}
			found.add(key, n, func() model.Finding {
				f.Location = place.name
				return f
			})
		}
		for i, line := range place.lines {
			// Everything here has a digit or a symbol in it.
			if !strings.ContainsAny(line.text, "0123456789!@#$%^&+=?") && !strings.Contains(line.text, "-----BEGIN") {
				continue
			}
			before := ""
			if i > 0 {
				before = place.lines[i-1].text
			}
			if value, prefix := apiKey(line.text, before); value != "" {
				f := model.Finding{Rule: "privacy.api_key", Severity: "error", Message: "API key in " + place.where, Fix: "Anyone with a copy of this email could use it. Link to a page that shows the key once."}
				if prefix != "" {
					f.Detail = map[string]string{"prefix": prefix}
				}
				report("key", line.node, f)
			}
			if password(line.text, before, m.Action) != "" {
				report("password", line.node, model.Finding{Rule: "privacy.password", Severity: "error", Message: "Password in " + place.where, Fix: "Send a link that lets the person choose their own password."})
			}
			if cardNumber(line.text, before) != "" {
				report("card", line.node, model.Finding{Rule: "privacy.card", Severity: "warning", Message: "Card number in " + place.where, Fix: "Show only the last four digits."})
			}
			if birthDate.MatchString(line.text) {
				report("birth", line.node, model.Finding{Rule: "privacy.personal", Severity: "warning", Message: "Date of birth in " + place.where, Fix: "Leave it out, or show it only after the person signs in.", Detail: map[string]string{"found": "date of birth"}})
			}
			if identity.MatchString(line.text) {
				report("identity", line.node, model.Finding{Rule: "privacy.personal", Severity: "warning", Message: "Identity number in " + place.where, Fix: "Leave it out, or show it only after the person signs in.", Detail: map[string]string{"found": "identity number"}})
			}
			if near := line.text + " " + before; cardWord.MatchString(near) && cardEnding.MatchString(near) && cardExpiry.MatchString(line.text) {
				f := model.Finding{Rule: "privacy.personal", Severity: "warning", Message: "Card details", Fix: "The last four digits and an expiry date appear in the body. Leave out the expiry date.", Detail: map[string]string{"found": "last four digits, expiry date"}}
				if name != "" && mentions(place.lines, name) {
					f.Message, f.Fix = "Name and card details", "A name, the last four digits and an expiry date appear in the body. Leave out the expiry date."
					f.Detail["found"] = "name, " + f.Detail["found"]
				}
				report("details", line.node, f)
			}
		}
		p.reportAll(found)
		// The plain-text part repeats the HTML, so report each problem once.
		for key := range found.at {
			reported[key] = true
		}
	}
}

// apiKey returns the first key on a line, and its public prefix if it has one.
func apiKey(line, before string) (value, prefix string) {
	if key := privateKey.FindString(line); key != "" {
		return key, ""
	}
	line = webAddress.ReplaceAllString(line, " ")
	if !slices.ContainsFunc(strings.Fields(line), func(word string) bool { return len(word) >= 16 }) {
		return "", ""
	}
	if m := knownKey.FindStringSubmatch(line); m != nil {
		for _, prefix := range m[1:] {
			if prefix != "" {
				return m[0], prefix
			}
		}
	}
	if m := namedKey.FindStringSubmatch(line); m != nil && mixed(m[2]) {
		return m[0], m[1]
	}
	at := keyLabel.FindStringIndex(line)
	rest := line
	if at != nil {
		rest = line[at[1]:]
	} else if !keyLabel.MatchString(before) || strings.Contains(line, " ") {
		return "", ""
	}
	for _, value := range keyValue.FindAllString(rest, 4) {
		if mixed(value) && entropy(value) >= 3.5 {
			return value, ""
		}
	}
	return "", ""
}

func mixed(s string) bool {
	return strings.ContainsFunc(s, unicode.IsDigit) && strings.ContainsFunc(s, unicode.IsLetter)
}

// entropy is the bits per character, which separates random keys from words.
func entropy(s string) float64 {
	counts := map[rune]float64{}
	for _, r := range s {
		counts[r]++
	}
	var bits float64
	for _, n := range counts {
		share := n / float64(len(s))
		bits -= share * math.Log2(share)
	}
	return bits
}

func password(line, before string, action *model.Action) string {
	value := ""
	if m := passwordLabel.FindStringSubmatch(line); m != nil {
		value = m[1]
	} else if passwordOnly.MatchString(before) && !strings.Contains(line, " ") {
		value = line
	}
	value = strings.TrimRight(value, ".,;)\"'")
	if len(value) < 6 || len(value) > 64 || webAddress.MatchString(value) || placeholder.MatchString(value) || strings.Contains(value, "@") && strings.Contains(value, ".") {
		return ""
	}
	letters := strings.ContainsFunc(value, unicode.IsLetter)
	other := strings.ContainsFunc(value, func(r rune) bool {
		return unicode.IsDigit(r) || strings.ContainsRune("!@#$%^&+=?", r)
	})
	// All digits is a one-time code. Words alone are a sentence.
	if !letters || !other || action != nil && action.Code == value {
		return ""
	}
	return value
}

func cardNumber(line, before string) string {
	for _, found := range longDigits.FindAllString(line, 8) {
		digits := strings.NewReplacer(" ", "", "-", "").Replace(found)
		if !issued(digits) || !luhn(digits) {
			continue
		}
		if grouped.MatchString(found) || cardWord.MatchString(line) || cardWord.MatchString(before) {
			return found
		}
	}
	return ""
}

func issued(n string) bool {
	two, four := n[:2], n[:4]
	switch len(n) {
	case 15:
		return two == "34" || two == "37"
	case 13, 19:
		return n[0] == '4'
	case 16:
		return n[0] == '4' || two >= "51" && two <= "55" || four >= "2221" && four <= "2720" || four == "6011" || two == "65" || two == "35"
	}
	return false
}

func luhn(digits string) bool {
	sum := 0
	for i := range digits {
		d := int(digits[len(digits)-1-i] - '0')
		if i%2 == 1 {
			if d *= 2; d > 9 {
				d -= 9
			}
		}
		sum += d
	}
	return sum%10 == 0 && strings.Trim(digits, digits[:1]) != ""
}

func recipientName(m *model.Message) string {
	parser := mail.AddressParser{WordDecoder: words}
	if list, err := parser.ParseList(m.To); err == nil && len(list) > 0 {
		return tidy(list[0].Name)
	}
	return ""
}

func mentions(lines []passage, name string) bool {
	first, _, _ := strings.Cut(name, " ")
	if len(first) < 2 {
		return false
	}
	word := regexp.MustCompile(`(?i)(?:^|\PL)` + regexp.QuoteMeta(first) + `(?:\PL|$)`)
	for _, line := range lines {
		if word.MatchString(line.text) {
			return true
		}
	}
	return false
}

// Secret is a value in an email that nobody needs in order to fix its design.
type Secret struct{ Value, Label string }

// Secrets finds keys, passwords, card numbers and sign-in codes, so a copy that
// leaves Mailcatcher can go without them.
func Secrets(m *model.Message) []Secret {
	raw := m.SourceBytes
	if len(raw) == 0 {
		raw = []byte(m.Source)
	}
	var out []Secret
	add := func(value, label string) {
		if value != "" && len(out) < 64 && !slices.Contains(out, Secret{value, label}) {
			out = append(out, Secret{value, label})
		}
	}
	if m.Action != nil {
		add(m.Action.Code, "[code]")
	}
	lines := append(textLines(m.Text), passage{text: clip(tidy(m.Subject), maxPassageText)})
	if doc := read(raw, m.MailFrom, m.RcptTo, nil, false).document(); doc != nil {
		lines = append(passages(doc), lines...)
	}
	before := ""
	for _, line := range lines {
		// A line can hold several, so look again without the one just found.
		for rest, tries := line.text, 0; tries < 8; tries++ {
			value, label := "", "[API key]"
			if value, _ = apiKey(rest, before); value == "" {
				value, label = password(rest, before, m.Action), "[password]"
			}
			if value == "" {
				value, label = cardNumber(rest, before), "[card number]"
			}
			if value == "" {
				break
			}
			add(value, label)
			rest = strings.ReplaceAll(rest, value, " ")
		}
		before = line.text
	}
	return out
}

package diff

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

const month = `(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sept?(?:ember)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)`

var (
	// A date, amount or time is one word here, so "8 January" changes as a whole.
	tokens = regexp.MustCompile(`(?i:` +
		`(?:(?:mon|tues|wednes|thurs|fri|satur|sun)day,? )?\d{1,2}(?:st|nd|rd|th)? ` + month + `(?:,? \d{4})?\b` +
		`|` + month + `\.? \d{1,2}(?:st|nd|rd|th)?(?:,? \d{4})?\b)` +
		`|(?:[$€£¥₹]|\b(?:USD|AUD|NZD|CAD|GBP|EUR|JPY|CHF) ?)-?\d(?:[\d.,]*\d)?` +
		`|\d(?:[\d.,]*\d)? ?(?:[€£¥₹]|(?:USD|AUD|NZD|CAD|GBP|EUR|JPY|CHF)\b)` +
		`|\d{1,2}[:.]\d{2} ?(?i:am|pm)\b|\d{1,2} ?(?i:am|pm)\b` +
		`|(?i:https?://|www\.)\S+` +
		`|[\pL\d](?:[^\s]*[\pL\d])?|\S`)
	isDate   = regexp.MustCompile(`(?i)^(?:\pL+day,? )?\d{1,2}(?:st|nd|rd|th)? ` + month + `\b|^` + month + `\.? \d{1,2}\b|^\d{1,4}[-/.]\d{1,2}[-/.]\d{1,4}$`)
	isTime   = regexp.MustCompile(`(?i)^\d{1,2}(?:[:.]\d{2})? ?(?:am|pm)$|^\d{1,2}:\d{2}$`)
	isAmount = regexp.MustCompile(`^(?:[$€£¥₹]|[A-Z]{3} ?)-?\d|\d ?(?:[€£¥₹]|[A-Z]{3})$|^\d{1,3}(?:,\d{3})*\.\d{2}$`)
	isNumber = regexp.MustCompile(`^\d+(?:[.,]\d+)*$`)

	expires   = regexp.MustCompile(`(?i)\b(?:valid (?:until|to|till)|good until|expir(?:es?|y|ing)(?: date)?(?: (?:on|is|at))?|ends(?: on)?)[: ]*$`)
	falls     = regexp.MustCompile(`(?i)\b(?:due(?: (?:on|by|date))?|pay(?:able)? by|payment by)[: ]*$`)
	amounts   = regexp.MustCompile(`(?i)\b(sub-?total|(?:grand |order |invoice )?total|amount due|amount|balance(?: due)?|deposit|gst|vat|tax|price|refund|discount|shipping|delivery|fee|credit)\b[^.!?]{0,24}$`)
	numbered  = regexp.MustCompile(`(?i)\b(quote|order|invoice|booking|reservation|receipt|ticket|case|account|customer|tracking|purchase order|job|project)(?: (?:number|no\.?|id|ref(?:erence)?))?[:# ]*$`)
	reference = regexp.MustCompile(`(?i)\b(reference|ref|code|id)(?: (?:number|is))?[.: ]*$`)
	labelled  = regexp.MustCompile(`([\pL][\pL\d '’/-]{0,38}):\s*$`)
)

type token struct{ start, end int }

func split(line string) []token {
	found := tokens.FindAllStringIndex(line, 600)
	out := make([]token, len(found))
	for i, at := range found {
		out[i] = token{at[0], at[1]}
	}
	return out
}

// edit is a run of words that differs. Positions are bytes in each line.
type edit struct{ a, b token }

// edits compares two lines word by word.
func edits(a, b string) (out []edit) {
	x, y := split(a), split(b)
	same := func(i, j int) bool { return a[x[i].start:x[i].end] == b[y[j].start:y[j].end] }
	head := 0
	for head < len(x) && head < len(y) && same(head, head) {
		head++
	}
	tail := 0
	for tail < len(x)-head && tail < len(y)-head && same(len(x)-1-tail, len(y)-1-tail) {
		tail++
	}
	span := func(list []token, line string, from, to int) token {
		if from == to {
			at := len(line)
			if from < len(list) {
				at = list[from].start
			}
			return token{at, at}
		}
		return token{list[from].start, list[to-1].end}
	}
	add := func(i0, i1, j0, j1 int) {
		if i0 < i1 || j0 < j1 {
			out = append(out, edit{span(x, a, i0, i1), span(y, b, j0, j1)})
		}
	}
	n, m := len(x)-tail-head, len(y)-tail-head
	if n*m == 0 || n*m > 40_000 {
		add(head, head+n, head, head+m)
		return out
	}
	wide := m + 1
	length := make([]uint16, (n+1)*wide)
	for i := n - 1; i >= 0; i-- {
		for j := m - 1; j >= 0; j-- {
			if same(head+i, head+j) {
				length[i*wide+j] = length[(i+1)*wide+j+1] + 1
			} else {
				length[i*wide+j] = max(length[(i+1)*wide+j], length[i*wide+j+1])
			}
		}
	}
	i0, j0 := 0, 0
	for i, j := 0, 0; i <= n && j <= m; {
		switch {
		case i < n && j < m && same(head+i, head+j):
			add(head+i0, head+i, head+j0, head+j)
			i, j = i+1, j+1
			i0, j0 = i, j
		case i < n && (j == m || length[(i+1)*wide+j] >= length[i*wide+j+1]):
			i++
		case j < m:
			j++
		default:
			add(head+i0, head+i, head+j0, head+j)
			return out
		}
	}
	return out
}

func capital(s string) string {
	r, size := utf8.DecodeRuneInString(s)
	if size == 0 {
		return s
	}
	return string(unicode.ToUpper(r)) + strings.ToLower(s[size:])
}

// valueName says what a changed value is, from the words before and after it.
func valueName(before, after, value, label string) string {
	if m := labelled.FindStringSubmatch(before); m != nil {
		return capitalFirst(strings.TrimSpace(m[1]))
	}
	switch {
	case isDate.MatchString(value):
		switch {
		case expires.MatchString(before):
			return "Expiry date"
		case falls.MatchString(before):
			return "Due date"
		}
		return or(label, "Date")
	case isTime.MatchString(value):
		return or(label, "Time")
	case isAmount.MatchString(value):
		if m := amounts.FindStringSubmatch(before); m != nil {
			return upperTax(capital(m[1]))
		}
		return or(label, "Amount")
	}
	if m := numbered.FindStringSubmatch(before); m != nil {
		return capital(m[1]) + " number"
	}
	if m := reference.FindStringSubmatch(before); m != nil {
		if strings.EqualFold(m[1], "code") {
			return "Code"
		}
		return "Reference"
	}
	if m := amounts.FindStringSubmatch(before); m != nil && isNumber.MatchString(value) {
		return upperTax(capital(m[1]))
	}
	if label != "" {
		return label
	}
	if isNumber.MatchString(value) {
		next := strings.FieldsFunc(after, func(r rune) bool { return !unicode.IsLetter(r) })
		if len(next) > 0 && strings.HasPrefix(strings.TrimSpace(after), next[0]) {
			noun := strings.ToLower(next[0])
			if !strings.HasSuffix(noun, "s") {
				noun += "s"
			}
			return "Number of " + noun
		}
		return "Number"
	}
	return "Reference"
}

func or(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func upperTax(s string) string {
	if s == "Gst" || s == "Vat" {
		return strings.ToUpper(s)
	}
	return s
}

func capitalFirst(s string) string {
	r, size := utf8.DecodeRuneInString(s)
	if size == 0 {
		return s
	}
	return string(unicode.ToUpper(r)) + s[size:]
}

// slug makes the stable part of an ID.
func slug(s string) string {
	var out strings.Builder
	for word := range strings.FieldsFuncSeq(strings.ToLower(s), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) }) {
		if out.Len() > 40 {
			break
		}
		if out.Len() > 0 {
			out.WriteByte('-')
		}
		out.WriteString(word)
	}
	return out.String()
}

func clip(s string, limit int) string {
	r := []rune(s)
	if len(r) <= limit {
		return s
	}
	cut := strings.TrimRight(string(r[:limit]), " ,.;:")
	if i := strings.LastIndexByte(cut, ' '); i > len(cut)/2 {
		cut = strings.TrimRight(cut[:i], " ,.;:")
	}
	return cut + "…"
}

// around keeps a few words on each side of an edit, so it can be found.
func around(line string, at token, limit int) string {
	from, to := at.start, at.end
	for range 3 {
		if i := strings.LastIndexByte(strings.TrimRight(line[:from], " "), ' '); i >= 0 {
			from = i + 1
		} else {
			from = 0
		}
		if i := strings.IndexByte(strings.TrimLeft(line[to:], " "), ' '); i >= 0 {
			to += len(line[to:]) - len(strings.TrimLeft(line[to:], " ")) + i
		} else {
			to = len(line)
		}
	}
	out := clip(strings.TrimSpace(line[from:to]), limit)
	if from > 0 {
		out = "…" + out
	}
	if to < len(line) && !strings.HasSuffix(out, "…") {
		out += "…"
	}
	return out
}

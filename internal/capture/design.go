package capture

import (
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/mail"
	"net/url"
	"path"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"mailcatcher/internal/model"
)

const maxPreheader = 200

// preheader is what an inbox shows after the subject. A hidden line at the very
// top is there on purpose. Without one, mail apps use the first words,
// which include alt text.
func preheader(m *model.Message, doc *Document) *model.Preheader {
	if doc == nil {
		for _, line := range textLines(m.Text) {
			if readable(line.text) {
				return &model.Preheader{Text: shorten(line.text, maxPreheader)}
			}
		}
		return nil
	}
	var out strings.Builder
	explicit, words := false, false
	doc.Body.Walk(func(n *Node) bool {
		if explicit || out.Len() > 4*maxPreheader {
			return false
		}
		if n.Hidden || n.Tag != "" && invisible(n.Style) && n.Words() != "" {
			var hidden strings.Builder
			n.Walk(func(c *Node) bool {
				hidden.WriteString(c.Text)
				return true
			})
			if text := tidy(hidden.String()); !words && readable(text) {
				out.Reset() // Only a logo's alt text came before it.
				out.WriteString(text)
				explicit = true
			}
			return false
		}
		switch {
		case n.Tag == "":
			out.WriteString(n.Text)
			words = words || strings.TrimSpace(n.Text) != ""
		case n.Tag == "img":
			out.WriteString(" " + n.Alt + " ")
		case n.Tag == "br" || block(n):
			out.WriteByte(' ')
		}
		return true
	})
	if !readable(out.String()) {
		return nil
	}
	return &model.Preheader{Text: shorten(tidy(out.String()), maxPreheader), Explicit: explicit}
}

func invisible(s Style) bool {
	return s.Size > 0 && s.Size <= 2 || s.Color.Known && s.Color.A == 0
}

func shorten(s string, limit int) string {
	r := []rune(s)
	if len(r) <= limit {
		return s
	}
	cut := string(r[:limit])
	if i := strings.LastIndexByte(cut, ' '); i > limit/2 {
		cut = cut[:i]
	}
	return cut
}

// digest is empty when part of the email couldn't be read, so two broken
// captures never look like the same content.
func (p *parser) digest(doc *Document) string {
	m := p.msg
	if p.incomplete || p.htmlBody != "" && doc == nil {
		return ""
	}
	h := sha256.New()
	field := func(kind, value string) { fmt.Fprintf(h, "%s %d\n%s\n", kind, len(value), value) }
	field("subject", tidy(m.Subject))
	if doc != nil {
		field("html", doc.Body.Words())
	}
	if m.Preheader != nil && m.Preheader.Explicit {
		field("preheader", m.Preheader.Text)
	}
	field("text", tidy(m.Text))
	links := slices.Clone(m.Links)
	slices.Sort(links)
	for _, link := range links {
		field("link", link)
	}
	for _, a := range m.Attachments {
		sum := sha256.Sum256(a.Data)
		field("attachment", string(sum[:]))
	}
	return hex.EncodeToString(h.Sum(nil)[:16])
}

// layout is empty when the design couldn't be read.
func (p *parser) layout(doc *Document) string {
	m := p.msg
	if p.htmlBody != "" && doc == nil {
		return ""
	}
	mask := NewMask(m)
	h := sha256.New()
	fmt.Fprintf(h, "text %t\n", strings.TrimSpace(m.Text) != "")
	if doc == nil {
		last := ""
		for _, line := range textLines(m.Text) {
			if text := mask.Text(line.text); text != last {
				fmt.Fprintf(h, "%s\n", text)
				last = text
			}
		}
	} else {
		fmt.Fprintf(h, "sheet %s\n", doc.Sheet)
		d := designer{mask: mask, attachments: m.Attachments}
		io.WriteString(h, d.shape(doc.Body))
	}
	return hex.EncodeToString(h.Sum(nil)[:16])
}

type designer struct {
	mask        *Mask
	attachments []model.Attachment
	read        int
}

// text masks the words of an ordinary email in full. In a huge one the rest
// only loses its digits.
func (d *designer) text(s string) string {
	if d.read += len(s); d.read > maxPassageAll {
		return strings.Map(func(r rune) rune {
			if unicode.IsDigit(r) {
				return -1
			}
			return r
		}, s)
	}
	return d.mask.Text(s)
}

// shape writes an element without anything that differs between recipients.
// Long shapes become hashes, so a deep email costs no more than a flat one.
func (d *designer) shape(n *Node) string {
	if n.Tag == "" {
		return d.text(tidy(n.Text))
	}
	var out strings.Builder
	out.WriteString("<" + n.Tag)
	keys := make([]string, 0, len(n.Own))
	for key := range n.Own {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	for _, key := range keys {
		out.WriteString(";" + key + ":" + n.Own[key])
	}
	if n.Hidden {
		out.WriteString(";hidden")
	}
	if n.Link != "" {
		out.WriteString(" to " + d.mask.Host(n.Link))
	}
	if n.Tag == "img" {
		out.WriteString(" picture " + d.picture(n) + " " + d.text(n.Alt))
	}
	out.WriteByte('>')
	item := d.item(n)
	last, items := "", false
	for _, c := range n.Children {
		if c.Tag == "" && tidy(c.Text) == "" {
			continue
		}
		shape := ""
		if item && c.Tag != "" {
			shape = d.blank(c)
		} else {
			shape = d.shape(c)
		}
		// Rows of data repeat for as many items as a customer has. Their
		// stripes and last borders depend on the count, so one row stands for all.
		if repeated := d.item(c); repeated && items {
			continue
		} else {
			items = repeated
		}
		if shape != last || !repeats[c.Tag] {
			out.WriteString(shape)
		}
		last = shape
	}
	out.WriteString("</>")
	if out.Len() > 256 {
		sum := sha256.Sum256([]byte(out.String()))
		return string(sum[:])
	}
	return out.String()
}

// blank keeps an item's design and drops its words.
func (d *designer) blank(n *Node) string {
	if n.Tag == "" {
		return "*"
	}
	bare := *n
	bare.Children = nil
	var out strings.Builder
	out.WriteString(d.shape(&bare))
	for _, c := range n.Children {
		if c.Tag != "" || tidy(c.Text) != "" {
			out.WriteString(d.blank(c))
		}
	}
	return out.String()
}

// repeats are the elements emails use for a list of things.
var repeats = names("tr li table div p")

var (
	// Lines every customer gets, such as a total, keep their label.
	summary = regexp.MustCompile(`(?i)^(?:sub[- ]?total|(?:grand |order |invoice |quote )?total|(?:sales )?tax|gst|vat|discount|shipping|delivery|postage|freight|balance|deposit|amount|paid|due|payment|refund|credit|fee|surcharge|price|savings?)\b|:$`)
	money   = regexp.MustCompile(`(?:[$€£¥₹]|\b(?:USD|AUD|NZD|CAD|GBP|EUR|JPY|CHF|kr)\b)\s?-?\d[\d.,  ]*|\d[\d.,]*\s?(?:[€£¥₹]|\b(?:USD|AUD|NZD|CAD|GBP|EUR|JPY|CHF|kr)\b)|\b\d{1,3}(?:,\d{3})*\.\d{2}\b`)
)

// item reports whether a row is one of the customer's own, such as a product
// with its price. The price is what tells it from a row of fixed text.
func (d *designer) item(n *Node) bool {
	if n.Tag != "tr" && n.Tag != "li" {
		return false
	}
	var cells []string
	for _, c := range n.Children {
		if c.Tag == "td" || c.Tag == "th" {
			if text := c.Words(); text != "" {
				cells = append(cells, text)
			}
			if c.contains("table") {
				return false
			}
		}
	}
	if n.Tag == "li" {
		text := n.Words()
		return digits(text) && money.MatchString(text)
	}
	if len(cells) < 2 || !slices.ContainsFunc(cells[1:], digits) {
		return false
	}
	return !summary.MatchString(cells[0]) && slices.ContainsFunc(cells[1:], func(s string) bool { return money.MatchString(s) && len(s) < 40 })
}

func digits(s string) bool { return strings.ContainsFunc(s, unicode.IsDigit) }

// Item reports whether a row holds a product or a line of a bill.
func (n *Node) Item() bool { return (&designer{}).item(n) }

func (n *Node) contains(tag string) bool {
	return slices.ContainsFunc(n.Children, func(c *Node) bool { return c.Tag == tag || c.contains(tag) })
}

// picture names an image by its file. A tracking pixel and a customer's own
// picture differ each time, so only their host counts.
func (d *designer) picture(n *Node) string {
	src := n.Source
	if id, ok := strings.CutPrefix(strings.ToLower(src), "cid:"); ok {
		for _, a := range d.attachments {
			if id, _ = url.PathUnescape(src[4:]); a.CID == contentID(id) {
				sum := sha256.Sum256(a.Data)
				return string(sum[:8])
			}
		}
		return "missing"
	}
	if len(src) >= 5 && strings.EqualFold(src[:5], "data:") {
		sum := sha256.Sum256([]byte(src))
		return string(sum[:8])
	}
	u, err := url.Parse(src)
	if err != nil {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	if n.Own["width"] == "1" || n.Own["height"] == "1" || n.Own["width"] == "1px" || n.Hidden {
		return host
	}
	parts := strings.Split(u.Path, "/")
	for i, part := range parts {
		name := strings.TrimSuffix(part, path.Ext(part))
		if name != "" && strings.Trim(name, "0123456789-") == "" || random(name) {
			parts[i] = "#"
		}
	}
	return host + strings.Join(parts, "/")
}

// Picture identifies an image by its file or contents, whoever it was sent to.
func Picture(n *Node, attachments []model.Attachment) string {
	return (&designer{attachments: attachments}).picture(n)
}

// Mask removes what differs between two people who get the same email.
type Mask struct {
	names map[string]bool
	full  []string
	code  string
}

// Mailbox names that are ordinary words. Masking "booking" for one recipient
// would change the design of every booking email they get.
var ordinary = names("account accounts admin administrator alert alerts all app billing booking bookings care client clients contact customer customers demo dev developer email enquiries example finance guest guests hello help hi info invoice invoices local localhost mail mailbox manager marketing me member members news newsletter noreply no reply notifications office order orders owner payment payments person postmaster qa quote quotes receipt receipts recipient reservations sales security service services staff staging support team test tester testing tests user users web webmaster welcome work")

var greeting = names("mr mrs ms miss dr prof sir and the of via for from")

func NewMask(m *model.Message) *Mask {
	mask := &Mask{names: map[string]bool{}}
	if m.Action != nil {
		mask.code = m.Action.Code
	}
	sender := strings.ToLower(m.From + " " + m.MailFrom)
	learn := func(value string) {
		for _, word := range strings.FieldsFunc(value, func(r rune) bool { return !unicode.IsLetter(r) && r != '\'' && r != '’' }) {
			word = strings.ToLower(word)
			if len([]rune(word)) > 1 && !ordinary[word] && !greeting[word] && !containsWord(sender, word) {
				mask.names[word] = true
			}
		}
	}
	add := func(address *mail.Address) {
		if name := tidy(address.Name); name != "" && !strings.Contains(name, "@") {
			learn(name)
			if strings.Contains(name, " ") && !containsWord(sender, strings.ToLower(name)) {
				mask.full = append(mask.full, name)
			}
		}
		local, domain, _ := strings.Cut(address.Address, "@")
		learn(local)
		labels := strings.Split(site(strings.ToLower(domain)), ".")
		if len(labels[0]) > 2 {
			learn(labels[0])
		}
	}
	parser := mail.AddressParser{WordDecoder: words}
	if list, err := parser.ParseList(m.To); err == nil {
		for _, address := range list[:min(len(list), 50)] {
			add(address)
		}
	}
	for _, rcpt := range m.RcptTo[:min(len(m.RcptTo), 50)] {
		add(&mail.Address{Address: rcpt})
	}
	return mask
}

// Names lists the recipient's names, longest first, for hiding them.
func (mask *Mask) Names() []string {
	out := slices.Clone(mask.full)
	for word := range mask.names {
		if len([]rune(word)) > 2 {
			out = append(out, word)
		}
	}
	slices.SortFunc(out, func(a, b string) int { return cmp.Or(cmp.Compare(len(b), len(a)), strings.Compare(a, b)) })
	return out
}

func containsWord(text, word string) bool {
	for {
		i := strings.Index(text, word)
		if i < 0 {
			return false
		}
		before, after := []rune(text[:i]), []rune(text[i+len(word):])
		if (len(before) == 0 || !unicode.IsLetter(before[len(before)-1])) && (len(after) == 0 || !unicode.IsLetter(after[0])) {
			return true
		}
		text = text[i+len(word):]
	}
}

var (
	anyAddress = regexp.MustCompile(`[\pL\d._%+'-]+@[\pL\d-]+(?:\.[\pL\d-]+)+`)
	months     = `(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)`
	days       = `(?:mon|tues?|wed(?:nes)?|thu(?:rs)?|fri|sat(?:ur)?|sun)(?:day)?`
	dated      = regexp.MustCompile(`(?i)\b` + months + `\b\.?,?\s*#|#\s*(?:of\s+)?` + months + `\b`)
	weekday    = regexp.MustCompile(`\b(?:Mon|Tues|Wednes|Thurs|Fri|Satur|Sun)day\b|(?i:\b` + days + `\b\.?,?\s*#)`)
	clock      = regexp.MustCompile(`#\s*(?i:am|pm|a\.m\.|p\.m\.)(?:\b|$)|#\s*\(?(?:UTC|GMT|AEST|AEDT|ACST|ACDT|AWST|NZST|NZDT|[ECMP][SD]T|BST|CES?T|IST|JST)\b\)?`)
	numeral    = regexp.MustCompile(`[\pL\d]*\d[\pL\d]*(?:[-/:.,][\pL\d]*\d[\pL\d]*)*`)
	runs       = regexp.MustCompile(`#(?:[\s,./–-]*#)+`)
	plural     = regexp.MustCompile(`# (\pL{3,}?)s\b`)
	prefixed   = regexp.MustCompile(`(?:\b[A-Z]{1,5}[-/]|#|[$€£¥₹+-])\s?#|#\s?(?:[€£¥₹]|\b(?:USD|AUD|NZD|CAD|GBP|EUR|JPY|CHF|kr)\b)|\b(?:USD|AUD|NZD|CAD|GBP|EUR|JPY|CHF)\s#`)
	owned      = regexp.MustCompile(`@name['’]s?`)
	people     = regexp.MustCompile(`@name(?:[\s-]+(?:\pL{1,3}\s+){0,2}@name)+`)
	letters    = regexp.MustCompile(`\pL[\pL'’]*`)
)

// Text returns the fixed words, with a # for each value and @name for a person.
func (m *Mask) Text(s string) string {
	if s == "" {
		return ""
	}
	if m.code != "" {
		s = strings.ReplaceAll(s, m.code, "#")
	}
	// Most text has none of these, and a quick look is far cheaper than a match.
	if strings.Contains(s, "://") {
		s = plainLink.ReplaceAllStringFunc(s, func(link string) string { return webHost(trimLink(link)) + " " })
	}
	if strings.Contains(s, "@") {
		s = anyAddress.ReplaceAllString(s, "@name")
	}
	for _, name := range m.full {
		s = strings.ReplaceAll(s, name, "@name")
	}
	if len(m.names) > 0 {
		s = letters.ReplaceAllStringFunc(s, func(word string) string {
			// Names are capitalised. A lower-case match is an ordinary word.
			if first, _ := utf8.DecodeRuneInString(word); !unicode.IsUpper(first) {
				return word
			}
			bare := strings.TrimSuffix(strings.TrimSuffix(word, "'s"), "’s")
			if m.names[strings.ToLower(word)] || m.names[strings.ToLower(bare)] {
				return "@name"
			}
			return word
		})
	}
	if strings.Contains(s, "@name") {
		s = strings.ReplaceAll(s, "@@name", "@name")
		s = owned.ReplaceAllString(s, "@name")
		s = people.ReplaceAllString(s, "@name")
	}
	if digits(s) {
		s = numeral.ReplaceAllString(s, "#")
	}
	if strings.Contains(s, "day") {
		s = weekday.ReplaceAllString(s, "#")
	}
	if strings.Contains(s, "#") {
		for range 2 {
			for _, value := range []*regexp.Regexp{prefixed, clock, dated, weekday, runs} {
				s = value.ReplaceAllString(s, "#")
			}
		}
		s = plural.ReplaceAllString(s, "# $1")
	}
	return tidy(s)
}

// Host is where a link goes, without the path, token or customer.
func (m *Mask) Host(link string) string {
	u, err := url.Parse(link)
	if err != nil {
		return "invalid"
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return u.Scheme
	}
	labels := strings.Split(strings.ToLower(u.Hostname()), ".")
	for i, label := range labels[:len(labels)-1] {
		if m.names[label] && i < len(labels)-2 {
			labels[i] = "@name"
		}
	}
	return strings.Join(labels, ".")
}

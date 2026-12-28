package capture

import (
	"errors"
	"io"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"

	"golang.org/x/net/html"

	"mailcatcher/internal/model"
)

// Document is the sanitized email parsed the way WebKit parses the preview,
// with the original link targets and image sources beside each element.
type Document struct {
	Body *Node
	// Sheet is the email's own style blocks. These checks don't apply them.
	Sheet string
}

// Node is an element, or text when Tag is empty.
type Node struct {
	Tag      string
	Text     string
	Parent   *Node
	Children []*Node
	// Own holds the element's inline styles and older styling attributes.
	Own    map[string]string
	Style  Style
	Link   string // original target of a link
	Source string // original address of a picture
	Alt    string
	HasAlt bool
	Hidden bool
	class  string
	index  int
	place  int // its mark, counting from 1
	number int // the link's or picture's number in a finding
}

// Style is what the element's own text looks like.
type Style struct {
	Color, Background Color
	Size              float64 // pixels, or 0 when a style block sets it
	Bold              bool
	link              bool // still the mail app's own link colour
}

// Path is the element's place for the app: child indexes from the body.
func (n *Node) Path() string {
	if n == nil {
		return ""
	}
	if n.Tag == "" {
		n = n.Parent
	}
	var steps []string
	for ; n != nil && n.Parent != nil; n = n.Parent {
		steps = append(steps, strconv.Itoa(n.index))
	}
	for i, j := 0, len(steps)-1; i < j; i, j = i+1, j-1 {
		steps[i], steps[j] = steps[j], steps[i]
	}
	return strings.Join(steps, ".")
}

// Walk visits the element and everything in it, in order. Return false to skip
// what is inside.
func (n *Node) Walk(visit func(*Node) bool) {
	if n == nil || !visit(n) {
		return
	}
	for _, c := range n.Children {
		c.Walk(visit)
	}
}

// Words returns the visible text with its spacing tidied.
func (n *Node) Words() string {
	var out strings.Builder
	n.Walk(func(c *Node) bool {
		switch {
		case c.Hidden:
			return false
		case c.Tag == "":
			out.WriteString(c.Text)
		case c.Tag == "br" || block(c):
			out.WriteByte(' ')
		}
		return true
	})
	return tidy(out.String())
}

var blocks = names("address article blockquote body caption center dd div dl dt figcaption figure footer h1 h2 h3 h4 h5 h6 header hr li main ol p pre section table tbody td tfoot th thead tr ul")

func block(n *Node) bool {
	if display := n.Own["display"]; display != "" {
		return !strings.HasPrefix(display, "inline")
	}
	return blocks[n.Tag]
}

// Block reports whether the element starts its own line.
func (n *Node) Block() bool { return block(n) }

var unseen = strings.NewReplacer("\u200b", "", "\u200c", "", "\u200d", "", "\ufeff", "", "\u034f", "", "\u00ad", "", "\u2060", "", "\u00a0", " ", "\u2007", " ", "\u202f", " ")

// tidy drops the invisible padding emails use and collapses white space.
func tidy(s string) string {
	if strings.ContainsFunc(s, func(r rune) bool { return r > unicode.MaxASCII }) {
		s = unseen.Replace(s)
	}
	return strings.Join(strings.Fields(s), " ")
}

// Tidy is how every comparison here reads text.
func Tidy(s string) string { return tidy(s) }

// mark keeps what sanitizing removes. The parser carries it as an index on the
// element, so a link still belongs to the right place after the HTML parser
// has repaired the markup.
type mark struct {
	href, src, class                 string
	picture, color, background, size bool // set, but not by the sanitized HTML
	hidden                           bool
	number                           int
}

const markKey = "data-m"

// The parser compares formatting elements by their attributes, so marking them
// could change the tree. A link is safe because two can't be open together.
var formatting = names("b big code em font i s small strike strong tt u")

const (
	maxMarkup = 4 << 20
	parseTime = 500 * time.Millisecond
)

var errMarkup = errors.New("too much markup")

// Crossed formatting tags can multiply into a far larger tree. Stop feeding the
// parser instead of letting one email use the machine.
type boundedReader struct {
	io.Reader
	until time.Time
}

func (r boundedReader) Read(b []byte) (int, error) {
	if time.Now().After(r.until) {
		return 0, errMarkup
	}
	return r.Reader.Read(b)
}

func readDocument(markup string, marks []mark, page mark, body []html.Attribute, rules sheet) *Document {
	if len(markup) > maxMarkup {
		return nil
	}
	const before, after = "<!doctype html><html><head></head><body>", "</body></html>"
	root, err := html.Parse(boundedReader{io.MultiReader(strings.NewReader(before), strings.NewReader(markup), strings.NewReader(after)), time.Now().Add(parseTime)})
	if err != nil {
		return nil
	}
	var find func(*html.Node) *html.Node
	find = func(n *html.Node) *html.Node {
		if n.Type == html.ElementNode && n.Data == "body" {
			return n
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			if b := find(c); b != nil {
				return b
			}
		}
		return nil
	}
	source := find(root)
	if source == nil {
		return nil
	}
	b := builder{marks: marks, rules: rules}
	base := Style{Color: rgb(0x15, 0x16, 0x19), Background: rgb(255, 255, 255), Size: 16}
	doc := &Document{Body: &Node{Tag: "body", Own: ownStyles("body", body), class: page.class, Hidden: page.hidden}}
	b.style(doc.Body, base, page)
	b.children(doc.Body, source)
	return doc
}

type builder struct {
	marks []mark
	rules sheet
}

func (b *builder) children(parent *Node, source *html.Node) {
	index := 0
	for c := source.FirstChild; c != nil; c = c.NextSibling {
		switch c.Type {
		case html.TextNode:
			parent.Children = append(parent.Children, &Node{Text: c.Data, Parent: parent, Style: parent.Style, Hidden: parent.Hidden})
		case html.ElementNode:
			n := &Node{Tag: c.Data, Parent: parent, index: index, Own: ownStyles(c.Data, c.Attr)}
			index++
			var m mark
			for _, a := range c.Attr {
				switch a.Key {
				case markKey:
					if i, err := strconv.Atoi(a.Val); err == nil && i >= 0 && i < len(b.marks) {
						m, n.place = b.marks[i], i+1
					}
				case "alt":
					n.Alt, n.HasAlt = tidy(a.Val), true
				}
			}
			n.number = m.number
			n.Link, n.Source, n.class = strings.TrimSpace(m.href), strings.TrimSpace(m.src), m.class
			n.Hidden = parent.Hidden || m.hidden || n.Own["display"] == "none" || b.rules.match(n.Tag, n.class).hidden && n.Own["display"] == ""
			b.style(n, parent.Style, m)
			b.children(n, c)
			parent.Children = append(parent.Children, n)
		}
	}
}

var (
	pixels     = regexp.MustCompile(`^(\d*\.?\d+)(px|pt|em|rem|%)?$`)
	shorthand  = regexp.MustCompile(`(?:^|\s)(\d*\.?\d+(?:px|pt|em|rem|%))`)
	headings   = map[string]float64{"h1": 2, "h2": 1.5, "h3": 1.17, "h4": 1, "h5": .83, "h6": .67}
	fontSizes  = map[string]float64{"1": 10, "2": 13, "3": 16, "4": 18, "5": 24, "6": 32, "7": 48, "+1": 18, "-1": 13, "+2": 24, "-2": 10}
	sizeNames  = map[string]float64{"xx-small": 9, "x-small": 10, "small": 13, "medium": 16, "large": 18, "x-large": 24, "xx-large": 32}
	attributed = map[string]string{"bgcolor": "background-color", "align": "text-align", "valign": "vertical-align", "width": "width", "height": "height", "border": "border-width", "cellpadding": "cellpadding", "cellspacing": "cellspacing"}
)

// ownStyles puts a style attribute over the older attributes it replaces.
func ownStyles(tag string, attrs []html.Attribute) map[string]string {
	var own map[string]string
	set := func(key, value string) {
		if own == nil {
			own = map[string]string{}
		}
		own[key] = strings.Join(strings.Fields(strings.ToLower(value)), " ")
	}
	for _, a := range attrs {
		if key := attributed[a.Key]; key != "" && a.Val != "" {
			set(key, a.Val)
		} else if tag == "font" && (a.Key == "color" || a.Key == "size") || tag == "body" && a.Key == "text" {
			set(map[string]string{"color": "color", "size": "font", "text": "color"}[a.Key], a.Val)
		}
	}
	for _, a := range attrs {
		if a.Key != "style" {
			continue
		}
		for decl := range strings.SplitSeq(a.Val, ";") {
			key, value, ok := strings.Cut(decl, ":")
			if key = strings.ToLower(strings.TrimSpace(key)); !ok || !properties[key] {
				continue
			}
			value = strings.TrimSpace(important.ReplaceAllString(value, ""))
			if key == "background" {
				if _, plain := parseColor(value); !plain {
					value, plain = firstColor(value)
					if !plain {
						continue
					}
				}
				key = "background-color"
			}
			set(key, value)
		}
	}
	return own
}

func firstColor(value string) (string, bool) {
	for _, word := range strings.Fields(value) {
		if _, ok := parseColor(word); ok {
			return word, true
		}
	}
	return "", false
}

func attrColor(value string) (Color, bool) {
	if c, ok := parseColor(value); ok {
		return c, true
	}
	if len(value) == 6 {
		return parseHex(value)
	}
	return Color{}, false
}

func length(value string, parent float64) (float64, bool) {
	m := pixels.FindStringSubmatch(value)
	if m == nil {
		return 0, false
	}
	n, err := strconv.ParseFloat(m[1], 64)
	if err != nil {
		return 0, false
	}
	switch m[2] {
	case "pt":
		n *= 4. / 3
	case "em":
		n *= parent
	case "rem":
		n *= 16
	case "%":
		n *= parent / 100
	}
	return n, true
}

// style resolves inheritance the way a browser would for these few properties.
func (b *builder) style(n *Node, s Style, m mark) {
	ruled := b.rules.match(n.Tag, n.class)
	parent := s.Size
	switch n.Tag {
	case "b", "strong", "th", "h1", "h2", "h3", "h4", "h5", "h6":
		s.Bold = true
		if scale := headings[n.Tag]; scale > 0 {
			s.Size *= scale
		}
	case "small":
		s.Size /= 1.2
	case "big":
		s.Size *= 1.2
	case "a":
		s.link = n.Link != ""
	}
	if size, ok := n.fontSize(parent); ok {
		s.Size = max(size, .01)
	} else if m.size || ruled.size || n.Own["font-size"] != "" {
		s.Size = 0
	}
	switch weight := n.Own["font-weight"] + " " + n.Own["font"]; {
	case strings.Contains(weight, "bold"), strings.Contains(weight, "700"), strings.Contains(weight, "800"), strings.Contains(weight, "900"):
		s.Bold = true
	case strings.Contains(weight, "normal"), strings.Contains(weight, "400"), strings.Contains(weight, "300"):
		s.Bold = false
	}
	if value := n.Own["color"]; value != "" && value != "inherit" && !m.color {
		s.Color, s.link = Color{}, false
		if c, ok := attrColor(value); ok {
			s.Color = c
		}
	} else if value != "inherit" && (m.color || ruled.color) {
		s.Color, s.link = Color{}, false
	}
	value := n.Own["background-color"]
	c, ok := attrColor(value)
	switch {
	case m.picture || ruled.picture && value == "":
		s.Background = Color{Picture: true}
	case value != "" && ok:
		s.Background = c.over(s.Background)
	case value != "" && value != "inherit" && value != "none", m.background, ruled.background:
		s.Background = Color{}
	}
	n.Style = s
}

func (n *Node) fontSize(parent float64) (float64, bool) {
	if value := n.Own["font-size"]; value != "" {
		if size := sizeNames[value]; size > 0 {
			return size, true
		}
		if value == "smaller" {
			return parent / 1.2, true
		}
		if value == "larger" {
			return parent * 1.2, true
		}
		return length(value, parent)
	}
	if value := n.Own["font"]; value != "" {
		if n.Tag == "font" && fontSizes[value] > 0 {
			return fontSizes[value], true
		}
		if m := shorthand.FindStringSubmatch(value); m != nil {
			return length(m[1], parent)
		}
	}
	return 0, false
}

// Open reads a captured message again to compare or inspect its design. It
// works for captures from before Mailcatcher recorded any of this.
func Open(m *model.Message) *Document {
	raw := m.SourceBytes
	if len(raw) == 0 {
		raw = []byte(m.Source)
	}
	if len(raw) == 0 {
		p := parser{msg: &model.Message{}, htmlBody: m.HTML}
		p.htmlPreview(map[string]bool{})
		return p.document()
	}
	return read(raw, m.MailFrom, m.RcptTo, nil, false).document()
}

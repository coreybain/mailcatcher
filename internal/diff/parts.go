package diff

import (
	"hash/fnv"
	"slices"
	"strings"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

type kind int

const (
	text kind = iota
	link      // a link or button on its own
	picture
	row // a table row that reads as one line
)

// part is one thing a reader would point at. Parts keep their order and leave
// out wrappers, so a new layout table doesn't make everything look new.
type part struct {
	kind  kind
	node  *capture.Node // nil in a plain-text email
	style *capture.Node // the element whose style the words have
	text  string
	lines []string
	links []*capture.Node
	cells []*part // for a row
	key   string  // picture identity
	mask  string  // text without values
	words []uint32
	order int
}

func (p *part) path() string { return p.node.Path() }

type email struct {
	message *model.Message
	doc     *capture.Document
	mask    *capture.Mask
	parts   []*part
}

const maxParts = 4000

func open(m *model.Message) *email {
	// An older capture has no preheader or action until it is read again.
	if m.Layout == "" && len(m.Source)+len(m.SourceBytes) > 0 {
		fresh, copied := capture.Preview(m, nil), *m
		copied.Preheader, copied.Action = fresh.Preheader, fresh.Action
		m = &copied
	}
	e := &email{message: m, doc: capture.Open(m), mask: capture.NewMask(m)}
	if e.doc != nil {
		holds := map[*capture.Node]bool{}
		holdsBlock(e.doc.Body, holds)
		e.parts = e.split(e.doc.Body, holds)
	} else if m.HTML == "" {
		for line := range strings.Lines(m.Text) {
			if line = strings.Join(strings.Fields(line), " "); line != "" {
				e.parts = append(e.parts, &part{text: line, lines: []string{line}})
			}
		}
	}
	e.parts = e.parts[:min(len(e.parts), maxParts)]
	for i, p := range e.parts {
		p.order = i
		p.mask = e.mask.Text(p.text)
		p.words = wordSet(p.text)
	}
	return e
}

func holdsBlock(n *capture.Node, holds map[*capture.Node]bool) bool {
	found := false
	for _, c := range n.Children {
		if holdsBlock(c, holds) || c.Tag != "" && c.Block() {
			found = true
		}
	}
	if found {
		holds[n] = true
	}
	return found
}

func (e *email) split(n *capture.Node, holds map[*capture.Node]bool) (parts []*part) {
	if n.Hidden {
		return nil
	}
	if n.Tag == "tr" {
		return e.splitRow(n, holds)
	}
	var run []*capture.Node
	flush := func() {
		parts = append(parts, e.inline(n, run)...)
		run = nil
	}
	for _, c := range n.Children {
		switch {
		case c.Tag != "" && holds[c]:
			flush()
			parts = append(parts, e.split(c, holds)...)
		case c.Tag != "" && c.Block() && (c.Tag == "img" || c.Tag == "a"):
			// Emails set display:block on pictures and buttons. Each is still
			// one thing, on a line of its own.
			flush()
			parts = append(parts, e.inline(n, []*capture.Node{c})...)
		case c.Tag != "" && c.Block():
			flush()
			parts = append(parts, e.split(c, holds)...)
		default:
			run = append(run, c)
		}
	}
	flush()
	return parts
}

// splitRow keeps a row together when it reads as a label with its values. Rows
// that only place things side by side are taken apart.
func (e *email) splitRow(n *capture.Node, holds map[*capture.Node]bool) (parts []*part) {
	var cells []*part
	simple, valued := true, false
	for _, c := range n.Children {
		if c.Tag == "" || c.Hidden {
			continue
		}
		inside := e.split(c, holds)
		parts = append(parts, inside...)
		switch {
		case len(inside) == 0:
			cells = append(cells, &part{node: c, style: c})
		case len(inside) == 1 && inside[0].kind == text && len(inside[0].lines) == 1:
			valued = valued || len(cells) > 0 && e.mask.Text(inside[0].text) == "#"
			cells = append(cells, inside[0])
		default:
			simple = false
		}
	}
	if !simple || !valued || len(parts) < 2 {
		return parts
	}
	r := &part{kind: row, node: n, style: parts[0].style, cells: cells}
	for _, c := range parts {
		r.lines = append(r.lines, c.text)
		r.links = append(r.links, c.links...)
	}
	r.text = strings.Join(r.lines, " ")
	return []*part{r}
}

// inline turns a run of words, links and pictures into parts.
func (e *email) inline(parent *capture.Node, run []*capture.Node) (parts []*part) {
	var line strings.Builder
	words := &part{node: parent, style: parent}
	flush := func() {
		if s := clean(line.String()); s != "" {
			words.lines = append(words.lines, s)
		}
		line.Reset()
	}
	around := parent
	for around != nil && (around.Tag != "a" || around.Link == "") {
		around = around.Parent
	}
	var visit func(*capture.Node) bool
	visit = func(n *capture.Node) bool {
		switch {
		case n.Hidden:
			return false
		case n.Tag == "":
			line.WriteString(n.Text)
		case n.Tag == "br":
			flush()
		case n.Tag == "img":
			if n.Own["width"] != "1" && n.Own["height"] != "1" && n.Own["width"] != "1px" && n.Own["height"] != "1px" {
				shown := &part{kind: picture, node: n, style: n, text: n.Alt, key: capture.Picture(n, e.message.Attachments)}
				for a := n.Parent; a != nil; a = a.Parent {
					if a.Tag == "a" && a.Link != "" {
						shown.links = []*capture.Node{a}
						break
					}
				}
				parts = append(parts, shown)
			}
		case n.Tag == "a" && n.Link != "" && n.Words() != "":
			words.links = append(words.links, n)
		}
		return true
	}
	for _, n := range run {
		n.Walk(visit)
	}
	flush()
	if len(words.lines) == 0 {
		return parts
	}
	words.text = strings.Join(words.lines, " ")
	words.style = covering(run, parent)
	if len(run) < len(parent.Children) {
		words.node = words.style
	}
	if around != nil && around.Words() == words.text {
		words.links = []*capture.Node{around}
	}
	if len(words.links) == 1 && words.links[0].Words() == words.text {
		words.kind, words.node, words.style = link, words.links[0], covering(words.links[0].Children, words.links[0])
	}
	return append(parts, words)
}

// covering finds the innermost element that holds all the words.
func covering(run []*capture.Node, parent *capture.Node) *capture.Node {
	var only *capture.Node
	for _, n := range run {
		if n.Tag == "" && clean(n.Text) == "" || n.Tag == "br" || n.Tag == "img" || n.Hidden {
			continue
		}
		if only != nil || n.Tag == "" {
			return parent
		}
		only = n
	}
	if only == nil {
		return parent
	}
	return covering(only.Children, only)
}

func clean(s string) string { return capture.Tidy(s) }

const maxWords = 48

// wordSet is a small sorted sample, enough to tell whether two texts are
// versions of each other.
func wordSet(s string) []uint32 {
	var set []uint32
	for word := range strings.FieldsFuncSeq(strings.ToLower(s), func(r rune) bool { return strings.ContainsRune(" .,;:!?()\"“”", r) }) {
		h := fnv.New32a()
		h.Write([]byte(word))
		set = append(set, h.Sum32())
	}
	slices.Sort(set)
	set = slices.Compact(set)
	return set[:min(len(set), maxWords)]
}

func overlap(a, b []uint32) int {
	if len(a)+len(b) == 0 {
		return 0
	}
	same := 0
	for i, j := 0, 0; i < len(a) && j < len(b); {
		switch {
		case a[i] == b[j]:
			same, i, j = same+1, i+1, j+1
		case a[i] < b[j]:
			i++
		default:
			j++
		}
	}
	return 200 * same / (len(a) + len(b))
}

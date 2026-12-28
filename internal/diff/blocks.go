package diff

import (
	"fmt"
	"regexp"
	"slices"
	"strings"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

type cluster struct {
	parts []*part
	node  *capture.Node
}

// blocks describes what was added or removed. Parts that arrived together in
// one box are one section.
func (c *comparison) blocks(op string, e *email, parts []*part) {
	if len(parts) == 0 {
		return
	}
	total, new := map[*capture.Node]int{}, map[*capture.Node]int{}
	count := func(list []*part, in map[*capture.Node]int) {
		for _, p := range list {
			for n := p.node; n != nil; n = n.Parent {
				in[n]++
			}
		}
	}
	count(e.parts, total)
	count(parts, new)
	var found []*cluster
	for _, p := range parts {
		top := p.node
		for n := p.node; n != nil && n.Parent != nil && total[n] == new[n]; n = n.Parent {
			// A wrapper around a single part adds nothing to point at.
			if new[n] > 1 {
				top = n
			}
		}
		if last := len(found) - 1; last >= 0 {
			g := found[last]
			before := g.parts[len(g.parts)-1]
			beside := top != nil && g.node != nil && top.Parent == g.node.Parent && before.order+1 == p.order && before.kind != row && p.kind != row
			if top != nil && g.node == top || beside {
				g.parts = append(g.parts, p)
				continue
			}
		}
		found = append(found, &cluster{[]*part{p}, top})
	}
	var items []*part
	for _, g := range found {
		if !slices.ContainsFunc(g.parts, func(p *part) bool { return p.kind != row || !p.node.Item() }) {
			items = append(items, g.parts...)
			continue
		}
		c.block(op, e, g)
	}
	if len(items) > 0 {
		c.items(op, items)
	}
}

func (c *comparison) place(op string, change model.Change, p *part, node *capture.Node) {
	c.now = p.order
	change.Op, change.ID, change.Label = op, op+":"+change.ID, capital(op)
	at := &part{node: node}
	if op == "added" {
		c.add(change, nil, at)
	} else {
		c.add(change, at, nil)
	}
}

func rowText(p *part) string {
	first, last := "", ""
	for _, cell := range p.cells {
		if cell.text == "" {
			continue
		}
		if first == "" {
			first = cell.text
		} else {
			last = cell.text
		}
	}
	if last == "" {
		return clip(first, 80)
	}
	return clip(strings.TrimRight(first, " :"), 60) + ", " + clip(last, 30)
}

// items joins added products into one change. Which ones an email has depends
// on the customer, so one ignored value has to cover them all.
func (c *comparison) items(op string, rows []*part) {
	change := model.Change{ID: "line-items", Kinds: []string{"content"}, Title: rowText(rows[0]), Name: "Line items"}
	if len(rows) > 1 {
		change.Title = fmt.Sprintf("%d line items %s", len(rows), op)
		var names []string
		for _, r := range rows[:min(len(rows), 5)] {
			names = append(names, rowText(r))
		}
		change.Detail = strings.Join(names, ". ") + "."
	}
	c.place(op, change, rows[0], rows[0].node)
}

var contact = regexp.MustCompile(`[\pL\d._%+-]+@[\pL\d-]+\.[\pL\d.-]+|\+?\d[\d ()-]{7,}\d`)

func (c *comparison) block(op string, e *email, g *cluster) {
	first := g.parts[0]
	var words, lines []string
	kinds := []string{"content"}
	title := ""
	for _, p := range g.parts {
		if p.kind == picture {
			kinds = append(kinds, "images")
			continue
		}
		words = append(words, p.text)
		lines = append(lines, p.lines...)
		if title == "" && heading(p) {
			title = p.text
		}
	}
	slices.Sort(kinds)
	kinds = slices.Compact(kinds)
	all := strings.Join(words, " ")
	id := slug(firstWords(e.mask.Text(all)))
	if len(g.parts) == 1 {
		switch {
		case first.kind == picture && isLogo(first):
			c.place(op, model.Change{ID: "logo", Kinds: []string{"images"}, Title: "Company logo " + op, Name: "Logo"}, first, g.node)
			return
		case first.kind == picture:
			change := model.Change{ID: "picture", Kinds: []string{"images"}, Title: "Picture " + op, Name: "Picture"}
			if first.text != "" {
				change.Detail = "“" + clip(first.text, 80) + "”"
			}
			c.place(op, change, first, g.node)
			return
		case first.kind == row:
			name := clip(strings.TrimRight(first.cells[0].text, " :"), 40)
			c.place(op, model.Change{ID: "row:" + slug(e.mask.Text(name)), Kinds: kinds, Title: rowText(first), Name: or(name, "Table row")}, first, g.node)
			return
		case first.kind == link:
			noun := "Link "
			if first.links[0].Button() {
				noun = "Button "
			}
			c.place(op, model.Change{ID: "button:" + id, Kinds: kinds, Title: noun + quoted(first) + " " + op, Name: noun + quoted(first)}, first, g.node)
			return
		}
	}
	if len(lines) <= 6 && len(all) < 300 && contact.MatchString(all) {
		c.place(op, model.Change{ID: "contact-details", Kinds: append(kinds, "spacing"), Title: "Contact details " + op, Name: "Contact details"}, first, g.node)
		return
	}
	if len(g.parts) == 1 {
		noun := ""
		if heading(first) {
			noun = "Heading "
		}
		c.place(op, model.Change{ID: "text:" + id, Kinds: kinds, Title: noun + quoted(first) + " " + op, Name: quoted(first)}, first, g.node)
		return
	}
	change := model.Change{ID: "section:" + id, Kinds: append(kinds, "spacing"), Title: "Section " + op, Detail: "“" + clip(all, 120) + "”", Name: "Section"}
	if title != "" {
		change.Title, change.Name = "“"+clip(title, 50)+"” section "+op, "“"+clip(title, 40)+"” section"
	}
	c.place(op, change, first, g.node)
}

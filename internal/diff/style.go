package diff

import (
	"fmt"
	"math"
	"strconv"
	"strings"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

// colorName is the plain word for a colour.
func colorName(c capture.Color) string {
	h, s, l := c.HSL()
	switch {
	case l < .08:
		return "black"
	case l > .99:
		return "white"
	case s < .16 || l < .16 && s < .35 || l > .93 && s < .5:
		switch {
		case l < .35:
			return "dark grey"
		case l > .75:
			return "light grey"
		}
		return "grey"
	}
	name := "red"
	for _, hue := range []struct {
		upTo float64
		name string
	}{{12, "red"}, {42, "orange"}, {68, "yellow"}, {165, "green"}, {195, "teal"}, {255, "blue"}, {290, "purple"}, {340, "pink"}, {361, "red"}} {
		if h < hue.upTo {
			name = hue.name
			break
		}
	}
	if name == "orange" && l < .35 {
		name = "brown"
	}
	switch {
	case l < .28:
		return "dark " + name
	case l > .8:
		return "light " + name
	}
	return name
}

func recolored(a, b capture.Color) string {
	from, to := colorName(a), colorName(b)
	if from != to {
		return to
	}
	_, _, was := a.HSL()
	_, _, is := b.HSL()
	switch {
	case is-was > .02:
		return "a lighter " + strings.TrimPrefix(to, "light ")
	case was-is > .02:
		return "a darker " + strings.TrimPrefix(to, "dark ")
	}
	return "a different " + to
}

func differ(a, b capture.Color) bool {
	return a.Known && b.Known && a.Hex() != b.Hex()
}

// box reads the four sides of padding or margin, in pixels from the top.
func box(own map[string]string, key string) (side [4]float64) {
	number := func(s string) float64 {
		n, _ := strconv.ParseFloat(strings.TrimRight(s, "pxemrt%"), 64)
		return n
	}
	switch v := strings.Fields(own[key]); len(v) {
	case 1:
		side = [4]float64{number(v[0]), number(v[0]), number(v[0]), number(v[0])}
	case 2:
		side = [4]float64{number(v[0]), number(v[1]), number(v[0]), number(v[1])}
	case 3:
		side = [4]float64{number(v[0]), number(v[1]), number(v[2]), number(v[1])}
	case 4:
		side = [4]float64{number(v[0]), number(v[1]), number(v[2]), number(v[3])}
	}
	for i, name := range []string{"top", "right", "bottom", "left"} {
		if v := own[key+"-"+name]; v != "" {
			side[i] = number(v)
		}
	}
	return side
}

func boxText(s [4]float64) string {
	if s[0] == s[2] && s[1] == s[3] {
		return fmt.Sprintf("%g by %g px", s[0], s[1])
	}
	return fmt.Sprintf("%g, %g, %g, %g px", s[0], s[1], s[2], s[3])
}

// shift is the largest change on any side.
func shift(a, b [4]float64) (most float64) {
	for i := range a {
		most = max(most, math.Abs(a[i]-b[i]))
	}
	return most
}

// frame is the coloured cell some buttons are drawn with, or the link itself.
func frame(n *capture.Node) *capture.Node {
	if cell := n.Parent; n.Own["background-color"] == "" && cell != nil && cell.Tag == "td" && cell.Own["background-color"] != "" && n.Button() {
		return cell
	}
	return n
}

type delta struct {
	color, spacing []string // words such as "orange" and "more padding"
	was            []string // the old and new values
	kinds          []string
}

func (d *delta) empty() bool { return len(d.color)+len(d.spacing) == 0 }

func (d *delta) note(name, a, b string) {
	d.was = append(d.was, fmt.Sprintf("%s %s to %s.", name, or(a, "none"), or(b, "none")))
}

func (d *delta) result() (kinds []string, label string) {
	switch {
	case len(d.color) > 0 && len(d.spacing) > 0:
		return []string{"colour", "spacing"}, "Colour and spacing"
	case len(d.color) > 0:
		return []string{"colour"}, "New colour"
	}
	return []string{"spacing"}, "New spacing"
}

func sizes(d *delta, a, b *capture.Node) {
	if was, is := a.Style.Size, b.Style.Size; was > 0 && is > 0 && math.Abs(was-is) >= .5 {
		word := "larger text"
		if is < was {
			word = "smaller text"
		}
		d.spacing = append(d.spacing, word)
		d.note("Text", strconv.FormatFloat(math.Round(was*10)/10, 'f', -1, 64)+" px", strconv.FormatFloat(math.Round(is*10)/10, 'f', -1, 64)+" px")
	}
}

func padding(d *delta, a, b *capture.Node, least float64) {
	x, y := box(a.Own, "padding"), box(b.Own, "padding")
	if x == y || shift(x, y) < least {
		return
	}
	more, less := false, false
	for i := range x {
		more, less = more || y[i] > x[i], less || y[i] < x[i]
	}
	word := "more padding"
	if less {
		word = "less padding"
	}
	if more && less {
		word = "different padding"
	}
	d.spacing = append(d.spacing, word)
	d.note("Padding", boxText(x), boxText(y))
}

func list(words []string) string {
	switch len(words) {
	case 0:
		return ""
	case 1:
		return words[0]
	}
	return strings.Join(words[:len(words)-1], ", ") + " and " + words[len(words)-1]
}

func (c *comparison) buttonStyle(p pair, id string) {
	a, b := p.a.links[0], p.b.links[0]
	var d delta
	colors := ""
	if x, y := p.a.style.Style.Background, p.b.style.Style.Background; differ(x, y) {
		colors = recolored(x, y)
		d.color = append(d.color, colors)
		d.note("Background", x.Hex(), y.Hex())
	}
	var with []string
	if x, y := p.a.style.Style.Color, p.b.style.Style.Color; differ(x, y) {
		word := recolored(x, y) + " text"
		d.color = append(d.color, word)
		with = append(with, word)
		d.note("Text", x.Hex(), y.Hex())
	}
	padding(&d, frame(a), frame(b), 0)
	sizes(&d, p.a.style, p.b.style)
	if x, y := frame(a).Own["border-radius"], frame(b).Own["border-radius"]; x != y {
		d.spacing = append(d.spacing, "different corners")
		d.note("Corners", x, y)
	}
	if d.empty() {
		return
	}
	noun := "Button"
	if !b.Button() {
		noun = "Link"
	}
	with = append(with, d.spacing...)
	title := noun + " has " + list(with)
	if colors != "" {
		title = noun + " is " + colors
		if len(with) > 0 {
			title += ", with " + list(with)
		}
	}
	kinds, label := d.result()
	if len(d.color) > 0 && len(d.spacing) == 1 && strings.HasSuffix(d.spacing[0], "padding") {
		label = "Colour and padding"
	}
	c.add(model.Change{ID: id, Op: "changed", Kinds: kinds, Title: title, Detail: strings.Join(d.was, " "), Label: label, Name: noun + " style"}, p.a, p.b)
}

func (c *comparison) textStyle(p pair, noun string) {
	a, b := p.a.style, p.b.style
	if a == nil || b == nil {
		return
	}
	var d delta
	var is []string
	if differ(a.Style.Color, b.Style.Color) {
		is = append(is, recolored(a.Style.Color, b.Style.Color))
		d.color = is
		d.note("Text", a.Style.Color.Hex(), b.Style.Color.Hex())
	}
	sizes(&d, a, b)
	if len(d.spacing) > 0 {
		is = append(is, strings.TrimSuffix(d.spacing[0], " text"))
	}
	if a.Style.Bold != b.Style.Bold {
		word := "bold"
		if !b.Style.Bold {
			word = "no longer bold"
		}
		is = append(is, word)
		d.spacing = append(d.spacing, word)
	}
	if len(is) == 0 {
		return
	}
	kinds, label := d.result()
	c.add(model.Change{ID: "style:" + slug(noun), Op: "changed", Kinds: kinds, Title: noun + " is " + list(is), Detail: strings.Join(d.was, " "), Label: label, Name: noun + " style"}, p.a, p.b)
}

// containers compares the boxes around two matched parts, from the inside out.
func (c *comparison) containers(p pair) {
	a, b := p.a.node, p.b.node
	if a == nil || b == nil {
		return
	}
	switch p.a.kind {
	case link:
		a, b = frame(a).Parent, frame(b).Parent
	case picture:
		a, b = a.Parent, b.Parent
	}
	for ; a != nil && b != nil && a.Tag == b.Tag; a, b = a.Parent, b.Parent {
		if c.boxed[b] || c.boxed[a] {
			return
		}
		c.boxed[a], c.boxed[b] = true, true
		c.container(a, b)
	}
}

// smallest is the least movement worth mentioning in a box that isn't a button.
const smallest = 4

func elements(n *capture.Node) (count int) {
	if n != nil {
		for _, c := range n.Children {
			if c.Tag != "" {
				count++
			}
		}
	}
	return count
}

func (c *comparison) container(a, b *capture.Node) {
	noun := "Section"
	if b.Tag == "body" {
		noun = "Page"
	}
	at := func(n *capture.Node) *part { return &part{node: n} }
	background := func(n *capture.Node) string { return n.Own["background-color"] }
	if x, y := a.Style.Background, b.Style.Background; background(a) != background(b) && differ(x, y) {
		c.add(model.Change{ID: "style:" + slug(noun) + "-background", Op: "changed", Kinds: []string{"colour"}, Title: noun + " background is " + recolored(x, y),
			Detail: fmt.Sprintf("Background %s to %s.", x.Hex(), y.Hex()), Label: "New colour", Name: noun + " background"}, at(a), at(b))
	}
	var d delta
	// A gap beside something new belongs to that change, not to this box.
	least := float64(smallest)
	if elements(a.Parent) != elements(b.Parent) {
		least = 24
	}
	padding(&d, a, b, least)
	for _, side := range []struct{ key, more, less string }{{"width", "wider", "narrower"}, {"max-width", "wider", "narrower"}, {"height", "taller", "shorter"}} {
		x, y := a.Own[side.key], b.Own[side.key]
		was, errA := strconv.ParseFloat(strings.TrimSuffix(x, "px"), 64)
		is, errB := strconv.ParseFloat(strings.TrimSuffix(y, "px"), 64)
		if errA != nil || errB != nil || math.Abs(was-is) < least {
			continue
		}
		word := side.more
		if is < was {
			word = side.less
		}
		c.add(model.Change{ID: "style:" + slug(noun) + "-" + side.key, Op: "changed", Kinds: []string{"spacing"}, Title: noun + " is " + word,
			Detail: fmt.Sprintf("%s %g px to %g px.", capital(side.key), was, is), Label: capital(word), Name: noun + " " + strings.TrimPrefix(side.key, "max-")}, at(a), at(b))
	}
	if x, y := box(a.Own, "margin"), box(b.Own, "margin"); shift(x, y) >= least {
		d.spacing = append(d.spacing, "different margins")
		d.note("Margins", boxText(x), boxText(y))
	}
	for _, key := range []string{"border", "border-top", "border-bottom", "border-color", "border-width", "border-radius", "text-align"} {
		if x, y := a.Own[key], b.Own[key]; x != y {
			word := map[string]string{"border-radius": "different corners", "text-align": "different alignment"}[key]
			d.spacing = append(d.spacing, or(word, "a different border"))
			d.note(capital(strings.ReplaceAll(key, "-", " ")), x, y)
			break
		}
	}
	if len(d.spacing) > 0 {
		c.add(model.Change{ID: "style:" + slug(noun), Op: "changed", Kinds: []string{"spacing"}, Title: noun + " has " + list(d.spacing),
			Detail: strings.Join(d.was, " "), Label: "New spacing", Name: noun + " spacing"}, at(a), at(b))
	}
}

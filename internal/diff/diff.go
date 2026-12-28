// Package diff says in plain words how one captured email differs from another.
// It compares what a reader sees, not the markup.
package diff

import (
	"bytes"
	"cmp"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

const maxChanges = 60

// PlainTextRemoved is the ID of the change a caller may describe with a version.
const PlainTextRemoved = "plain-text"

type entry struct {
	model.Change
	order, count int
}

type comparison struct {
	before, after *email
	found         []*entry
	ids           map[string][]*entry
	boxed         map[*capture.Node]bool
	title         *part
	buttons       map[*part]int
	now           int // where in the email the current part is
}

// Compare lists the changes from one capture to a newer one. Removed comes
// first, then changed, added and size.
func Compare(before, after *model.Message) []model.Change {
	c := &comparison{before: open(before), after: open(after), ids: map[string][]*entry{}, boxed: map[*capture.Node]bool{}, buttons: map[*part]int{}}
	for _, p := range c.after.parts {
		if c.title == nil && p.kind == text && p.node != nil && (heading(p) || p.style.Style.Size >= 22) {
			c.title = p
		}
		if p.kind == link && p.links[0].Button() {
			c.buttons[p] = len(c.buttons) + 1
		}
	}
	c.envelope()
	c.body()
	c.attachments()
	c.size()
	return c.result()
}

func (c *comparison) add(change model.Change, a, b *part) {
	if a != nil {
		change.BeforePath = a.path()
	}
	if b != nil {
		change.Path = b.path()
	}
	if change.Kinds == nil {
		change.Kinds = []string{}
	}
	id := change.ID
	for _, e := range c.ids[id] {
		if e.Title == change.Title && e.Before == change.Before && e.After == change.After && e.Detail == change.Detail {
			e.count++
			return
		}
	}
	if n := len(c.ids[id]); n > 0 {
		change.ID = id + ":" + strconv.Itoa(n+1)
	}
	e := &entry{change, c.now, 1}
	c.ids[id] = append(c.ids[id], e)
	c.found = append(c.found, e)
}

func (c *comparison) result() []model.Change {
	rank := func(e *entry) int {
		if e.ID == "size" {
			return 3
		}
		return map[string]int{"removed": 0, "changed": 1, "added": 2}[e.Op]
	}
	slices.SortStableFunc(c.found, func(a, b *entry) int {
		return cmp.Or(cmp.Compare(rank(a), rank(b)), cmp.Compare(a.order, b.order))
	})
	out := make([]model.Change, 0, min(len(c.found), maxChanges))
	for _, e := range c.found {
		if e.count > 1 {
			e.Detail = strings.TrimSpace(fmt.Sprintf("%s In %d places.", e.Detail, e.count))
		}
		out = append(out, e.Change)
	}
	if over := len(out) - maxChanges; over > 0 {
		// Say so instead of dropping the rest without a word.
		tail := out[len(out)-1:]
		keep := maxChanges - 1
		if tail[0].ID == "size" {
			keep--
		} else {
			tail = nil
		}
		more := model.Change{ID: "more", Op: "changed", Kinds: []string{}, Title: fmt.Sprintf("%d more changes", len(c.found)-keep-len(tail)), Name: "Other changes"}
		out = append(append(out[:keep:keep], more), tail...)
	}
	return out
}

// envelope compares what sits outside the body.
func (c *comparison) envelope() {
	a, b := c.before.message, c.after.message
	c.now = -5
	hadText, hasText := strings.TrimSpace(a.Text) != "", strings.TrimSpace(b.Text) != ""
	switch {
	case hadText && !hasText:
		c.add(model.Change{ID: PlainTextRemoved, Op: "removed", Title: "Plain-text version removed", Detail: "The earlier email had one. Text-only mail apps will show nothing.", Name: "Plain-text version"}, nil, nil)
	case !hadText && hasText:
		c.add(model.Change{ID: "plain-text:added", Op: "added", Title: "Plain-text version added", Name: "Plain-text version"}, nil, nil)
	}
	c.now++
	if (a.HTML == "") != (b.HTML == "") {
		change := model.Change{ID: "html", Op: "added", Title: "HTML version added", Name: "HTML version"}
		if b.HTML == "" {
			change.Op, change.Title = "removed", "HTML version removed"
		}
		c.add(change, nil, nil)
	}
	c.now++
	if x, y := clean(a.Subject), clean(b.Subject); x != y {
		c.add(model.Change{ID: "text:subject", Op: "changed", Kinds: []string{"content"}, Title: "Subject is", Before: clip(x, 120), After: clip(y, 120), Label: "New subject", Name: "Subject"}, nil, nil)
	}
	c.now++
	x, y := preheader(a), preheader(b)
	switch {
	case x == y:
	case x == "":
		c.add(model.Change{ID: "preheader:added", Op: "added", Kinds: []string{"content"}, Title: "Inbox preview text added", Detail: "“" + clip(y, 120) + "”", Name: "Inbox preview text"}, nil, nil)
	case y == "":
		c.add(model.Change{ID: "preheader:removed", Op: "removed", Kinds: []string{"content"}, Title: "Inbox preview text removed", Detail: "It said “" + clip(x, 120) + "”", Name: "Inbox preview text"}, nil, nil)
	default:
		c.add(model.Change{ID: "text:preheader", Op: "changed", Kinds: []string{"content"}, Title: "Inbox preview text is", Before: clip(x, 120), After: clip(y, 120), Name: "Inbox preview text"}, nil, nil)
	}
}

// preheader is only the text an email sets on purpose. Its first words are part
// of the body anyway.
func preheader(m *model.Message) string {
	if m.Preheader == nil || !m.Preheader.Explicit {
		return ""
	}
	return m.Preheader.Text
}

func (c *comparison) body() {
	a, b := c.before, c.after
	if (a.message.HTML == "") != (b.message.HTML == "") {
		return
	}
	pairs := align(a.parts, b.parts)
	gone, came := leftOver(a.parts, pairs, func(p pair) *part { return p.a }), leftOver(b.parts, pairs, func(p pair) *part { return p.b })
	pairs, gone, came = c.moved(pairs, gone, came)
	for _, p := range pairs {
		c.now = p.b.order
		c.compare(p)
	}
	for _, p := range pairs {
		c.now = p.b.order
		c.containers(p)
	}
	c.blocks("removed", a, gone)
	c.blocks("added", b, came)
	c.now = maxParts
	if a.doc != nil && b.doc != nil && a.doc.Sheet != b.doc.Sheet {
		c.add(model.Change{ID: "style:sheet", Op: "changed", Kinds: []string{"colour", "spacing"}, Title: "Style block changed", Detail: "The preview leaves out style blocks, so check this one in a mail app.", Name: "Style block"}, nil, nil)
	}
	if len(c.found) == 0 && a.doc != nil && b.message.Text != "" && c.before.mask.Text(clean(a.message.Text)) != c.after.mask.Text(clean(b.message.Text)) {
		c.add(model.Change{ID: "text:plain-text", Op: "changed", Kinds: []string{"content"}, Title: "Plain-text version says something else", Detail: "The HTML version is the same.", Name: "Plain-text wording"}, nil, nil)
	}
}

func leftOver(all []*part, pairs []pair, side func(pair) *part) (out []*part) {
	used := make(map[*part]bool, len(pairs))
	for _, p := range pairs {
		used[side(p)] = true
	}
	for _, p := range all {
		if !used[p] {
			out = append(out, p)
		}
	}
	return out
}

// moved finds a part that is the same but somewhere else.
func (c *comparison) moved(pairs []pair, gone, came []*part) ([]pair, []*part, []*part) {
	key := func(p *part) string { return fmt.Sprint(p.kind, p.key, "\n", p.text) }
	from := map[string]*part{}
	for _, p := range gone {
		if p.kind != row && p.text+p.key != "" {
			from[key(p)] = p
		}
	}
	var moves []pair
	for _, p := range came {
		if old := from[key(p)]; old != nil {
			moves = append(moves, pair{old, p})
			delete(from, key(p))
		}
	}
	if len(moves) == 0 {
		return pairs, gone, came
	}
	c.now = moves[0].b.order
	title := fmt.Sprintf("%d parts moved", len(moves))
	if len(moves) == 1 {
		title = capitalFirst(quoted(moves[0].b)) + " moved"
	}
	c.add(model.Change{ID: "moved", Op: "changed", Kinds: []string{"spacing"}, Title: title, Label: "Moved", Name: "Order"}, moves[0].a, moves[0].b)
	return append(pairs, moves...), leftOver(gone, moves, func(p pair) *part { return p.a }), leftOver(came, moves, func(p pair) *part { return p.b })
}

func quoted(p *part) string {
	if p.kind == picture {
		if isLogo(p) {
			return "company logo"
		}
		return "picture"
	}
	return "“" + clip(p.text, 40) + "”"
}

func heading(p *part) bool {
	for n := p.node; n != nil; n = n.Parent {
		if len(n.Tag) == 2 && n.Tag[0] == 'h' && n.Tag[1] >= '1' && n.Tag[1] <= '6' {
			return true
		}
	}
	return false
}

func isLogo(p *part) bool {
	return strings.Contains(strings.ToLower(p.text), "logo") || strings.Contains(strings.ToLower(p.node.Source), "logo")
}

func (c *comparison) noun(p *part) string {
	switch {
	case p == c.title:
		return "Title"
	case heading(p):
		return "Heading"
	}
	return "Text"
}

func (c *comparison) compare(p pair) {
	switch p.a.kind {
	case picture:
		c.picture(p)
	case link:
		b := p.b.links[0]
		label, opens, style := "button:label", "button:link", "button:style"
		says, name := "Button says", "Button"
		if n := c.buttons[p.b]; n != 1 {
			name = "“" + clip(p.b.text, 30) + "”"
			if n > 1 {
				suffix := ":" + strconv.Itoa(n)
				label, opens, style = label+suffix, opens+suffix, style+suffix
			}
		}
		if !b.Button() {
			place := slug(p.b.mask)
			says, label, opens, style = "Link says", "link-label:"+place, "link:"+place, "link-style:"+place
		}
		if p.a.text != p.b.text {
			c.add(model.Change{ID: label, Op: "changed", Kinds: []string{"content"}, Title: says, Before: clip(p.a.text, 80), After: clip(p.b.text, 80), Label: "New label", Name: name + " label"}, p.a, p.b)
		}
		c.destination(p.a.links[0], b, b.Words(), opens, name+" destination")
		c.buttonStyle(p, style)
	case row:
		c.row(p)
		c.links(p)
		c.textStyle(p, "Text")
	default:
		noun := c.noun(p.b)
		c.lines(p, noun)
		c.links(p)
		c.textStyle(p, noun)
	}
}

func (c *comparison) row(p pair) {
	a, b := p.a.cells, p.b.cells
	if len(a) != len(b) {
		if p.a.text != p.b.text {
			c.line(p, p.a.text, p.b.text, "", "Text")
		}
		return
	}
	label := strings.TrimRight(b[0].text, " :")
	for i := range b {
		if a[i].text == b[i].text {
			continue
		}
		name := ""
		if i > 0 {
			name = label
			if isNumber.MatchString(b[i].text) && p.b.node.Item() {
				name += " quantity"
			}
		}
		c.line(p, a[i].text, b[i].text, name, "Text")
	}
}

func (c *comparison) lines(p pair, noun string) {
	if p.a.text == p.b.text {
		return
	}
	if len(p.a.lines) == 1 && len(p.b.lines) == 1 {
		c.line(p, p.a.text, p.b.text, "", noun)
		return
	}
	parts := func(e *email, from *part) (out []*part) {
		for i, s := range from.lines {
			out = append(out, &part{node: from.node, style: from.style, text: s, lines: []string{s}, mask: e.mask.Text(s), words: wordSet(s), order: i})
		}
		return out
	}
	a, b := parts(c.before, p.a), parts(c.after, p.b)
	pairs := align(a, b)
	for _, l := range pairs {
		if l.a.text != l.b.text {
			c.line(p, l.a.text, l.b.text, "", noun)
		}
	}
	for _, l := range leftOver(a, pairs, func(p pair) *part { return p.a }) {
		c.add(model.Change{ID: "removed:" + slug(firstWords(l.mask)), Op: "removed", Kinds: []string{"content"}, Title: quoted(l) + " removed", Label: "Removed", Name: quoted(l)}, p.a, p.b)
	}
	for _, l := range leftOver(b, pairs, func(p pair) *part { return p.b }) {
		c.add(model.Change{ID: "added:" + slug(firstWords(l.mask)), Op: "added", Kinds: []string{"content"}, Title: quoted(l) + " added", Label: "Added", Name: quoted(l)}, p.a, p.b)
	}
}

func firstWords(s string) string {
	words := strings.Fields(s)
	return strings.Join(words[:min(len(words), 5)], " ")
}

// line separates new values, such as a total, from new wording.
func (c *comparison) line(p pair, a, b, label, noun string) {
	var wording []edit
	named := true
	for _, e := range edits(a, b) {
		was, is := a[e.a.start:e.a.end], b[e.b.start:e.b.end]
		x, y := c.before.mask.Text(was), c.after.mask.Text(is)
		name := ""
		switch {
		case x == "#" && y == "#":
			name = valueName(b[:e.b.start], b[e.b.end:], is, label)
		case x == "@name" && y == "@name":
			name = "Customer name"
			if strings.Contains(was, "@") {
				name = "Customer address"
			}
		default:
			wording = append(wording, e)
			named = named && !readable(was) && strings.Trim(y, " ,") == "@name"
			continue
		}
		c.add(model.Change{ID: "text:" + slug(name), Op: "changed", Kinds: []string{"content"}, Title: name + " is", Before: clip(was, 80), After: clip(is, 80), Label: "Was " + clip(was, 24), Name: name}, p.a, p.b)
	}
	if len(wording) == 0 {
		return
	}
	id, name := "text:"+slug(noun), noun
	if noun == "Text" {
		first := firstWords(c.before.mask.Text(a))
		id, name = "text:"+slug(first), "“"+clip(a, 32)+"”"
		if label != "" {
			id, name = "text:"+slug(label), label
		}
	}
	if named {
		c.add(model.Change{ID: id, Op: "changed", Kinds: []string{"content"}, Title: noun + " now uses the customer’s name", Label: "Name added", Name: name}, p.a, p.b)
		return
	}
	first, last := wording[0], wording[len(wording)-1]
	was, is := around(a, token{first.a.start, last.a.end}, 90), around(b, token{first.b.start, last.b.end}, 90)
	c.add(model.Change{ID: id, Op: "changed", Kinds: []string{"content"}, Title: or(label, noun) + " says", Before: was, After: is, Label: "New wording", Name: name}, p.a, p.b)
}

func readable(s string) bool {
	return strings.ContainsFunc(s, func(r rune) bool { return unicode.IsLetter(r) || unicode.IsDigit(r) })
}

func (c *comparison) links(p pair) {
	was := map[string]*capture.Node{}
	for _, n := range p.a.links {
		was[n.Words()] = n
	}
	for i, n := range p.b.links {
		old := was[n.Words()]
		if old == nil && len(p.a.links) == len(p.b.links) {
			old = p.a.links[i]
		}
		if old != nil {
			c.destination(old, n, n.Words(), "link:"+slug(c.after.mask.Text(n.Words())), "“"+clip(n.Words(), 30)+"” destination")
		}
	}
}

// destination leaves out IDs and tokens, which differ in every email. When the
// host changes, before and after hold the two hosts so a client can check them.
func (c *comparison) destination(a, b *capture.Node, words, id, name string) {
	if a.Link == b.Link {
		return
	}
	x, errA := url.Parse(a.Link)
	y, errB := url.Parse(b.Link)
	if errA != nil || errB != nil {
		return
	}
	at := pair{&part{node: a}, &part{node: b}}
	words = clip(words, 40)
	change := model.Change{ID: id, Op: "changed", Kinds: []string{"content"}, Label: "New destination", Name: name}
	from, to := fixedPath(x), fixedPath(y)
	hostA, hostB := strings.ToLower(x.Host), strings.ToLower(y.Host)
	switch {
	case hostA == "" || hostB == "":
		if x.Scheme == y.Scheme && c.before.mask.Text(x.Opaque) == c.after.mask.Text(y.Opaque) {
			return
		}
		change.Title, change.Before, change.After = words+" opens", clip(or(x.Host, x.Scheme+":"+x.Opaque), 80), clip(or(y.Host, y.Scheme+":"+y.Opaque), 80)
	case hostA != hostB:
		change.Title, change.Detail = words+" opens "+hostB, "Was "+hostA+". The path is the same."
		change.Before, change.After = hostA, hostB
		if from != to {
			change.Detail = "Was " + hostA + ". The path changed too."
		}
	case from != to:
		change.Title, change.Before, change.After = words+" opens", clip(hostA+from, 80), clip(hostB+to, 80)
	case x.Scheme != y.Scheme:
		change.Title = words + " now uses HTTPS"
		if y.Scheme == "http" {
			change.Title = words + " no longer uses HTTPS"
		}
	default:
		return
	}
	c.add(change, at.a, at.b)
}

var pathID = regexp.MustCompile(`\d|^[A-Za-z0-9_-]{20,}$`)

func fixedPath(u *url.URL) string {
	parts := strings.Split(strings.TrimRight(u.Path, "/"), "/")
	for i, part := range parts {
		if pathID.MatchString(part) {
			parts[i] = "…"
		}
	}
	return strings.Join(parts, "/")
}

func (c *comparison) picture(p pair) {
	noun, id := "Picture", "picture"
	if isLogo(p.b) {
		noun, id = "Logo", "logo"
	}
	if len(p.a.links) == 1 && len(p.b.links) == 1 {
		c.destination(p.a.links[0], p.b.links[0], noun, "link:"+id, noun+" destination")
	}
	if p.a.key != p.b.key {
		c.add(model.Change{ID: id, Op: "changed", Kinds: []string{"images"}, Title: noun + " is different", Label: "New " + strings.ToLower(noun), Name: noun}, p.a, p.b)
	}
	if x, y := p.a.text, p.b.text; x != y && c.before.mask.Text(x) != c.after.mask.Text(y) {
		c.add(model.Change{ID: id + ":description", Op: "changed", Kinds: []string{"content", "images"}, Title: noun + " description is", Before: or(clip(x, 80), "none"), After: or(clip(y, 80), "none"), Label: "New description", Name: noun + " description"}, p.a, p.b)
	}
	size := func(n *capture.Node) float64 {
		w, _ := strconv.ParseFloat(strings.TrimSuffix(or(n.Own["width"], n.Own["height"]), "px"), 64)
		return w
	}
	if x, y := size(p.a.node), size(p.b.node); x > 0 && y > 0 && x != y {
		word := "larger"
		if y < x {
			word = "smaller"
		}
		c.add(model.Change{ID: id + ":size", Op: "changed", Kinds: []string{"images", "spacing"}, Title: noun + " is " + word, Detail: fmt.Sprintf("%g px to %g px.", x, y), Label: capital(word), Name: noun + " size"}, p.a, p.b)
	}
}

func (c *comparison) attachments() {
	c.now = maxParts + 1
	files := func(e *email) (out []model.Attachment) {
		for _, a := range e.message.Attachments {
			// Pictures in the body are compared where they appear.
			if a.CID == "" || !strings.HasPrefix(a.Type, "image/") {
				out = append(out, a)
			}
		}
		return out
	}
	was, is := files(c.before), files(c.after)
	taken := make([]bool, len(was))
	match := func(b model.Attachment) *model.Attachment {
		for _, name := range []func(*email, string) string{func(_ *email, s string) string { return s }, func(e *email, s string) string { return e.mask.Text(s) }} {
			for i := range was {
				if !taken[i] && name(c.before, was[i].Name) == name(c.after, b.Name) {
					taken[i] = true
					return &was[i]
				}
			}
		}
		return nil
	}
	for _, b := range is {
		a := match(b)
		id := "attachment:" + slug(c.after.mask.Text(b.Name))
		name := clip(b.Name, 60)
		switch {
		case a == nil:
			c.add(model.Change{ID: id, Op: "added", Kinds: []string{"content"}, Title: name + " added", Detail: bytesText(b.Size) + ".", Name: name}, nil, nil)
		case a.Name != b.Name:
			c.add(model.Change{ID: id, Op: "changed", Kinds: []string{"content"}, Title: "Attachment is", Before: clip(a.Name, 60), After: name, Name: "Attachment"}, nil, nil)
		case !bytes.Equal(a.Data, b.Data):
			c.add(model.Change{ID: id, Op: "changed", Kinds: []string{"content"}, Title: name + " has new contents", Detail: bytesText(a.Size) + " to " + bytesText(b.Size) + ".", Name: name}, nil, nil)
		}
	}
	for i, a := range was {
		if !taken[i] {
			c.add(model.Change{ID: "attachment:" + slug(c.before.mask.Text(a.Name)), Op: "removed", Kinds: []string{"content"}, Title: clip(a.Name, 60) + " removed", Name: clip(a.Name, 60)}, nil, nil)
		}
	}
}

func bytesText(n int64) string {
	switch {
	case n < 1000:
		return fmt.Sprintf("%d bytes", n)
	case n < 999_500:
		return fmt.Sprintf("%d KB", (n+500)/1000)
	}
	return fmt.Sprintf("%.1f MB", float64(n)/1e6)
}

func (c *comparison) size() {
	if a, b := bytesText(c.before.message.Size), bytesText(c.after.message.Size); a != b {
		c.add(model.Change{ID: "size", Op: "changed", Title: "Size is", Before: a, After: b, Name: "Size"}, nil, nil)
	}
}

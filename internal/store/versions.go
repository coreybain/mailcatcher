package store

import (
	"cmp"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"
	"unicode"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

// The versions bucket holds five kinds of record. Message IDs are the only
// readable part of a key.
//
//	shelf        when each template was last seen, for limits
//	template:ID  one template with its versions
//	claim:HASH   the template that new mail with this name or layout joins
//	live:ID      marks a capture to copy before it expires
//	copy:ID      a capture that outlived the inbox
const (
	shelfKey       = "shelf"
	templatePrefix = "template:"
	claimPrefix    = "claim:"
	livePrefix     = "live:"
	copyPrefix     = "copy:"
)

const (
	maxVersions     = 40
	maxTemplates    = 200
	maxSuggestions  = 30
	maxRetired      = 400
	maxTemplateName = 128
	unsorted        = "Unsorted"
	historyAge      = 90 * 24 * time.Hour
	// A version can hold attachments of several MiB, so counts alone would
	// let history fill a small relay's disk.
	maxCopyBytes = 512 << 20
)

var ErrInvalidTemplate = errors.New("invalid template")

func badTemplate(format string, args ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrInvalidTemplate}, args...)...)
}

// history is one template. It only ever gives out higher numbers, and a
// design that comes back gets the number it had.
type history struct {
	ID, Project string
	Name        string // empty for a suggestion
	Explicit    bool   // mail names this template in its own header
	Last        int
	Seen        time.Time
	Versions    []version
	Retired     map[string]int // numbers of designs that expired or moved away

	claimed []string
}

type version struct {
	Number              int
	Layout              string
	FirstSeen, LastSeen time.Time
	Captures            int
	Size                int64
	Warnings            int
	PlainText, Excluded bool
	Newest              origin
}

// origin is what the project rules read from the newest capture. It stays
// after the capture expires, so history still follows a rule change.
type origin struct {
	ID, From, MailFrom, Subject string
	RcptTo                      []string
	Project, Run                string
	ProjectHeader               bool
	Manual                      string
}

type shelf struct {
	Rules     string // the project revision these templates were sorted with
	Templates map[string]shelved
}
type shelved struct {
	Suggested    bool
	Unlisted     bool // a suggestion for mail that has no project yet
	Seen, Oldest time.Time
}

// templates is one transaction's view of the history.
type templates struct {
	*Store
	tx    *bolt.Tx
	shelf shelf
	rules *rules
}

func (s *Store) openTemplates(tx *bolt.Tx) (*templates, error) {
	t := &templates{Store: s, tx: tx}
	if err := s.get(tx, versions, shelfKey, &t.shelf); err != nil && !errors.Is(err, ErrMissing) {
		return nil, err
	}
	if t.shelf.Templates == nil {
		t.shelf.Templates = map[string]shelved{}
	}
	return t, nil
}

// editTemplates sorts the history by the current project rules, applies one
// change, then enforces the limits.
func (s *Store) editTemplates(tx *bolt.Tx, change func(*templates) error) error {
	t, err := s.openTemplates(tx)
	if err != nil {
		return err
	}
	before := shelf{t.shelf.Rules, maps.Clone(t.shelf.Templates)}
	if err := t.sort(); err != nil {
		return err
	}
	if err := change(t); err != nil {
		return err
	}
	if err := t.limit(); err != nil {
		return err
	}
	if before.Rules == t.shelf.Rules && maps.Equal(before.Templates, t.shelf.Templates) {
		return nil
	}
	return s.put(tx, versions, shelfKey, t.shelf)
}

func (t *templates) load(id string) (*history, error) {
	var h history
	if _, ok := t.shelf.Templates[id]; !ok {
		return nil, ErrMissing
	}
	if err := t.get(t.tx, versions, templatePrefix+id, &h); err != nil {
		return nil, err
	}
	h.claimed = t.claims(&h)
	return &h, nil
}

func (t *templates) nameClaim(project, name string) string {
	return claimPrefix + t.blind("name", project, name)
}
func (t *templates) layoutClaim(project, layout string) string {
	return claimPrefix + t.blind("layout", project, layout)
}

// claims lists what new mail can match. A removed version gives up its layout,
// so mail without a header can start its own suggestion again. A removed
// suggestion keeps it, or it would come back with the next email.
func (t *templates) claims(h *history) []string {
	var keys []string
	if h.Name != "" {
		keys = append(keys, t.nameClaim(h.Project, h.Name))
	}
	for _, v := range h.Versions {
		if !v.Excluded || h.Name == "" {
			keys = append(keys, t.layoutClaim(h.Project, v.Layout))
		}
	}
	return keys
}

func (t *templates) owner(claim string) (string, error) {
	var id string
	err := t.get(t.tx, versions, claim, &id)
	if errors.Is(err, ErrMissing) {
		err = nil
	}
	return id, err
}

// find returns nil when no template has the claim.
func (t *templates) find(claim string) (*history, error) {
	id, err := t.owner(claim)
	if err != nil || id == "" {
		return nil, err
	}
	h, err := t.load(id)
	if errors.Is(err, ErrMissing) {
		return nil, nil
	}
	return h, err
}

func (t *templates) unclaim(h *history, keep []string) error {
	for _, claim := range h.claimed {
		if slices.Contains(keep, claim) {
			continue
		}
		id, err := t.owner(claim)
		if err != nil {
			return err
		}
		if id == h.ID {
			if err := t.tx.Bucket([]byte(versions)).Delete([]byte(claim)); err != nil {
				return err
			}
		}
	}
	h.claimed = keep
	return nil
}

func (t *templates) save(h *history) error {
	for len(h.Versions) > maxVersions {
		oldest := slices.MinFunc(h.Versions, func(a, b version) int { return a.LastSeen.Compare(b.LastSeen) })
		if err := t.retire(h, oldest); err != nil {
			return err
		}
	}
	// An empty template stays out of sight until its mail would have expired.
	// If a moved project comes back, its versions get their numbers again.
	if len(h.Versions) == 0 && (h.Name == "" || t.stale(h.Seen)) {
		return t.remove(h)
	}
	wanted := t.claims(h)
	if err := t.unclaim(h, wanted); err != nil {
		return err
	}
	for _, claim := range wanted {
		// Check every claim, as another template may have given one up.
		id, err := t.owner(claim)
		if err != nil {
			return err
		}
		if id == h.ID {
			continue
		}
		if entry, ok := t.shelf.Templates[id]; ok {
			// Two named templates can share a design. The first keeps it.
			if h.Name == "" || !entry.Suggested {
				continue
			}
			other, err := t.load(id)
			if err != nil {
				return err
			}
			if err := t.merge(h, other); err != nil {
				return err
			}
		}
		if err := t.put(t.tx, versions, claim, h.ID); err != nil {
			return err
		}
	}
	entry := shelved{Suggested: h.Name == "", Unlisted: h.Name == "" && h.Project == unsorted, Seen: h.Seen, Oldest: h.Seen}
	for _, v := range h.Versions {
		if v.LastSeen.Before(entry.Oldest) {
			entry.Oldest = v.LastSeen
		}
	}
	t.shelf.Templates[h.ID] = entry
	return t.put(t.tx, versions, templatePrefix+h.ID, h)
}

func (t *templates) remove(h *history) error {
	if err := t.unclaim(h, nil); err != nil {
		return err
	}
	for _, v := range h.Versions {
		if err := t.release(v.Newest.ID); err != nil {
			return err
		}
	}
	delete(t.shelf.Templates, h.ID)
	if err := t.tx.Bucket([]byte(versions)).Delete([]byte(templatePrefix + h.ID)); err != nil {
		return err
	}
	return t.forgetIgnored(t.tx, h.ID)
}

// release drops the capture behind a version once a newer one replaces it.
func (t *templates) release(message string) error {
	for _, prefix := range []string{livePrefix, copyPrefix} {
		if err := t.tx.Bucket([]byte(versions)).Delete([]byte(prefix + message)); err != nil {
			return err
		}
	}
	return nil
}

func (h *history) leave(v version) {
	if h.Retired == nil {
		h.Retired = map[string]int{}
	}
	h.Retired[v.Layout] = v.Number
	h.Versions = slices.DeleteFunc(h.Versions, func(x version) bool { return x.Layout == v.Layout })
	for len(h.Retired) > maxRetired {
		lowest := v.Layout
		for layout, n := range h.Retired {
			if n < h.Retired[lowest] {
				lowest = layout
			}
		}
		delete(h.Retired, lowest)
	}
}

func (t *templates) retire(h *history, v version) error {
	h.leave(v)
	return t.release(v.Newest.ID)
}

func (h *history) number(v version) int {
	if n := h.Retired[v.Layout]; n != 0 {
		delete(h.Retired, v.Layout)
		return n
	}
	// A version that moves here keeps its number if that is still ahead.
	h.Last = max(h.Last+1, v.Number)
	return h.Last
}

// add gives a new design a number, or counts another capture of a known one.
// Uploads can arrive out of order, so the newest capture is the one with the
// latest capture time.
func (t *templates) add(h *history, v version) error {
	if v.LastSeen.After(h.Seen) {
		h.Seen = v.LastSeen
	}
	i := slices.IndexFunc(h.Versions, func(x version) bool { return x.Layout == v.Layout })
	if i < 0 {
		v.Number = h.number(v)
		h.Versions = append(h.Versions, v)
		return nil
	}
	old := h.Versions[i]
	next, replaced := old, v
	if !v.LastSeen.Before(old.LastSeen) {
		next, replaced = v, old
	}
	next.Number, next.Excluded = old.Number, old.Excluded
	next.Captures = old.Captures + v.Captures
	next.FirstSeen = old.FirstSeen
	if v.FirstSeen.Before(old.FirstSeen) {
		next.FirstSeen = v.FirstSeen
	}
	h.Versions[i] = next
	return t.release(replaced.Newest.ID)
}

// merge moves every version of one template into another.
func (t *templates) merge(into, from *history) error {
	slices.SortFunc(from.Versions, byNumber)
	for _, v := range from.Versions {
		if err := t.add(into, v); err != nil {
			return err
		}
	}
	from.Versions = nil
	into.Explicit = into.Explicit || from.Explicit
	return t.remove(from)
}

func byNumber(a, b version) int { return cmp.Compare(a.Number, b.Number) }

func clip(s string, max int) string {
	if len(s) <= max {
		return s
	}
	return strings.ToValidUTF8(s[:max], "")
}

func newVersion(m *model.Message) version {
	v := version{Layout: m.Layout, FirstSeen: m.CapturedAt, LastSeen: m.CapturedAt, Captures: 1, Size: m.Size, PlainText: strings.TrimSpace(m.Text) != ""}
	for _, f := range m.Findings {
		if f.Severity == "warning" || f.Severity == "error" {
			v.Warnings++
		}
	}
	v.Newest = origin{ID: m.ID, From: m.From, MailFrom: m.MailFrom, Subject: clip(m.Subject, 2048), RcptTo: m.RcptTo, Project: m.Project, Run: m.Run, ProjectHeader: m.ProjectHeader}
	return v
}

func usableName(name string) bool {
	return name != "" && len(name) <= maxTemplateName && strings.IndexFunc(name, unicode.IsControl) < 0
}

// recordVersion runs once for each new capture, in the transaction that
// stores it. It reads one template, however many there are.
func (s *Store) recordVersion(tx *bolt.Tx, m *model.Message) error {
	if m.Layout == "" {
		return nil
	}
	return s.editTemplates(tx, func(t *templates) error {
		v := newVersion(m)
		project, err := t.project(&v.Newest)
		if err != nil || len(project) > maxTemplateName {
			return err
		}
		name, claim := "", t.layoutClaim(project, m.Layout)
		if usableName(m.Template) {
			name, claim = m.Template, t.nameClaim(project, m.Template)
		}
		h, err := t.find(claim)
		if err != nil {
			return err
		}
		if h == nil {
			h = &history{ID: Random(12), Project: project, Name: name}
		}
		h.Explicit = h.Explicit || name != ""
		if err := tx.Bucket([]byte(versions)).Put([]byte(livePrefix+m.ID), []byte{1}); err != nil {
			return err
		}
		if err := t.add(h, v); err != nil {
			return err
		}
		return t.save(h)
	})
}

// project resolves where a version belongs now. A manual assignment lasts as
// long as its message, so the version remembers one that has expired.
func (t *templates) project(o *origin) (string, error) {
	m := model.Message{ID: o.ID, From: o.From, MailFrom: o.MailFrom, Subject: o.Subject, RcptTo: o.RcptTo, Project: o.Project, Run: o.Run, ProjectHeader: o.ProjectHeader}
	if !fixedProject(&m) {
		if t.rules == nil {
			r, err := t.Store.rules(t.tx)
			if err != nil {
				return "", err
			}
			t.rules = &r
		}
		_, known := t.rules.projects[o.Manual]
		if manual := t.rules.manual[o.ID]; manual != "" {
			o.Manual = manual
		} else if !known || t.tx.Bucket([]byte(summaries)).Get([]byte(o.ID)) != nil {
			o.Manual = ""
		}
		if o.Manual != "" {
			t.rules.manual[o.ID] = o.Manual
		}
		t.rules.route(&m)
	}
	return cmp.Or(m.Project, unsorted), nil
}

func (t *templates) revision() (string, error) {
	var revision string
	err := t.get(t.tx, state, "projectRevision", &revision)
	if errors.Is(err, ErrMissing) {
		err = nil
	}
	return revision, err
}

// move takes versions out of one template and into another project.
type move struct {
	home     string
	from     *history
	versions []version
	whole    bool
}

// sort moves templates after someone changes a project or its rules. Between
// changes it costs one small read. It takes out everything that has to move
// before it places any of it, so two templates can trade places.
func (t *templates) sort() error {
	revision, err := t.revision()
	if err != nil || revision == t.shelf.Rules {
		return err
	}
	var stay []*history
	var moves []move
	for _, id := range slices.Sorted(maps.Keys(t.shelf.Templates)) {
		h, err := t.load(id)
		if err != nil {
			return err
		}
		homes, changed, err := t.homes(h)
		if err != nil {
			return err
		}
		here := len(homes[h.Project])
		delete(homes, h.Project)
		if len(homes) == 1 && here == 0 {
			if err := t.unclaim(h, nil); err != nil {
				return err
			}
			for home, all := range homes {
				moves = append(moves, move{home, h, all, true})
			}
			continue
		}
		for _, home := range slices.Sorted(maps.Keys(homes)) {
			moves = append(moves, move{home, h, homes[home], false})
			for _, v := range homes[home] {
				h.leave(v)
			}
		}
		if len(homes) > 0 || changed {
			if err := t.unclaim(h, t.claims(h)); err != nil {
				return err
			}
			stay = append(stay, h)
		}
	}
	for _, h := range stay {
		if _, ok := t.shelf.Templates[h.ID]; !ok {
			continue // A named template just took over this suggestion.
		}
		if err := t.save(h); err != nil {
			return err
		}
	}
	// A template that moves whole keeps its ID, so it goes first.
	slices.SortStableFunc(moves, func(a, b move) int {
		if a.whole == b.whole {
			return 0
		}
		if a.whole {
			return -1
		}
		return 1
	})
	for _, m := range moves {
		if err := t.place(m); err != nil {
			return err
		}
	}
	t.shelf.Rules = revision
	return nil
}

// homes groups versions by the project they belong to now, lowest number
// first. It reports whether any manual assignment changed.
func (t *templates) homes(h *history) (map[string][]version, bool, error) {
	homes := map[string][]version{}
	changed := false
	slices.SortFunc(h.Versions, byNumber)
	for i := range h.Versions {
		v := &h.Versions[i]
		manual := v.Newest.Manual
		home, err := t.project(&v.Newest)
		if err != nil {
			return nil, false, err
		}
		changed = changed || manual != v.Newest.Manual
		homes[home] = append(homes[home], *v)
	}
	return homes, changed, nil
}

func (t *templates) place(m move) error {
	claim := t.layoutClaim(m.home, m.versions[0].Layout)
	if m.from.Name != "" {
		claim = t.nameClaim(m.home, m.from.Name)
	}
	target, err := t.find(claim)
	if err != nil {
		return err
	}
	if target == nil && m.whole {
		m.from.Project = m.home
		return t.save(m.from)
	}
	if target == nil {
		target = &history{ID: Random(12), Project: m.home, Name: m.from.Name}
	}
	target.Explicit = target.Explicit || m.from.Explicit
	for _, v := range m.versions {
		if m.whole {
			m.from.leave(v)
		}
		if err := t.add(target, v); err != nil {
			return err
		}
	}
	if err := t.save(target); err != nil || !m.whole {
		return err
	}
	return t.save(m.from)
}

// limit keeps the most recently seen templates. Mail without a project has its
// own share, so it cannot push out the suggestions people see.
func (t *templates) limit() error {
	for _, group := range []struct {
		max int
		has func(shelved) bool
	}{
		{maxSuggestions, func(e shelved) bool { return e.Suggested && !e.Unlisted }},
		{maxSuggestions, func(e shelved) bool { return e.Unlisted }},
		{maxTemplates, func(shelved) bool { return true }},
	} {
		ids := slices.DeleteFunc(slices.Collect(maps.Keys(t.shelf.Templates)), func(id string) bool {
			return !group.has(t.shelf.Templates[id])
		})
		if len(ids) <= group.max {
			continue
		}
		slices.SortFunc(ids, func(a, b string) int { return t.shelf.Templates[b].Seen.Compare(t.shelf.Templates[a].Seen) })
		for _, id := range ids[group.max:] {
			h, err := t.load(id)
			if err != nil {
				return err
			}
			if err := t.remove(h); err != nil {
				return err
			}
		}
	}
	return nil
}

// keepVersion copies a capture that a version still shows, just before the
// inbox drops it. Until then history refers to the original.
func (s *Store) keepVersion(tx *bolt.Tx, id string) (bool, error) {
	bucket := tx.Bucket([]byte(versions))
	if bucket.Get([]byte(livePrefix+id)) == nil {
		return false, nil
	}
	var r record
	if err := s.get(tx, bodies, id, &r); err != nil {
		return false, err
	}
	if err := s.put(tx, versions, copyPrefix+id, r.Message); err != nil {
		return false, err
	}
	return true, bucket.Delete([]byte(livePrefix + id))
}

func (t *templates) stale(seen time.Time) bool { return !seen.After(t.now().Add(-historyAge)) }

func (t *templates) prune(copied bool) error {
	for _, id := range slices.Sorted(maps.Keys(t.shelf.Templates)) {
		// Saving an earlier template can take over a later suggestion.
		if entry, ok := t.shelf.Templates[id]; !ok || !t.stale(entry.Oldest) {
			continue
		}
		h, err := t.load(id)
		if err != nil {
			return err
		}
		for _, v := range slices.Clone(h.Versions) {
			if t.stale(v.LastSeen) {
				if err := t.retire(h, v); err != nil {
					return err
				}
			}
		}
		if err := t.save(h); err != nil {
			return err
		}
	}
	if !copied {
		return nil
	}
	return t.freeCopies()
}

// freeCopies drops the versions seen longest ago once their copies outgrow
// the space set aside for them.
func (t *templates) freeCopies() error {
	total := int64(0)
	sizes := map[string]int64{}
	prefixed(t.tx, versions, copyPrefix, func(key, value []byte) {
		sizes[strings.TrimPrefix(string(key), copyPrefix)] = int64(len(value))
		total += int64(len(value))
	})
	if total <= t.copyLimit {
		return nil
	}
	type kept struct {
		template string
		version
	}
	var all []kept
	for id := range t.shelf.Templates {
		h, err := t.load(id)
		if err != nil {
			return err
		}
		for _, v := range h.Versions {
			if sizes[v.Newest.ID] > 0 {
				all = append(all, kept{id, v})
			}
		}
	}
	slices.SortFunc(all, func(a, b kept) int { return a.LastSeen.Compare(b.LastSeen) })
	for _, k := range all {
		if total <= t.copyLimit {
			break
		}
		if t.tx.Bucket([]byte(versions)).Get([]byte(copyPrefix+k.Newest.ID)) == nil {
			total -= sizes[k.Newest.ID]
			continue
		}
		h, err := t.load(k.template)
		if errors.Is(err, ErrMissing) {
			continue // A named template took over this suggestion.
		}
		if err != nil {
			return err
		}
		total -= sizes[k.Newest.ID]
		if err := t.retire(h, k.version); err != nil {
			return err
		}
		if err := t.save(h); err != nil {
			return err
		}
	}
	return nil
}

func (h *history) template() model.Template {
	out := model.Template{ID: h.ID, Project: h.Project, Name: h.Name, Suggested: h.Name == "", Versions: []model.TemplateVersion{}}
	if out.Suggested {
		// Every version of a suggestion has the same layout, so there is one.
		out.Name = cmp.Or(clip(strings.TrimSpace(h.Versions[0].Newest.Subject), maxTemplateName), "No subject")
	}
	for _, v := range h.Versions {
		if !v.Excluded {
			out.Total++
		}
		out.Versions = append(out.Versions, model.TemplateVersion{
			Number: v.Number, Layout: v.Layout, MessageID: v.Newest.ID, FirstSeen: v.FirstSeen, LastSeen: v.LastSeen,
			Captures: v.Captures, Size: v.Size, Warnings: v.Warnings, PlainText: v.PlainText, Excluded: v.Excluded,
		})
	}
	slices.SortFunc(out.Versions, func(a, b model.TemplateVersion) int { return cmp.Compare(b.Number, a.Number) })
	return out
}

// list puts named templates first, by project and name, then the suggestions
// from newest to oldest. Suggestions for unsorted mail wait for a project.
func (t *templates) list() ([]model.Template, error) {
	all := []*history{}
	for id, entry := range t.shelf.Templates {
		if entry.Unlisted {
			continue
		}
		h, err := t.load(id)
		if err != nil {
			return nil, err
		}
		if len(h.Versions) > 0 {
			all = append(all, h)
		}
	}
	slices.SortFunc(all, func(a, b *history) int {
		if a.Name == "" && b.Name == "" {
			return cmp.Or(b.Seen.Compare(a.Seen), strings.Compare(a.ID, b.ID))
		}
		if a.Name == "" || b.Name == "" {
			return strings.Compare(b.Name, a.Name)
		}
		return cmp.Or(strings.Compare(a.Project, b.Project), strings.Compare(a.Name, b.Name), strings.Compare(a.ID, b.ID))
	})
	out := make([]model.Template, len(all))
	for i, h := range all {
		out[i] = h.template()
	}
	return out, nil
}

func (s *Store) Templates() (out []model.Template, err error) {
	sorted := false
	err = s.db.View(func(tx *bolt.Tx) error {
		t, err := s.openTemplates(tx)
		if err != nil {
			return err
		}
		revision, err := t.revision()
		if sorted = revision == t.shelf.Rules; err != nil || !sorted {
			return err
		}
		out, err = t.list()
		return err
	})
	if err != nil || sorted {
		return out, err
	}
	err = s.db.Update(func(tx *bolt.Tx) error {
		return s.editTemplates(tx, func(t *templates) error {
			out, err = t.list()
			return err
		})
	})
	return out, err
}

// editTemplate changes one listed template and returns the result.
func (s *Store) editTemplate(id string, change func(*templates, *history) (*history, error)) (out model.Template, err error) {
	err = s.db.Update(func(tx *bolt.Tx) error {
		return s.editTemplates(tx, func(t *templates) error {
			h, err := t.load(id)
			if err != nil {
				return err
			}
			if len(h.Versions) == 0 {
				return ErrMissing
			}
			if h, err = change(t, h); err != nil {
				return err
			}
			if err = t.save(h); err == nil {
				out = h.template()
			}
			return err
		})
	})
	return out, err
}

// NameTemplate names a suggestion or renames a template. If the project
// already has that name, both become one and merged is true.
func (s *Store) NameTemplate(id, name string) (out model.Template, merged bool, err error) {
	name = strings.TrimSpace(name)
	if !usableName(name) {
		return out, false, badTemplate("use a name of up to %d bytes", maxTemplateName)
	}
	out, err = s.editTemplate(id, func(t *templates, h *history) (*history, error) {
		if h.Name == name {
			return h, nil
		}
		if h.Explicit {
			return nil, badTemplate("your app names this template in X-Mailcatcher-Template, change it there")
		}
		target, err := t.find(t.nameClaim(h.Project, name))
		if err != nil {
			return nil, err
		}
		// Naming a suggestion says that its design belongs here, even if
		// someone removed that design from this template before.
		var layout string
		if h.Name == "" {
			layout = h.Versions[0].Layout
		}
		if target == nil {
			target, h.Name = h, name
		} else {
			merged = len(target.Versions) > 0
			if err := t.merge(target, h); err != nil {
				return nil, err
			}
		}
		for i, v := range target.Versions {
			target.Versions[i].Excluded = v.Excluded && v.Layout != layout
		}
		return target, nil
	})
	return out, merged, err
}

// ExcludeVersion removes a wrong version from a template or puts it back. The
// version keeps its number and its mail either way.
func (s *Store) ExcludeVersion(id string, number int, excluded bool) (model.Template, error) {
	return s.editTemplate(id, func(t *templates, h *history) (*history, error) {
		i := slices.IndexFunc(h.Versions, func(v version) bool { return v.Number == number })
		if i < 0 {
			return nil, ErrMissing
		}
		h.Versions[i].Excluded = excluded
		return h, nil
	})
}

func (s *Store) DeleteTemplate(id string) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		return s.editTemplates(tx, func(t *templates) error {
			h, err := t.load(id)
			if err != nil {
				return err
			}
			if len(h.Versions) == 0 {
				return ErrMissing
			}
			return t.remove(h)
		})
	})
}

// TemplateVersion returns the newest capture of a version, even after the
// message was cleared or expired.
func (s *Store) TemplateVersion(id string, number int) (m *model.Message, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		t, err := s.openTemplates(tx)
		if err != nil {
			return err
		}
		h, err := t.load(id)
		if err != nil {
			return err
		}
		i := slices.IndexFunc(h.Versions, func(v version) bool { return v.Number == number })
		if i < 0 {
			return ErrMissing
		}
		o := &h.Versions[i].Newest
		if err := s.get(tx, versions, copyPrefix+o.ID, &m); errors.Is(err, ErrMissing) {
			var r record
			if err := s.get(tx, bodies, o.ID, &r); err != nil {
				return err
			}
			m = r.Message
		} else if err != nil {
			return err
		}
		if _, err := t.project(o); err != nil {
			return err
		}
		if t.rules == nil {
			return s.assignProject(tx, m)
		}
		t.rules.assign(m)
		return nil
	})
	return m, err
}

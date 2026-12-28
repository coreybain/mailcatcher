package store

import (
	"errors"
	"fmt"
	"maps"
	"net/mail"
	"slices"
	"strings"
	"unicode"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

// Projects live outside message retention. An empty list keeps a project
// visible before its first capture and after its last one expires.
type Projects map[string][]string

func (s *Store) projects(tx *bolt.Tx) (Projects, error) {
	p := Projects{}
	err := s.get(tx, state, "projects", &p)
	if errors.Is(err, ErrMissing) {
		return p, nil
	}
	return p, err
}

// Catalog is one consistent read of everything clients need to show projects.
type Catalog struct {
	Revision    string
	Assignments map[string]string
	Projects    Projects
	Settings    Settings
	Saved       []string
	Trashed     []string
}

func (s *Store) Catalog() (Catalog, error) { return s.CatalogSince("") }

// Readers keep the last complete set of project rules and artwork. Marks
// change independently and are always returned.
func (s *Store) CatalogSince(revision string) (c Catalog, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		if err := s.get(tx, state, "projectRevision", &c.Revision); err != nil && !errors.Is(err, ErrMissing) {
			return err
		}
		c.Saved, c.Trashed = s.marked(tx)
		if revision != "" && revision == c.Revision {
			return nil
		}
		if c.Assignments, err = s.assignments(tx); err != nil {
			return err
		}
		if c.Projects, err = s.projects(tx); err != nil {
			return err
		}
		if c.Settings, err = s.settingsWithLogos(tx); err != nil {
			return err
		}
		return nil
	})
	return
}

func (p Projects) bySender() map[string]string {
	index := make(map[string]string)
	for name, addresses := range p {
		for _, address := range addresses {
			index[address] = name
		}
	}
	return index
}

type ProjectEdit struct {
	Name     string   `json:"name"`
	Senders  []string `json:"senders"`
	Previous []string `json:"previous"`
	Remove   bool     `json:"remove"`
	// Older clients omit both. Their sender edits keep the saved settings.
	Settings         *ProjectSettings `json:"settings,omitempty"`
	PreviousSettings *ProjectSettings `json:"previousSettings,omitempty"`
}

var ErrProjectChanged = errors.New("Project settings changed. Refresh the inbox and reopen the project.")
var ErrInvalidProject = errors.New("invalid project")

// EditProject replaces one project in a single transaction. It compares the
// caller's last saved values first, so a stale editor cannot undo a change.
func (s *Store) EditProject(edit ProjectEdit) (Projects, Settings, error) {
	name := strings.TrimSpace(edit.Name)
	if name == "" || len(name) > 128 || strings.EqualFold(name, "Unsorted") || strings.IndexFunc(name, unicode.IsControl) >= 0 {
		return nil, nil, fmt.Errorf("%w: choose a name other than Unsorted, up to 128 bytes", ErrInvalidProject)
	}
	if edit.Senders == nil || len(edit.Senders) > 256 || edit.Remove && (edit.Previous == nil || len(edit.Senders) != 0) {
		return nil, nil, fmt.Errorf("%w: supply a list of up to 256 senders", ErrInvalidProject)
	}
	senders := make([]string, 0, len(edit.Senders))
	for _, raw := range edit.Senders {
		address, ok := normalizeAddress(raw)
		if !ok {
			return nil, nil, fmt.Errorf("%w: enter each sender as an email address, like team@example.test", ErrInvalidProject)
		}
		senders = append(senders, address)
	}
	slices.Sort(senders)
	senders = slices.Compact(senders)
	var next ProjectSettings
	if edit.Settings != nil && !edit.Remove {
		var err error
		if next, err = edit.Settings.normalize(); err != nil {
			return nil, nil, err
		}
	}

	var projects Projects
	var settings Settings
	err := s.db.Update(func(tx *bolt.Tx) error {
		p, err := s.projects(tx)
		if err != nil {
			return err
		}
		all, err := s.settingsWithLogos(tx)
		if err != nil {
			return err
		}
		current, exists := p[name]
		if exists != (edit.Previous != nil) || !slices.Equal(current, edit.Previous) {
			return ErrProjectChanged
		}
		if edit.Settings != nil || edit.PreviousSettings != nil {
			var previous ProjectSettings
			if edit.PreviousSettings != nil {
				previous = *edit.PreviousSettings
			}
			if !previous.same(all[name]) {
				return ErrProjectChanged
			}
		}
		if edit.Remove {
			if err := s.forgetAssignments(tx, name); err != nil {
				return err
			}
			delete(p, name)
			delete(all, name)
		} else {
			if !exists && len(p) >= maxProjects {
				return invalid("remove a project first, this service keeps up to %d", maxProjects)
			}
			index := p.bySender()
			for _, address := range senders {
				if other := index[address]; other != "" && other != name {
					return fmt.Errorf("%w: remove %s from %s first", ErrInvalidProject, address, other)
				}
			}
			p[name] = senders
			if edit.Settings != nil {
				if err := s.checkSettings(name, all[name], next, all); err != nil {
					return err
				}
				all[name] = next
				if next.empty() {
					delete(all, name)
				}
			}
		}
		if edit.Remove || edit.Settings != nil {
			if err := s.putSettings(tx, all); err != nil {
				return err
			}
		}
		if err := tx.Bucket([]byte(state)).Delete([]byte(undoKey)); err != nil {
			return err
		}
		if err := s.put(tx, state, "projectRevision", Random(16)); err != nil {
			return err
		}
		projects, settings = p, all
		return s.put(tx, state, "projects", p)
	})
	if err != nil {
		return nil, nil, err
	}
	return projects, settings, nil
}

type keyword struct{ word, project string }

// rules resolves projects and automatic tags on read. A settings change
// applies to retained mail without modifying the original capture, its tag
// revision, or the upload queue.
type rules struct {
	projects                     Projects
	manual                       map[string]string
	senders, domains, recipients map[string]string
	keywords                     []keyword
	settings                     Settings
}

func (s *Store) rules(tx *bolt.Tx) (rules, error) {
	projects, err := s.projects(tx)
	if err != nil {
		return rules{}, err
	}
	settings, err := s.settings(tx)
	if err != nil {
		return rules{}, err
	}
	manual, err := s.assignments(tx)
	if err != nil {
		return rules{}, err
	}
	r := rules{manual: manual, projects: projects, senders: projects.bySender(), domains: map[string]string{}, recipients: map[string]string{}, settings: settings}
	// Two projects can share a keyword or match the same subject. Name order,
	// then the order within a project, always picks the same one.
	for _, name := range slices.Sorted(maps.Keys(settings)) {
		p := settings[name]
		for _, domain := range p.Domains {
			r.domains[domain] = name
		}
		for _, recipient := range p.Recipients {
			r.recipients[recipient] = name
		}
		for _, word := range p.Keywords {
			r.keywords = append(r.keywords, keyword{word, name})
		}
	}
	return r, nil
}

func (r rules) assign(m *model.Message) {
	r.route(m)
	tags := slices.Clone(m.Tags)
	for _, tag := range r.settings[m.Project].AutoTags {
		// Stay within the limit a client can send back in a label edit.
		if len(tags) < model.MaxTags && !slices.Contains(tags, tag) {
			tags = append(tags, tag)
		}
	}
	m.Tags = tags
}

func (r rules) route(m *model.Message) {
	if fixedProject(m) {
		return
	}
	m.Project = "Unsorted"
	from := strings.TrimSpace(m.From)
	if from == "" {
		from = m.MailFrom
	}
	if address, err := mail.ParseAddress(from); err == nil {
		m.ProjectSender = strings.ToLower(address.Address)
	}
	if manual := r.manual[m.ID]; manual != "" {
		m.Project = manual
	} else if name := r.match(m); name != "" {
		m.Project = name
	}
}

func (r rules) match(m *model.Message) string {
	if name := r.senders[m.ProjectSender]; name != "" {
		return name
	}
	if d := senderDomain(m.ProjectSender); d != "" && len(r.domains) > 0 {
		if name := r.domains[d]; name != "" {
			return name
		}
		if name := r.domains["*."+provider(d)]; name != "" {
			return name
		}
	}
	if len(r.recipients) > 0 {
		for _, recipient := range m.RcptTo {
			if name := r.recipients[strings.ToLower(strings.TrimSpace(recipient))]; name != "" {
				return name
			}
		}
	}
	if len(r.keywords) > 0 {
		subject := strings.ToLower(m.Subject)
		for _, k := range r.keywords {
			if strings.Contains(subject, k.word) {
				return k.project
			}
		}
	}
	return ""
}

func (s *Store) assignProject(tx *bolt.Tx, m *model.Message) error {
	r, err := s.rules(tx)
	if err == nil {
		r.assign(m)
	}
	return err
}

// withoutAutomatic keeps the project's automatic tags out of a label edit.
// Clients send back the whole list they were shown, and storing those tags
// would leave them behind once the project setting changes.
func (s *Store) withoutAutomatic(tx *bolt.Tx, m *model.Message, labels []string) ([]string, error) {
	r, err := s.rules(tx)
	if err != nil {
		return nil, err
	}
	view := *m
	r.route(&view)
	auto := r.settings[view.Project].AutoTags
	return slices.DeleteFunc(labels, func(tag string) bool {
		return slices.Contains(auto, tag) && !slices.Contains(m.Tags, tag)
	}), nil
}

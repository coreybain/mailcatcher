package store

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net"
	"slices"
	"strings"

	bolt "go.etcd.io/bbolt"
	"golang.org/x/net/publicsuffix"
	"mailcatcher/internal/model"
)

// Manual assignments are reader metadata. Never rewrite the original message
// or change what a workstation uploads to the relay.
const assignmentKey = "project-assignments"
const undoKey = "project-assignment-undo"

type Assignment struct {
	Name         string   `json:"name"`
	IDs          []string `json:"ids"`
	SelectedOnly bool     `json:"selectedOnly"`
	Scope        string   `json:"scope"`
	Snapshot     string   `json:"snapshot"`
	Future       bool     `json:"future"`
	Undo         string   `json:"undo"`
}

type AssignmentPreview struct {
	Choices  []AssignmentChoice  `json:"choices,omitempty"`
	Messages []AssignmentMessage `json:"messages,omitempty"`
	Notice   string              `json:"notice,omitempty"`
	Undo     string              `json:"undo,omitempty"`
}

type AssignmentChoice struct {
	Scope    string   `json:"scope"`
	Value    string   `json:"value"`
	IDs      []string `json:"ids"`
	Snapshot string   `json:"snapshot"`
	Conflict string   `json:"conflict,omitempty"`
	Existing bool     `json:"existing,omitempty"`
}

type AssignmentMessage struct {
	ID      string `json:"id"`
	Subject string `json:"subject"`
	Sender  string `json:"sender"`
	Project string `json:"project"`
}

type assignmentUndo struct {
	Reader, Revision, Name, Sender, Domain string
	Previous                               map[string]string
}

func (s *Store) assignments(tx *bolt.Tx) (map[string]string, error) {
	a := map[string]string{}
	err := s.get(tx, state, assignmentKey, &a)
	if errors.Is(err, ErrMissing) {
		err = nil
	}
	return a, err
}

// Drop references to deleted projects and expired captures. Reusing a project
// name must not resurrect a previous project's manual assignments.
func (s *Store) forgetAssignments(tx *bolt.Tx, name string) error {
	a, err := s.assignments(tx)
	if err != nil {
		return err
	}
	n := len(a)
	maps.DeleteFunc(a, func(id, p string) bool {
		if name != "" {
			return p == name
		}
		return tx.Bucket([]byte(summaries)).Get([]byte(id)) == nil
	})
	if len(a) == n {
		return nil
	}
	if err = s.put(tx, state, assignmentKey, a); err != nil {
		return err
	}
	return s.put(tx, state, "projectRevision", Random(16))
}

func senderDomain(address string) string {
	if at := strings.LastIndexByte(address, '@'); at >= 0 {
		return address[at+1:]
	}
	return ""
}

// Public suffixes include private hosting boundaries, e.g. github.io.
// A mailbox host is not an organisation just because it owns a domain.
func provider(domain string) string {
	if _, valid := normalizeHost(domain); !valid || net.ParseIP(domain) != nil {
		return ""
	}
	root, err := publicsuffix.EffectiveTLDPlusOne(domain)
	if err != nil || sharedHost(root) || sharedHost(domain) {
		return ""
	}
	return root
}

func sharedHost(host string) bool {
	switch host {
	case "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com",
		"yahoo.com", "ymail.com", "rocketmail.com", "icloud.com", "me.com", "mac.com", "aol.com",
		"protonmail.com", "proton.me", "pm.me", "fastmail.com", "hey.com", "gmx.com", "gmx.de",
		"mail.com", "zoho.com", "qq.com", "163.com", "yandex.com", "yandex.ru", "outlook.office.com",
		"onmicrosoft.com", "privaterelay.appleid.com", "amazonses.com", "sendgrid.net", "mailgun.org", "resend.dev":
		return true
	}
	return strings.HasPrefix(host, "yahoo.") || strings.HasPrefix(host, "hotmail.") ||
		strings.HasPrefix(host, "outlook.") || strings.HasSuffix(host, ".onmicrosoft.com")
}

func normalizeRuleDomain(raw string) (string, bool) {
	value := strings.TrimPrefix(strings.TrimSpace(raw), "@")
	if root, ok := strings.CutPrefix(value, "*."); ok {
		host, valid := normalizeHost(root)
		return "*." + host, valid && provider(host) == host
	}
	return normalizeHost(value)
}

func (c AssignmentChoice) matches(sender string) bool {
	switch c.Scope {
	case "sender":
		return sender == c.Value
	case "domain":
		return senderDomain(sender) == c.Value
	case "provider":
		return provider(senderDomain(sender)) == c.Value
	}
	return false
}

func (c AssignmentChoice) domainRule() string {
	if c.Scope == "provider" {
		return "*." + c.Value
	}
	return c.Value
}

// Do not take ownership of a different project's rule, even when the
// narrower rule has no retained messages at the moment.
func (c *AssignmentChoice) checkRules(r rules, name string) {
	if c.Scope == "selected" {
		return
	}
	if c.Scope == "sender" {
		c.Existing = r.senders[c.Value] == name
	} else {
		c.Existing = r.domains[c.domainRule()] == name
	}
	for _, key := range slices.Sorted(maps.Keys(r.senders)) {
		if owner := r.senders[key]; owner != name && c.matches(key) {
			c.Conflict = owner
			return
		}
	}
	domain := c.Value
	if c.Scope == "sender" {
		domain = senderDomain(domain)
	}
	for _, key := range slices.Sorted(maps.Keys(r.domains)) {
		owner := r.domains[key]
		if owner == name {
			continue
		}
		if key == domain || key == "*."+provider(domain) || c.Scope == "provider" && provider(key) == domain {
			c.Conflict = owner
			return
		}
	}
}

func fixedProject(m *model.Message) bool {
	return m.Run != "" || m.ProjectHeader || m.Project != "" && m.Project != "Unsorted"
}

func (s *Store) previewAssignments(tx *bolt.Tx, in Assignment, r rules, revision string) (AssignmentPreview, error) {
	var out AssignmentPreview
	if len(in.IDs) == 0 || len(in.IDs) > MaxActionIDs {
		return out, invalid("select between 1 and %d emails", MaxActionIDs)
	}
	if _, ok := r.projects[in.Name]; !ok || r.settings[in.Name].Archived {
		return out, ErrProjectChanged
	}
	ids := map[string]bool{}
	cutoff := s.now().Add(-s.Retention())
	var sender, domain, root string
	var picked []model.Message
	for _, id := range in.IDs {
		if ids[id] {
			continue
		}
		var m model.Message
		err := s.get(tx, summaries, id, &m)
		if err != nil && !errors.Is(err, ErrMissing) {
			return out, err
		}
		if err != nil || !m.CapturedAt.After(cutoff) || hidden(markOf(tx, []byte(id))) {
			return out, ErrStaleAction
		}
		if fixedProject(&m) {
			return out, invalid("mail from test runs, project headers or dedicated SMTP ports stays in its original project")
		}
		r.route(&m)
		d := senderDomain(m.ProjectSender)
		if len(ids) == 0 {
			sender, domain, root = m.ProjectSender, d, provider(d)
		} else {
			if sender != m.ProjectSender {
				sender = ""
			}
			if domain != d {
				domain = ""
			}
			if root != provider(d) {
				root = ""
			}
		}
		ids[id] = true
		picked = append(picked, m)
	}
	add := func(scope, value string) {
		out.Choices = append(out.Choices, AssignmentChoice{Scope: scope, Value: value, IDs: []string{}})
	}
	add("selected", "")
	// Option-drag never needs a mailbox scan.
	if !in.SelectedOnly && in.Scope != "selected" {
		if _, ok := normalizeAddress(sender); ok {
			add("sender", sender)
		}
		if root != "" {
			if domain != "" {
				add("domain", domain)
			}
			add("provider", root)
		} else if domain != "" {
			out.Notice = "Shared or unrecognised mail host. Choose the selected mail or an exact address."
		} else if len(ids) > 1 {
			out.Notice = "These emails have different providers. Only the selection will move."
		}
	}
	include := func(m *model.Message) error {
		if m.Project == in.Name {
			return nil
		}
		matched := false
		for i := range out.Choices {
			c := &out.Choices[i]
			if c.Scope == "selected" && ids[m.ID] || c.matches(m.ProjectSender) {
				if len(c.IDs) == MaxActionIDs {
					return ErrTooMany
				}
				c.IDs = append(c.IDs, m.ID)
				matched = true
			}
		}
		if matched {
			subject := m.Subject
			if len(subject) > 240 {
				subject = strings.ToValidUTF8(subject[:240], "") + "…"
			}
			out.Messages = append(out.Messages, AssignmentMessage{m.ID, subject, m.ProjectSender, m.Project})
		}
		return nil
	}
	if len(out.Choices) == 1 {
		for i := range picked {
			if err := include(&picked[i]); err != nil {
				return out, err
			}
		}
	} else {
		cur := tx.Bucket([]byte(summaries)).Cursor()
		for id, _ := cur.Last(); id != nil; id, _ = cur.Prev() {
			if hidden(markOf(tx, id)) {
				continue
			}
			var m model.Message
			if err := s.get(tx, summaries, string(id), &m); err != nil {
				return out, err
			}
			if !m.CapturedAt.After(cutoff) {
				break
			}
			if fixedProject(&m) {
				continue
			}
			r.route(&m)
			if err := include(&m); err != nil {
				return out, err
			}
		}
	}
	for i := range out.Choices {
		c := &out.Choices[i]
		c.checkRules(r, in.Name)
		// Selections can arrive in a different order on a second request.
		if c.Scope == "selected" {
			slices.Sort(c.IDs)
		}
		data, err := json.Marshal([]any{revision, in.Name, c.Scope, c.Value, c.IDs})
		if err != nil {
			return out, err
		}
		c.Snapshot = fmt.Sprintf("%x", sha256.Sum256(data))
	}
	return out, nil
}

// Recompute the reviewed set inside the write transaction. A concurrent
// rule edit, arrival or clear must never expand a confirmed batch silently.
func (s *Store) Assign(reader string, in Assignment) (out AssignmentPreview, err error) {
	run := s.db.View
	if in.Scope != "" || in.Undo != "" {
		run = s.db.Update
	}
	err = run(func(tx *bolt.Tx) error {
		var revision string
		if e := s.get(tx, state, "projectRevision", &revision); e != nil && !errors.Is(e, ErrMissing) {
			return e
		}
		r, e := s.rules(tx)
		if e != nil {
			return e
		}
		if in.Undo != "" {
			if in.Undo != revision {
				return ErrProjectChanged
			}
			var undo assignmentUndo
			if e = s.get(tx, state, undoKey, &undo); e != nil && !errors.Is(e, ErrMissing) {
				return e
			}
			if undo.Reader != reader || undo.Revision != revision {
				return ErrProjectChanged
			}
			for id, previous := range undo.Previous {
				if previous == "" || tx.Bucket([]byte(summaries)).Get([]byte(id)) == nil {
					delete(r.manual, id)
				} else {
					r.manual[id] = previous
				}
			}
			if e = s.changeRule(tx, r.projects, undo, true); e != nil {
				return e
			}
			if e = tx.Bucket([]byte(state)).Delete([]byte(undoKey)); e != nil {
				return e
			}
			revision = Random(16)
		} else {
			plan, e := s.previewAssignments(tx, in, r, revision)
			if e != nil {
				return e
			}
			if in.Scope == "" {
				out = plan
				return nil
			}
			idx := slices.IndexFunc(plan.Choices, func(c AssignmentChoice) bool { return c.Scope == in.Scope })
			if idx < 0 {
				return invalid("choose an available assignment option")
			}
			c := plan.Choices[idx]
			if c.Snapshot != in.Snapshot {
				return ErrStaleAction
			}
			if in.Future && (c.Scope == "selected" || c.Conflict != "" || c.Existing) {
				return invalid("this selection cannot create a rule, check the other project's rules first")
			}
			if len(c.IDs) == 0 && !in.Future {
				return invalid("these emails already belong to this project")
			}
			revision = Random(16)
			undo := assignmentUndo{Reader: reader, Revision: revision, Name: in.Name, Previous: map[string]string{}}
			for _, id := range c.IDs {
				undo.Previous[id] = r.manual[id]
				if in.Future {
					delete(r.manual, id)
				} else {
					r.manual[id] = in.Name
				}
			}
			if len(r.manual) > MaxActionIDs {
				return ErrTooMany
			}
			if in.Future {
				if c.Scope == "sender" {
					undo.Sender = c.Value
				} else {
					undo.Domain = c.domainRule()
				}
				if e = s.changeRule(tx, r.projects, undo, false); e != nil {
					return e
				}
			}
			if e = s.put(tx, state, undoKey, undo); e != nil {
				return e
			}
			out.Undo = revision
		}
		if e = s.put(tx, state, assignmentKey, r.manual); e != nil {
			return e
		}
		return s.put(tx, state, "projectRevision", revision)
	})
	return
}

func (s *Store) changeRule(tx *bolt.Tx, projects Projects, change assignmentUndo, remove bool) error {
	update := func(list []string, value string) ([]string, error) {
		if remove {
			return slices.DeleteFunc(list, func(s string) bool { return s == value }), nil
		}
		if len(list) >= maxRules {
			return nil, invalid("use up to %d entries per rule", maxRules)
		}
		return append(list, value), nil
	}
	name := change.Name
	if change.Sender != "" {
		list, err := update(projects[name], change.Sender)
		if err != nil {
			return err
		}
		slices.Sort(list)
		projects[name] = list
		return s.put(tx, state, "projects", projects)
	}
	if change.Domain != "" {
		all, err := s.settingsWithLogos(tx)
		if err != nil {
			return err
		}
		p := all[name]
		p.Domains, err = update(p.Domains, change.Domain)
		if err != nil {
			return err
		}
		all[name] = p.compact()
		return s.putSettings(tx, all)
	}
	return nil
}

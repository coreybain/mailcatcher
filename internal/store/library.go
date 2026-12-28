package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"reflect"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	bolt "go.etcd.io/bbolt"
)

const (
	MaxSettingBytes = 32 << 10
	maxSettings     = 500 // per kind
	maxSettingKey   = 512
	revisionKey     = "revision"
)

var (
	ErrInvalidSetting = errors.New("invalid setting")
	ErrSettingChanged = errors.New("This setting changed since you opened it. Refresh and try again.")
)

// Library holds shared settings that are not projects. Every reader decodes
// all of it, so a value is checked before it is saved.
type Library struct {
	Revision string                                `json:"revision"`
	Items    map[string]map[string]json.RawMessage `json:"items"`
}

// Each setting has its own record, so an edit never rewrites the others.
type setting struct {
	Kind, Key string
	Value     json.RawMessage
}

type journey struct {
	Name    string        `json:"name"`
	Project string        `json:"project"`
	Order   int           `json:"order"`
	Steps   []journeyStep `json:"steps"`
}
type journeyStep struct {
	Title    string `json:"title"`
	Template string `json:"template"`
	Times    int    `json:"times"`
	Within   int    `json:"within"`
}

var opaqueKey = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// settingKinds checks one value and returns it in its exact shape.
var settingKinds = map[string]func(key string, raw json.RawMessage) (any, error){
	"journeys":     checkJourney,
	"ignored":      checkIgnored,
	"environments": checkEnvironment,
}

func badSetting(format string, args ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrInvalidSetting}, args...)...)
}

func plainLabel(s string, max int) bool {
	return strings.TrimSpace(s) != "" && len(s) <= max && strings.IndexFunc(s, unicode.IsControl) < 0
}

func strict(raw json.RawMessage, target any) error {
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if err := d.Decode(target); err != nil || d.Decode(new(any)) != io.EOF {
		return badSetting("check the names and types of its fields")
	}
	return nil
}

func checkJourney(key string, raw json.RawMessage) (any, error) {
	var j journey
	if !opaqueKey.MatchString(key) {
		return nil, badSetting("use a random journey key of up to 64 letters, digits, dashes or underscores")
	}
	if err := strict(raw, &j); err != nil {
		return nil, err
	}
	if !plainLabel(j.Name, 128) || !plainLabel(j.Project, 128) || j.Order < 0 || j.Order > math.MaxInt32 {
		return nil, badSetting("a journey needs a name, a project and an order")
	}
	if len(j.Steps) == 0 || len(j.Steps) > 100 {
		return nil, badSetting("a journey has 1 to 100 steps")
	}
	for _, step := range j.Steps {
		if !plainLabel(step.Title, 512) || !plainLabel(step.Template, maxTemplateName) || step.Times < 0 || step.Times > 100 || step.Within < 0 || step.Within > 24*60*60 {
			return nil, badSetting("each step needs a title, a template, 0 to 100 times and up to 86400 seconds")
		}
	}
	return j, nil
}

func checkIgnored(key string, raw json.RawMessage) (any, error) {
	var v struct {
		IDs []string `json:"ids"`
	}
	if !opaqueKey.MatchString(key) {
		return nil, badSetting("use the template ID as the key")
	}
	if err := strict(raw, &v); err != nil {
		return nil, err
	}
	if v.IDs == nil {
		return nil, badSetting("list the ignored changes in ids")
	}
	seen := map[string]bool{}
	for _, id := range v.IDs {
		if !plainLabel(id, 512) || seen[id] {
			return nil, badSetting("list each ignored change once, in up to 512 bytes")
		}
		seen[id] = true
	}
	return v, nil
}

func checkEnvironment(key string, raw json.RawMessage) (any, error) {
	if key == "colors" {
		var colors map[string]string
		if err := strict(raw, &colors); err != nil {
			return nil, err
		}
		if len(colors) > 64 {
			return nil, badSetting("use up to 64 environment colors")
		}
		for name, color := range colors {
			if !plainLabel(name, 64) || !hexColor.MatchString(color) {
				return nil, badSetting("name each environment in up to 64 bytes and enter its color as #RRGGBB")
			}
		}
		return colors, nil
	}
	project, workstation, _ := strings.Cut(key, "\n")
	if !plainLabel(project, maxSettingKey) || !plainLabel(workstation, maxSettingKey) {
		return nil, badSetting("use colors, or a project and a workstation with a line break between them")
	}
	var v struct {
		Environment string `json:"environment"`
	}
	if err := strict(raw, &v); err != nil {
		return nil, err
	}
	if !plainLabel(v.Environment, 64) {
		return nil, badSetting("name the environment in up to 64 bytes")
	}
	return v, nil
}

func isNull(raw json.RawMessage) bool {
	raw = bytes.TrimSpace(raw)
	return len(raw) == 0 || bytes.Equal(raw, []byte("null"))
}

// sameJSON ignores spacing, escapes and field order. Clients encode all three
// in their own way.
func sameJSON(a, b json.RawMessage) bool {
	if isNull(a) || isNull(b) {
		return isNull(a) && isNull(b)
	}
	var values [2]any
	for i, raw := range []json.RawMessage{a, b} {
		d := json.NewDecoder(bytes.NewReader(raw))
		d.UseNumber()
		if d.Decode(&values[i]) != nil {
			return false
		}
	}
	return reflect.DeepEqual(values[0], values[1])
}

func normalizeSetting(kind, key string, raw json.RawMessage) (json.RawMessage, error) {
	if len(raw) > MaxSettingBytes {
		return nil, badSetting("use up to 32 KiB for each value")
	}
	value, err := settingKinds[kind](key, raw)
	if err != nil {
		return nil, err
	}
	exact, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	// Go fills in a missing field and accepts one in the wrong case. Another
	// reader would not.
	if !sameJSON(raw, exact) {
		return nil, badSetting("include every field, spelled exactly as documented")
	}
	if len(exact) > MaxSettingBytes {
		return nil, badSetting("use up to 32 KiB for each value")
	}
	return exact, nil
}

func (s *Store) settingKey(kind, key string) string { return kind + ":" + s.blind(kind, key) }

func (s *Store) libraryRevision(tx *bolt.Tx) (string, error) {
	var revision string
	err := s.get(tx, library, revisionKey, &revision)
	if errors.Is(err, ErrMissing) {
		err = nil
	}
	return revision, err
}

func (s *Store) LibraryRevision() (revision string, err error) {
	err = s.db.View(func(tx *bolt.Tx) error {
		revision, err = s.libraryRevision(tx)
		return err
	})
	return
}

func (s *Store) Library() (Library, error) {
	out := Library{Items: map[string]map[string]json.RawMessage{}}
	for kind := range settingKinds {
		out.Items[kind] = map[string]json.RawMessage{}
	}
	err := s.db.View(func(tx *bolt.Tx) (err error) {
		if out.Revision, err = s.libraryRevision(tx); err != nil {
			return err
		}
		return tx.Bucket([]byte(library)).ForEach(func(id, _ []byte) error {
			if string(id) == revisionKey {
				return nil
			}
			var item setting
			if err := s.get(tx, library, string(id), &item); err != nil {
				return err
			}
			if items := out.Items[item.Kind]; items != nil {
				items[item.Key] = item.Value
			}
			return nil
		})
	})
	return out, err
}

// EditLibrary saves or, with a null value, deletes one setting. The caller
// says what it last read, so two readers cannot undo each other's change.
func (s *Store) EditLibrary(kind, key string, value, previous json.RawMessage) (string, json.RawMessage, error) {
	if settingKinds[kind] == nil {
		return "", nil, ErrMissing
	}
	if key == "" || len(key) > maxSettingKey || !utf8.ValidString(key) {
		return "", nil, badSetting("use a key of up to %d bytes", maxSettingKey)
	}
	var next json.RawMessage
	if !isNull(value) {
		var err error
		if next, err = normalizeSetting(kind, key, value); err != nil {
			return "", nil, err
		}
	}
	id := s.settingKey(kind, key)
	var revision string
	err := s.db.Update(func(tx *bolt.Tx) error {
		var current setting
		err := s.get(tx, library, id, &current)
		if err != nil && !errors.Is(err, ErrMissing) {
			return err
		}
		exists := err == nil
		if !sameJSON(current.Value, previous) {
			return ErrSettingChanged
		}
		if !exists && next == nil {
			revision, err = s.libraryRevision(tx)
			return err
		}
		if next == nil {
			err = tx.Bucket([]byte(library)).Delete([]byte(id))
		} else {
			if !exists && countPrefix(tx, library, kind+":") >= maxSettings {
				return badSetting("remove one first, this service keeps up to %d", maxSettings)
			}
			err = s.put(tx, library, id, setting{kind, key, next})
		}
		if err != nil {
			return err
		}
		revision, err = s.bumpLibrary(tx)
		return err
	})
	if err != nil {
		return "", nil, err
	}
	return revision, next, nil
}

func (s *Store) bumpLibrary(tx *bolt.Tx) (string, error) {
	revision := Random(16)
	return revision, s.put(tx, library, revisionKey, revision)
}

// forgetIgnored drops the ignored changes of a template that no longer exists.
func (s *Store) forgetIgnored(tx *bolt.Tx, template string) error {
	id := []byte(s.settingKey("ignored", template))
	if tx.Bucket([]byte(library)).Get(id) == nil {
		return nil
	}
	if err := tx.Bucket([]byte(library)).Delete(id); err != nil {
		return err
	}
	_, err := s.bumpLibrary(tx)
	return err
}

func prefixed(tx *bolt.Tx, bucket, prefix string, each func(key, value []byte)) {
	cur := tx.Bucket([]byte(bucket)).Cursor()
	for k, v := cur.Seek([]byte(prefix)); k != nil && bytes.HasPrefix(k, []byte(prefix)); k, v = cur.Next() {
		each(k, v)
	}
}

func countPrefix(tx *bolt.Tx, bucket, prefix string) (n int) {
	prefixed(tx, bucket, prefix, func(_, _ []byte) { n++ })
	return n
}

package store

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"net/mail"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"

	bolt "go.etcd.io/bbolt"
	"mailcatcher/internal/model"
)

const (
	MinProjectPort = 1024
	MaxProjectPort = 65535

	maxProjects   = 256
	maxRules      = 256
	maxLogoBytes  = 64 << 10
	maxLogoSide   = 2048
	maxLogosTotal = 2 << 20
	wrongLogo     = "use a PNG or JPEG logo up to 64 KiB and 2048 pixels per side"
)

// ProjectSettings are the optional fields of a saved project. Zero values
// inherit the service defaults and are left out of the JSON.
type ProjectSettings struct {
	DisplayName      string   `json:"displayName,omitempty"`
	Icon             string   `json:"icon,omitempty"`
	Color            string   `json:"color,omitempty"`
	Logo             string   `json:"logo,omitempty"`
	Domains          []string `json:"domains,omitempty"`
	Recipients       []string `json:"recipients,omitempty"`
	Keywords         []string `json:"keywords,omitempty"`
	AutoTags         []string `json:"autoTags,omitempty"`
	Environment      string   `json:"environment,omitempty"`
	ExpectedSender   string   `json:"expectedSender,omitempty"`
	ExpectedLinkHost string   `json:"expectedLinkHost,omitempty"`
	RetentionHours   int      `json:"retentionHours,omitempty"`
	Archived         bool     `json:"archived,omitempty"`
	SMTPPort         int      `json:"smtpPort,omitempty"`
}

type Settings map[string]ProjectSettings

func (p ProjectSettings) empty() bool { return reflect.DeepEqual(p, ProjectSettings{}) }

// same treats null, missing and empty lists alike, as clients can send any.
func (p ProjectSettings) same(other ProjectSettings) bool {
	return reflect.DeepEqual(p.compact(), other.compact())
}

func (p ProjectSettings) compact() ProjectSettings {
	for _, list := range []*[]string{&p.Domains, &p.Recipients, &p.Keywords, &p.AutoTags} {
		if len(*list) == 0 {
			*list = nil
		}
	}
	return p
}

var (
	iconName = regexp.MustCompile(`^[a-z0-9]+(\.[a-z0-9]+)*$`)
	hexColor = regexp.MustCompile(`^#[0-9A-Fa-f]{6}$`)
	hostName = regexp.MustCompile(`^[\p{L}\p{N}]([\p{L}\p{N}.-]*[\p{L}\p{N}])?$`)
)

func invalid(format string, args ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrInvalidProject}, args...)...)
}

func normalizeAddress(raw string) (string, bool) {
	address := strings.ToLower(strings.TrimSpace(raw))
	a, err := mail.ParseAddress(address)
	return address, err == nil && a.Address == address && len(address) <= 254 && strings.IndexFunc(address, unicode.IsControl) < 0
}

func normalizeHost(raw string) (string, bool) {
	host := strings.ToLower(strings.TrimSpace(raw))
	return host, len(host) <= 253 && !strings.Contains(host, "..") && hostName.MatchString(host)
}

// normalizeList drops blanks and duplicates and keeps the order. Keyword
// order decides which project wins, so sorting would change the rules.
func normalizeList(list []string, problem string, normalize func(string) (string, bool)) ([]string, error) {
	var out []string
	for _, raw := range list {
		if strings.TrimSpace(raw) == "" {
			continue
		}
		value, ok := normalize(raw)
		if !ok {
			return nil, invalid("%s", problem)
		}
		if !slices.Contains(out, value) {
			out = append(out, value)
		}
		if len(out) > maxRules {
			return nil, invalid("use up to %d entries in each rule", maxRules)
		}
	}
	return out, nil
}

func checkLogo(encoded string) error {
	if len(encoded) > base64.StdEncoding.EncodedLen(maxLogoBytes) {
		return invalid("%s", wrongLogo)
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(raw) > maxLogoBytes || strings.ContainsAny(encoded, "\r\n") {
		return invalid("%s", wrongLogo)
	}
	// Every reader decodes this image. Bound its dimensions as well as its size.
	config, format, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil || format != "png" && format != "jpeg" || config.Width < 1 || config.Height < 1 || config.Width > maxLogoSide || config.Height > maxLogoSide {
		return invalid("%s", wrongLogo)
	}
	return nil
}

func (p ProjectSettings) normalize() (ProjectSettings, error) {
	for _, field := range []struct {
		value *string
		max   int
		name  string
	}{{&p.DisplayName, 128, "display name"}, {&p.Environment, 64, "environment"}} {
		*field.value = strings.TrimSpace(*field.value)
		if len(*field.value) > field.max || strings.IndexFunc(*field.value, unicode.IsControl) >= 0 {
			return p, invalid("use a %s up to %d bytes", field.name, field.max)
		}
	}
	if p.Icon != "" && (len(p.Icon) > 64 || !iconName.MatchString(p.Icon)) {
		return p, invalid("use an SF Symbols name for the icon")
	}
	if p.Color != "" && !hexColor.MatchString(p.Color) {
		return p, invalid("enter the color as #RRGGBB")
	}
	if p.Logo != "" {
		if err := checkLogo(p.Logo); err != nil {
			return p, err
		}
	}
	var err error
	if p.Domains, err = normalizeList(p.Domains, "enter each domain like example.test", normalizeRuleDomain); err != nil {
		return p, err
	}
	if p.Recipients, err = normalizeList(p.Recipients, "enter each recipient as an email address, like team@example.test", normalizeAddress); err != nil {
		return p, err
	}
	if p.Keywords, err = normalizeList(p.Keywords, "use keywords up to 128 bytes", func(raw string) (string, bool) {
		word := strings.ToLower(strings.TrimSpace(raw))
		return word, len(word) <= 128 && strings.IndexFunc(word, unicode.IsControl) < 0
	}); err != nil {
		return p, err
	}
	if p.AutoTags, err = model.NormalizeTags(p.AutoTags); err != nil {
		return p, invalid("%v", err)
	}
	if strings.TrimSpace(p.ExpectedSender) == "" {
		p.ExpectedSender = ""
	} else if address, ok := normalizeAddress(p.ExpectedSender); ok {
		p.ExpectedSender = address
	} else {
		return p, invalid("enter the expected sender as an email address")
	}
	if strings.TrimSpace(p.ExpectedLinkHost) == "" {
		p.ExpectedLinkHost = ""
	} else if host, ok := normalizeHost(p.ExpectedLinkHost); ok {
		p.ExpectedLinkHost = host
	} else {
		return p, invalid("enter the expected link host like staging.example.test")
	}
	if p.RetentionHours < 0 {
		return p, invalid("use 0 or more hours of retention")
	}
	if p.SMTPPort != 0 && (p.SMTPPort < MinProjectPort || p.SMTPPort > MaxProjectPort) {
		return p, invalid("use an SMTP port from %d to %d", MinProjectPort, MaxProjectPort)
	}
	return p.compact(), nil
}

const (
	settingsKey = "project-settings"
	logosKey    = "project-logos"
)

// Logos are stored apart so that sorting an inbox never has to decrypt them.
func (s *Store) settings(tx *bolt.Tx) (Settings, error) {
	settings := Settings{}
	if err := s.get(tx, state, settingsKey, &settings); err != nil && !errors.Is(err, ErrMissing) {
		return nil, err
	}
	return settings, nil
}

func (s *Store) settingsWithLogos(tx *bolt.Tx) (Settings, error) {
	settings, err := s.settings(tx)
	if err != nil {
		return nil, err
	}
	logos := map[string]string{}
	if err := s.get(tx, state, logosKey, &logos); err != nil && !errors.Is(err, ErrMissing) {
		return nil, err
	}
	for name, logo := range logos {
		p := settings[name]
		p.Logo = logo
		settings[name] = p
	}
	return settings, nil
}

func (s *Store) putSettings(tx *bolt.Tx, settings Settings) error {
	plain, logos, total := Settings{}, map[string]string{}, 0
	for name, p := range settings {
		if p.Logo != "" {
			logos[name] = p.Logo
			total += base64.StdEncoding.DecodedLen(len(p.Logo))
			p.Logo = ""
		}
		if !p.empty() {
			plain[name] = p
		}
	}
	if total > maxLogosTotal {
		return invalid("project logos can use up to 2 MiB in total, choose a smaller logo")
	}
	if err := s.put(tx, state, settingsKey, plain); err != nil {
		return err
	}
	return s.put(tx, state, logosKey, logos)
}

// checkSettings compares one project with the others and with its own saved
// settings. The caller has already normalized next.
func (s *Store) checkSettings(name string, current, next ProjectSettings, all Settings) error {
	// A service can restart with a shorter window. Only reject a new value, so
	// the rest of the project stays editable.
	if next.RetentionHours != current.RetentionHours && time.Duration(next.RetentionHours) > s.Retention()/time.Hour {
		return invalid("this service keeps mail for %s, choose a shorter project retention", s.Retention())
	}
	for other, p := range all {
		if other == name {
			continue
		}
		if next.SMTPPort != 0 && p.SMTPPort == next.SMTPPort {
			return invalid("%s already uses SMTP port %d", other, next.SMTPPort)
		}
		for _, pair := range [][2][]string{{next.Domains, p.Domains}, {next.Recipients, p.Recipients}} {
			for _, value := range pair[0] {
				if slices.Contains(pair[1], value) {
					return invalid("remove %s from %s first", value, other)
				}
			}
		}
	}
	return nil
}

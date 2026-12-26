package model

import (
	"errors"
	"strings"
	"unicode"
)

func NormalizeTags(tags []string) ([]string, error) {
	out := make([]string, 0)
	seen := map[string]bool{}
	for _, raw := range tags {
		tag := strings.ToLower(strings.TrimSpace(raw))
		if tag == "" || seen[tag] {
			continue
		}
		if len(tag) > 64 || len(out) >= 32 || strings.IndexFunc(tag, unicode.IsControl) >= 0 {
			return nil, errors.New("use at most 32 tags of up to 64 bytes each, with no control characters")
		}
		seen[tag] = true
		out = append(out, tag)
	}
	return out, nil
}

package main

import (
	"errors"
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"

	"mailcatcher/internal/update"
)

// The same Markdown can be pasted into the GitHub release without showing
// the optional SF Symbol hints. Only the highlights go into the signed feed.
var bullet = regexp.MustCompile(`^- \*\*([^*]+)\*\* +(.+?)(?: +<!-- ([a-z0-9.]+) -->)?$`)

func readHighlights(path string) ([]update.Highlight, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil // Releases without notes still support older clients.
	}
	if err != nil {
		return nil, err
	}
	var items []update.Highlight
	inSection := false
	for i, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(raw)
		if !inSection {
			inSection = line == "## Highlights"
			continue
		}
		if strings.HasPrefix(line, "#") {
			break
		}
		if line == "" {
			continue
		}
		m := bullet.FindStringSubmatch(line)
		if m == nil || strings.Contains(m[2], "<!--") {
			return nil, fmt.Errorf("%s:%d: expected - **Title** Description. <!-- symbol -->", path, i+1)
		}
		item := update.Highlight{Title: strings.TrimSpace(m[1]), Detail: strings.TrimSpace(m[2]), Symbol: m[3]}
		if item.Title == "" || item.Detail == "" || utf8.RuneCountInString(item.Title) > 40 ||
			utf8.RuneCountInString(item.Detail) > 110 || len(item.Symbol) > 64 {
			return nil, fmt.Errorf("%s:%d: use a title of 1–40 characters, a description of 1–110 and an optional symbol of at most 64", path, i+1)
		}
		for _, previous := range items {
			if item.Title == previous.Title {
				return nil, fmt.Errorf("%s:%d: duplicate highlight %q", path, i+1, item.Title)
			}
		}
		items = append(items, item)
	}
	if len(items) < 1 || len(items) > 3 {
		return nil, fmt.Errorf("%s: include one to three bullets under ## Highlights", path)
	}
	return items, nil
}

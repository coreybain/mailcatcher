package agent

import (
	"context"
	"errors"
	"fmt"
	"html"
	"maps"
	"net/url"
	"path"
	"slices"
	"strconv"
	"strings"
	"time"

	"mailcatcher/internal/model"
)

const defaultTimeout = 30 * time.Second

type checks struct {
	Contains   string `json:"contains"`
	Links      *int   `json:"links"`
	PlainText  bool   `json:"plainText"`
	HTTPSOnly  bool   `json:"httpsOnly"`
	Attachment string `json:"attachment"`
	MaxSize    string `json:"maxSize"`
}

// parseSize reads a size the way results print it, so KB means 1,000 bytes.
func parseSize(value string) (int64, error) {
	number := strings.TrimRight(value, "BKMibkm")
	scale, known := map[string]float64{"": 1, "b": 1, "kb": 1e3, "mb": 1e6, "kib": 1 << 10, "mib": 1 << 20}[strings.ToLower(value[len(number):])]
	n, err := strconv.ParseFloat(strings.TrimSpace(number), 64)
	if !known || err != nil || !(n*scale >= 1 && n*scale <= 1<<40) {
		return 0, errors.New("write the largest size as a number with KB or MB, like 60KB")
	}
	return int64(n * scale), nil
}

func (c checks) validate() error {
	if c.Links != nil && *c.Links < 0 {
		return errors.New("link count and timeout must be nonnegative")
	}
	if _, err := path.Match(c.Attachment, ""); err != nil {
		return errors.New("attachment must be a file name pattern, like invoice-*.pdf")
	}
	if c.MaxSize != "" {
		_, err := parseSize(c.MaxSize)
		return err
	}
	return nil
}

type options struct {
	filter
	checks
	ID       string   `json:"id"`
	Variants []string `json:"variants"`
	FailOn   string   `json:"failOn"`
	Design   bool     `json:"design"`
	timeout  time.Duration
}

// Results deliberately exclude message text, recipients, links and expected values.
type summary struct {
	Message    string   `json:"message"`
	Tags       []string `json:"tags"`
	Experiment string   `json:"experiment,omitempty"`
	Size       int64    `json:"size"`
	SMTPMillis int64    `json:"smtpMillis"`
}

// Tags and experiment names can come from the sending application. Guard
// against accidentally copying a link or the run token into test output.
func (r run) label(value string) string {
	if strings.Contains(value, "://") || strings.Contains(strings.ToLower(value), strings.ToLower(r.token)) {
		return "[redacted]"
	}
	return value
}

func (r run) summarize(m model.Message) summary {
	tags := make([]string, len(m.Tags))
	for i, tag := range m.Tags {
		tags[i] = r.label(tag)
	}
	return summary{m.ID, tags, r.label(m.Experiment), m.Size, m.SMTPMillis}
}

type inspection struct {
	Available     bool `json:"available"`
	PlainText     bool `json:"plainText"`
	Links         int  `json:"links"`
	LinksComplete bool `json:"linksComplete"`
	Passed        int  `json:"passed"`
	Warnings      int  `json:"warnings"`
	Errors        int  `json:"errors"`
	Unchecked     int  `json:"unchecked"`
	// Uncounted accessibility, privacy and staging link findings are listed below, but only
	// --design includes them in the totals and in --fail-on.
	Uncounted int             `json:"uncounted,omitempty"`
	Findings  []model.Finding `json:"findings"`
}

type report struct {
	summary
	Variant    string      `json:"variant,omitempty"`
	Assertions int         `json:"assertions"`
	Failed     []string    `json:"failed"`
	Inspection *inspection `json:"inspection,omitempty"`
}

type variantResult struct {
	report
	OK bool `json:"ok"`
}

type result struct {
	Run string `json:"run"`
	OK  bool   `json:"ok"`
	*report
	Matched  bool            `json:"matched,omitempty"`
	Messages *[]summary      `json:"messages,omitempty"`
	Limited  bool            `json:"limited,omitempty"`
	Variants []variantResult `json:"variants,omitempty"`
}

// measured keeps the figures that help fix a finding. Any other detail could
// quote the message.
func measured(detail map[string]string) map[string]string {
	kept := maps.Clone(detail)
	maps.DeleteFunc(kept, func(key, _ string) bool {
		return !slices.Contains([]string{"ratio", "color", "background", "suggested", "size"}, key)
	})
	return kept
}

func (r run) evaluate(m model.Message, c checks, design bool) report {
	rep := report{summary: r.summarize(m), Failed: []string{}}
	assert := func(name string, passed bool) {
		rep.Assertions++
		if !passed {
			rep.Failed = append(rep.Failed, name)
		}
	}
	if c.Contains != "" {
		assert("contains", strings.Contains(m.Text, c.Contains) || strings.Contains(html.UnescapeString(m.HTML), c.Contains))
	}
	in := &inspection{
		PlainText:     strings.TrimSpace(m.Text) != "",
		LinksComplete: true,
		Findings:      make([]model.Finding, 0, len(m.Findings)),
	}
	for _, f := range m.Findings {
		// The inspector omits unsupported targets. A partial list cannot
		// establish an exact count or prove that every link uses HTTPS.
		switch f.Rule {
		case "link.unsupported", "link.limit", "inspection.incomplete", "inspection.limit":
			in.LinksComplete = false
		}
		switch {
		case !design && !model.CountsByDefault(f.Rule):
			if f.Severity == "warning" || f.Severity == "error" {
				in.Uncounted++
			}
		case f.Severity == "passed":
			in.Passed++
		case f.Severity == "warning":
			in.Warnings++
		case f.Severity == "error":
			in.Errors++
		default:
			in.Unchecked++
		}
		f.Location, f.Message, f.Fix = r.label(f.Location), r.label(f.Message), r.label(f.Fix)
		f.Detail = measured(f.Detail)
		in.Findings = append(in.Findings, f)
	}
	links := make(map[string]bool)
	for _, target := range m.Links {
		links[target] = true
	}
	in.Links = len(links)
	if c.Links != nil {
		assert("links", in.LinksComplete && in.Links == *c.Links)
	}
	if c.HTTPSOnly {
		secure := in.LinksComplete
		for target := range links {
			u, err := url.Parse(target)
			if err != nil || u.Scheme != "https" || u.Hostname() == "" {
				secure = false
				break
			}
		}
		assert("httpsOnly", secure)
	}
	if c.PlainText {
		assert("plainText", in.PlainText)
	}
	if c.Attachment != "" {
		assert("attachment", slices.ContainsFunc(m.Attachments, func(a model.Attachment) bool {
			matched, _ := path.Match(c.Attachment, a.Name)
			return matched
		}))
	}
	if c.MaxSize != "" {
		limit, err := parseSize(c.MaxSize)
		assert("maxSize", err == nil && m.Size <= limit)
	}
	in.Available = in.Passed+in.Warnings+in.Errors > 0
	rep.Inspection = in
	return rep
}

func (rep report) ok(failOn string, inspecting bool) bool {
	in := rep.Inspection
	if len(rep.Failed) > 0 || !in.Available && (inspecting || failOn != "") {
		return false
	}
	return !(failOn != "" && in.Errors > 0 || failOn == "warning" && in.Warnings > 0)
}

func (r run) execute(ctx context.Context, command string, o options) (result, error) {
	res := result{Run: r.id, OK: true}
	var err error
	if o.Tags, err = normalize(o.Tags); err != nil {
		return result{}, err
	}
	if o.timeout < 0 {
		return result{}, errors.New("link count and timeout must be nonnegative")
	}
	if err := o.checks.validate(); err != nil {
		return result{}, err
	}
	if o.FailOn != "" && o.FailOn != "error" && o.FailOn != "warning" {
		return result{}, errors.New("failOn must be error or warning")
	}
	switch command {
	case "list":
		page, limited, err := r.list(ctx, o.filter)
		if err != nil {
			return result{}, err
		}
		matches := make([]summary, 0, len(page))
		for _, m := range page {
			matches = append(matches, r.summarize(m))
		}
		res.Messages, res.Limited = &matches, limited
	case "wait", "compare":
		if command == "compare" {
			if strings.TrimSpace(o.Experiment) == "" || len(o.Variants) != 2 {
				return result{}, errors.New("compare requires an experiment and exactly two variant tags")
			}
			o.Variants, err = normalize(o.Variants)
			if err != nil || len(o.Variants) != 2 {
				return result{}, errors.New("use two distinct, valid variant tags")
			}
		}
		selected, err := r.wait(ctx, o)
		if err != nil {
			return result{}, err
		}
		if command == "wait" {
			res.Matched = true
			res.report = &report{summary: r.summarize(selected[0]), Failed: []string{}}
			break
		}
		for i, match := range selected {
			m, err := r.message(ctx, match.ID, nil)
			if err != nil {
				return result{}, err
			}
			if !o.matches(&m) || !slices.Equal(match.Tags, m.Tags) {
				return result{}, errors.New("tags or selection changed during comparison, retry the comparison")
			}
			rep := r.evaluate(m, o.checks, o.Design)
			rep.Variant = r.label(o.Variants[i])
			ok := rep.ok(o.FailOn, false)
			res.Variants = append(res.Variants, variantResult{rep, ok})
			res.OK = res.OK && ok
		}
	case "tag", "inspect", "check":
		if command == "check" && o.checks == (checks{}) && o.FailOn == "" {
			return result{}, errors.New("specify at least one assertion or inspection threshold")
		}
		var replacement []string
		if command == "tag" {
			replacement = o.Tags
		}
		m, err := r.message(ctx, o.ID, replacement)
		if err != nil {
			return result{}, err
		}
		if command == "tag" {
			res.report = &report{summary: r.summarize(m), Failed: []string{}}
			break
		}
		rep := r.evaluate(m, o.checks, o.Design)
		res.OK = rep.ok(o.FailOn, command == "inspect")
		res.report = &rep
	default:
		return result{}, errors.New("unknown mail command")
	}
	return res, nil
}

// Query the entire run on every poll. No timestamp or event subscription can
// lose a capture between starting the test and asking for its mail.
func (r run) wait(ctx context.Context, o options) ([]model.Message, error) {
	if o.timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, o.timeout)
		defer cancel()
	}
	interval := min(150*time.Millisecond, max(5*time.Millisecond, o.timeout/10))
	tick := time.NewTicker(interval)
	defer tick.Stop()
	missing := "mail"
	for {
		page, limited, err := r.list(ctx, o.filter)
		if err != nil {
			if errors.Is(err, context.DeadlineExceeded) {
				return nil, fmt.Errorf("timed out waiting for %s", missing)
			}
			return nil, err
		}
		if limited {
			return nil, errors.New("cannot verify a unique match at the 500-message limit, narrow the search with tags or experiment")
		}
		selected, absent, err := selectMail(page, o.Variants)
		if err != nil || absent == "" {
			return selected, err
		}
		missing = absent
		if o.timeout == 0 {
			return nil, fmt.Errorf("no matching %s in this run", missing)
		}
		select {
		case <-ctx.Done():
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				return nil, fmt.Errorf("timed out waiting for %s", missing)
			}
			return nil, ctx.Err()
		case <-tick.C:
		}
	}
}

// Select both variants from one snapshot. While waiting for B, A can become
// ambiguous or disappear, so never carry over a match from an earlier poll.
func selectMail(page []model.Message, variants []string) ([]model.Message, string, error) {
	if len(variants) == 0 {
		switch len(page) {
		case 0:
			return nil, "mail", nil
		case 1:
			return page, "", nil
		default:
			return nil, "", fmt.Errorf("multiple matching messages (%d), narrow the search", len(page))
		}
	}
	pair := make([]model.Message, 2)
	var absent []string
	for i, tag := range variants {
		label := []string{"variant A", "variant B"}[i]
		for j := range page {
			if hasTag(&page[j], tag) {
				if pair[i].ID != "" {
					return nil, "", fmt.Errorf("multiple matching messages for %s", label)
				}
				pair[i] = page[j]
			}
		}
		if pair[i].ID == "" {
			absent = append(absent, label)
		}
	}
	if len(absent) > 0 {
		return nil, strings.Join(absent, " and "), nil
	}
	if pair[0].ID == pair[1].ID {
		return nil, "", errors.New("both variants matched the same message, use two distinct captures")
	}
	return pair, "", nil
}

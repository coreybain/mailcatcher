package model

import "strings"

// CountsByDefault reports whether a finding can fail a test that asks only for
// warnings or errors. Design, privacy and staging link rules came later, so they
// count only when the caller asks for them and older tests keep their result.
func CountsByDefault(rule string) bool {
	return !strings.HasPrefix(rule, "a11y.") && !strings.HasPrefix(rule, "privacy.") && rule != "link.staging"
}

// Package update verifies releases for both the desktop app and boot services.
// The trusted repository and public key are pinned when the binaries are built.
package update

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"regexp"
	"runtime"
	"strconv"
	"strings"
)

var (
	Version    = "0.3.0"
	Repository string
	PublicKey  string
)

const MacAsset = "Mailcatcher-macOS-arm64.zip"
const Metadata = "mailcatcher-update.json"

func BinaryName() string { return "mcatch-" + runtime.GOOS + "-" + runtime.GOARCH }

var repoPattern = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/[a-zA-Z0-9_.-]{1,100}$`)

func ValidRepository(name string) bool {
	return repoPattern.MatchString(name) && !strings.HasSuffix(name, "/..") && !strings.HasSuffix(name, "/.")
}

// Only stable, canonical x.y.z versions are eligible for unattended installation.
func parseVersion(v string) ([3]uint64, bool) {
	var result [3]uint64
	fields := strings.Split(v, ".")
	if len(fields) != 3 {
		return result, false
	}
	for i, f := range fields {
		n, err := strconv.ParseUint(f, 10, 32)
		if err != nil || strconv.FormatUint(n, 10) != f {
			return result, false
		}
		result[i] = n
	}
	return result, true
}

func ValidVersion(v string) bool {
	_, ok := parseVersion(v)
	return ok
}

func Newer(candidate, current string) bool {
	a, ok := parseVersion(candidate)
	b, valid := parseVersion(current)
	if !ok || !valid {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return a[i] > b[i]
		}
	}
	return false
}

func Configured() bool {
	key, err := base64.StdEncoding.Strict().DecodeString(PublicKey)
	return err == nil && len(key) == ed25519.PublicKeySize && ValidRepository(Repository) && ValidVersion(Version)
}

type Release struct {
	Version    string
	Available  bool
	Highlights []Highlight
	name       string
	asset      Asset
	envelope   []byte
}

var ErrDisabled = errors.New("updates require a build with a GitHub repository and a release verification key")

func Check(ctx context.Context, assetName string) (*Release, error) {
	if !Configured() {
		return nil, ErrDisabled
	}
	data, err := latest(ctx)
	if err != nil {
		return nil, err
	}
	return verify(data, assetName)
}

// Size lets a caller show how much of the download has arrived.
func (r *Release) Size() int64 { return r.asset.Size }

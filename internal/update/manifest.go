package update

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

const maxManifest = 64 << 10
const maxAsset = 512 << 20

// Envelope authenticates the exact manifest bytes, including the repository,
// version, file names, lengths and digests. The feed cannot supply a new key.
type Envelope struct {
	Manifest  json.RawMessage `json:"manifest"`
	Signature []byte          `json:"signature"`
}

type Manifest struct {
	Format     int              `json:"format"`
	Repository string           `json:"repository"`
	Version    string           `json:"version"`
	Assets     map[string]Asset `json:"assets"`
	Highlights []Highlight      `json:"highlights,omitempty"`
}

type Highlight struct {
	Title  string `json:"title"`
	Detail string `json:"detail"`
	Symbol string `json:"symbol,omitempty"`
}

type Asset struct {
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

func Files() []string {
	return []string{MacAsset, "mcatch-darwin-arm64", "mcatch-darwin-amd64", "mcatch-linux-arm64", "mcatch-linux-amd64"}
}

func Digest(in io.Reader) (Asset, error) {
	h := sha256.New()
	size, err := io.Copy(h, io.LimitReader(in, maxAsset+1))
	if err != nil {
		return Asset{}, err
	}
	if size < 1 || size > maxAsset {
		return Asset{}, errors.New("invalid release asset size")
	}
	return Asset{size, hex.EncodeToString(h.Sum(nil))}, nil
}

func verify(data []byte, name string) (*Release, error) {
	if !Configured() {
		return nil, ErrDisabled
	}
	key, _ := base64.StdEncoding.Strict().DecodeString(PublicKey)
	var env Envelope
	if len(data) > maxManifest || json.Unmarshal(data, &env) != nil ||
		!ed25519.Verify(key, env.Manifest, env.Signature) {
		return nil, errors.New("the release signature could not be verified")
	}
	var m Manifest
	if json.Unmarshal(env.Manifest, &m) != nil || m.Format != 1 || m.Repository != Repository || !ValidVersion(m.Version) {
		return nil, errors.New("invalid release or wrong repository")
	}
	a, ok := m.Assets[name]
	hash, err := hex.DecodeString(a.SHA256)
	if !ok || (name != MacAsset && name != BinaryName()) || err != nil || len(hash) != sha256.Size || a.Size <= 0 || a.Size > maxAsset {
		return nil, fmt.Errorf("missing or invalid asset for %s", name)
	}
	return &Release{
		Version: m.Version, Available: Newer(m.Version, Version), Highlights: m.Highlights,
		name: name, asset: a, envelope: data,
	}, nil
}

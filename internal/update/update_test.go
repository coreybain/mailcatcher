package update

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestStableReleases(t *testing.T) {
	for _, test := range []struct {
		next, current string
		want          bool
	}{
		{"1.10.0", "1.9.9", true}, {"2.0.0", "1.99.99", true}, {"1.0.3", "1.0.2", true},
		{"1.9.10", "1.10.0", false}, {"1.0.1", "1.0.1", false}, {"1.2.3", "unknown", false},
	} {
		if Newer(test.next, test.current) != test.want {
			t.Errorf("%s > %s", test.next, test.current)
		}
	}
	for _, v := range []string{"v2.5.1", "1.2", "1.2.3.4", "1.2.3-rc.2", "01.2.3", "1.2.3+build", "1.2.-1", "1.2.3\n", "+2.0.0", "4294967296.0.0"} {
		if ValidVersion(v) {
			t.Errorf("accepted %q", v)
		}
	}
	for _, v := range []string{"", "../repo", "https://github.com/a/b", "dev/repo?foo", "test/..", "owner/a/b", "a/."} {
		if ValidRepository(v) {
			t.Errorf("accepted repository %q", v)
		}
	}
}

type transport func(*http.Request) (*http.Response, error)

func (f transport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func configure(t *testing.T) ed25519.PrivateKey {
	t.Helper()
	prevRepo, prevVersion, prevKey, prevClient := Repository, Version, PublicKey, client
	t.Cleanup(func() { Repository, Version, PublicKey, client = prevRepo, prevVersion, prevKey, prevClient })
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	Repository, Version, PublicKey = "Example/Updates", "0.9.8", base64.StdEncoding.EncodeToString(pub)
	c := *client
	client = &c
	return key
}

func sign(t *testing.T, key ed25519.PrivateKey, repo, version, name, body string, highlights ...Highlight) []byte {
	t.Helper()
	digest, err := Digest(strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	m, err := json.Marshal(Manifest{Format: 1, Repository: repo, Version: version, Highlights: highlights, Assets: map[string]Asset{name: digest}})
	if err != nil {
		t.Fatal(err)
	}
	signed, err := json.Marshal(Envelope{m, ed25519.Sign(key, m)})
	if err != nil {
		t.Fatal(err)
	}
	return signed
}

func response(body []byte) *http.Response {
	return &http.Response{StatusCode: 200, Header: make(http.Header), ContentLength: -1, Body: io.NopCloser(bytes.NewReader(body))}
}

func TestVerifiedCacheAndInstall(t *testing.T) {
	key := configure(t)
	zip := "test zipped Mailcatcher"
	m := sign(t, key, Repository, "0.10.0", MacAsset, zip)
	var downloads int
	client.Transport = transport(func(r *http.Request) (*http.Response, error) {
		switch r.URL.String() {
		case "https://github.com/Example/Updates/releases/latest/download/" + Metadata:
			return response(m), nil
		case "https://github.com/Example/Updates/releases/download/v0.10.0/" + MacAsset:
			downloads++
			return response([]byte(zip)), nil
		}
		t.Fatal("unexpected destination", r.URL)
		return nil, nil
	})
	dir := filepath.Join(t.TempDir(), "cache")
	cache, err := OpenCache(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer cache.Close()
	if other, err := OpenCache(dir); err == nil {
		other.Close()
		t.Fatal("concurrent writer")
	}
	for range 2 {
		got, err := cache.Prepare(t.Context())
		cached := cache.Ready()
		if err != nil || got == nil || got.Version != "0.10.0" || cached == nil || cached.Version != got.Version || len(cached.Highlights) != 0 {
			t.Fatal(got, err)
		}
	}
	if downloads != 1 {
		t.Fatal("downloaded same archive again")
	}
	if _, err := cache.ForInstall("0.10.1"); err == nil {
		t.Fatal("installed another version")
	}
	path, err := cache.ForInstall("0.10.0")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, MacAsset), []byte("modified"), 0600); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != zip {
		t.Fatal("unverified bytes in installation copy")
	}
	if cache.Ready() != nil {
		t.Fatal("offered tampered download")
	}
	if _, err := cache.ForInstall("0.10.0"); err == nil {
		t.Fatal("installed a changed archive")
	}
	if _, err := cache.Prepare(t.Context()); err != nil || downloads != 2 {
		t.Fatal("failed to repair", err)
	}
	client.Transport = transport(func(*http.Request) (*http.Response, error) { return nil, errors.New("offline") })
	if _, err := cache.Prepare(t.Context()); err == nil {
		t.Fatal("expected an offline error")
	}
	if got := cache.Ready(); got == nil || got.Version != "0.10.0" {
		t.Fatal("offline check lost a verified update")
	}
	Version = "0.10.0"
	if cache.Ready() != nil {
		t.Fatal("offered installed version")
	}
	if _, err := os.Stat(filepath.Join(dir, MacAsset)); !os.IsNotExist(err) {
		t.Fatal("left installed download")
	}
}

func TestInstalledReleaseNotes(t *testing.T) {
	key := configure(t)
	note := Highlight{Title: "Compact inbox", Detail: "See more messages.", Symbol: "tray"}
	signed := sign(t, key, Repository, Version, MacAsset, "zip", note)
	dir := filepath.Join(t.TempDir(), "cache")
	cache, err := OpenCache(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer cache.Close()

	// On the first launch after an update, no network check is necessary.
	if err := os.WriteFile(filepath.Join(dir, Metadata), signed, 0600); err != nil {
		t.Fatal(err)
	}
	if cache.Ready() != nil || !slices.Equal(cache.InstalledHighlights(), []Highlight{note}) {
		t.Fatal("did not retain installed notes offline")
	}
	edited := bytes.Replace(signed, []byte("Compact inbox"), []byte("Edited"), 1)
	if err := os.WriteFile(filepath.Join(dir, installedMetadata), edited, 0600); err != nil {
		t.Fatal(err)
	}
	if cache.InstalledHighlights() != nil {
		t.Fatal("displayed unverified notes")
	}

	// A fresh installation learns the same notes from the public feed.
	client.Transport = transport(func(*http.Request) (*http.Response, error) { return response(signed), nil })
	if ready, err := cache.Prepare(t.Context()); err != nil || ready != nil || !slices.Equal(cache.InstalledHighlights(), []Highlight{note}) {
		t.Fatal("failed to restore notes for a manual install", err)
	}
	Version = "1.0.0"
	if cache.InstalledHighlights() != nil {
		t.Fatal("showed notes from a different version")
	}
}

func TestServiceAssetAndTrust(t *testing.T) {
	key := configure(t)
	_, other, _ := ed25519.GenerateKey(rand.Reader)
	name := BinaryName()
	body := "test command"
	m := sign(t, key, Repository, "1.2.3", name, body)
	for _, bad := range [][]byte{
		bytes.Replace(m, []byte("1.2.3"), []byte("1.2.4"), 1),
		sign(t, other, Repository, "1.2.3", name, body),
		sign(t, key, "Example/other", "1.2.3", name, body),
		sign(t, key, Repository, "1.2.3-beta", name, body),
		sign(t, key, Repository, "1.2.3", MacAsset, body),
		bytes.Repeat([]byte("a"), maxManifest+1),
	} {
		if _, err := verify(bad, name); err == nil {
			t.Fatal("invalid release accepted")
		}
	}
	dir := t.TempDir()
	content := body
	client.Transport = transport(func(r *http.Request) (*http.Response, error) {
		if strings.HasSuffix(r.URL.Path, Metadata) {
			return response(m), nil
		}
		if r.URL.Path != "/Example/Updates/releases/download/v1.2.3/"+name {
			t.Fatal("wrong release URL")
		}
		return response([]byte(content)), nil
	})
	r, err := Check(t.Context(), name)
	if err != nil || !r.Available {
		t.Fatal(err)
	}
	path, err := r.Download(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("expected private file", err)
	}
	os.Remove(path)
	for _, invalid := range []string{"", "short", body + "!", "bad! command"} {
		content = invalid
		if _, err := r.Download(t.Context(), dir); err == nil {
			t.Fatal("accepted bad bytes")
		}
	}
	if files, _ := os.ReadDir(dir); len(files) != 0 {
		t.Fatal("temporary files left behind")
	}
	Version = "2.0.0"
	old, err := Check(t.Context(), name)
	if err != nil || old.Available {
		t.Fatal("offered downgrade", err)
	}
	if _, err := old.Download(t.Context(), dir); err == nil {
		t.Fatal("downloaded downgrade")
	}
}

func TestDisabledAndRedirects(t *testing.T) {
	configure(t)
	client.Transport = transport(func(*http.Request) (*http.Response, error) { t.Fatal("unexpected network request"); return nil, nil })
	PublicKey = ""
	if _, err := Check(t.Context(), BinaryName()); !errors.Is(err, ErrDisabled) {
		t.Fatal("expected disabled build")
	}
	for _, invalid := range []string{"http://github.com/x", "https://github.com.example.test/x", "https://user@github.com/x", "https://127.0.0.1/x"} {
		u, _ := url.Parse(invalid)
		if client.CheckRedirect(&http.Request{URL: u}, nil) == nil {
			t.Fatal("accepted unexpected redirect")
		}
	}
}

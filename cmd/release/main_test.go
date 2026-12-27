package main

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"mailcatcher/internal/update"
)

func TestReleaseKeyAndRuntimeCompatibility(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "keys", "release.pem")
	if err := generateKey(path); err != nil {
		t.Fatal(err)
	}
	if err := generateKey(path); err == nil {
		t.Fatal("overwrote an existing release key")
	}
	key, err := readKey(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := readKey(path); err == nil {
		t.Fatal("accepted a shared signing key")
	}
	out := filepath.Join(dir, "assets")
	if err := os.Mkdir(out, 0700); err != nil {
		t.Fatal(err)
	}
	oldRepo, oldKey, oldVersion := update.Repository, update.PublicKey, update.Version
	t.Cleanup(func() { update.Repository, update.PublicKey, update.Version = oldRepo, oldKey, oldVersion })
	update.Repository, update.PublicKey, update.Version = "Test/Inbox", publicKey(key), "1.2.2"
	if err := sign(out, update.Repository, "1.2.3", key, nil); err == nil {
		t.Fatal("signed an incomplete release")
	}
	for _, name := range update.Files() {
		if err := os.WriteFile(filepath.Join(out, name), []byte("contents of "+name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	highlights := []update.Highlight{{Title: "Mail alerts", Detail: "Open your mail.", Symbol: "bell"}}
	if err := sign(out, update.Repository, "1.2.3", key, highlights); err != nil {
		t.Fatal(err)
	}
	meta, err := os.ReadFile(filepath.Join(out, update.Metadata))
	if err != nil || bytes.Contains(meta, []byte("PRIVATE KEY")) || bytes.Contains(meta, key.Seed()) {
		t.Fatal("invalid release metadata", err)
	}
	cache, err := update.OpenCache(out)
	if err != nil {
		t.Fatal(err)
	}
	defer cache.Close()
	if ready := cache.Ready(); ready == nil || ready.Version != "1.2.3" || !slices.Equal(ready.Highlights, highlights) {
		t.Fatal("packaged release did not preserve the signed highlights")
	}
	modified := bytes.Replace(meta, []byte("Mail alerts"), []byte("Other notes"), 1)
	if err := os.WriteFile(filepath.Join(out, update.Metadata), modified, 0600); err != nil {
		t.Fatal(err)
	}
	if cache.Ready() != nil {
		t.Fatal("accepted edited highlights after signing")
	}
}

func TestReleaseHighlights(t *testing.T) {
	path := filepath.Join(t.TempDir(), "v1.2.3.md")
	if got, err := readHighlights(path); err != nil || got != nil {
		t.Fatal("missing notes should be optional", got, err)
	}
	write := func(body string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("# Version 1.2.3\r\n## Highlights\r\n\r\n- **New** Read mail. <!-- bell -->\r\n- **Fix** A & B.\n\n## More\nOther details")
	got, err := readHighlights(path)
	want := []update.Highlight{{Title: "New", Detail: "Read mail.", Symbol: "bell"}, {Title: "Fix", Detail: "A & B."}}
	if err != nil || !slices.Equal(got, want) {
		t.Fatal(got, err)
	}
	for _, text := range []string{
		"", "- invalid", "- ** ** Detail", "- **Title** Detail <!-- oops!",
		"- **Title** " + strings.Repeat("x", 111),
		"- **Same** First\n- **Same** Second",
		"- **A** One\n- **B** Two\n- **C** Three\n- **D** Four",
	} {
		write("## Highlights\n" + text)
		if _, err := readHighlights(path); err == nil {
			t.Errorf("accepted malformed notes %q", text)
		}
	}
}

func TestPackagingRequiresExplicitConfig(t *testing.T) {
	t.Setenv("RELEASE_KEY", filepath.Join(t.TempDir(), "key.pem"))
	t.Setenv("RELEASE_REPO", "")
	t.Setenv("RELEASE_TAG", "v1.0.0")
	if err := run([]string{"package"}); err == nil {
		t.Fatal("allowed unspecified repository")
	}
	t.Setenv("RELEASE_REPO", "Org/App")
	t.Setenv("RELEASE_TAG", "v1.0.0-nightly")
	if err := run([]string{"package"}); err == nil {
		t.Fatal("allowed unstable tag")
	}
}

func TestNotarizedPackagingDoesNotFallBack(t *testing.T) {
	t.Setenv("RELEASE_KEY", filepath.Join(t.TempDir(), "key.pem"))
	t.Setenv("NOTARIZED_MAC_ZIP", "")
	t.Setenv("DEVELOPER_TEAM", "AA99999999")
	if err := run([]string{"package-notarized"}); err == nil || !strings.Contains(err.Error(), "NOTARIZED_MAC_ZIP") {
		t.Fatalf("missing ZIP: %v", err)
	}
	t.Setenv("NOTARIZED_MAC_ZIP", "test.zip")
	t.Setenv("DEVELOPER_TEAM", "")
	if err := run([]string{"package-notarized"}); err == nil || !strings.Contains(err.Error(), "DEVELOPER_TEAM") {
		t.Fatalf("missing developer team: %v", err)
	}
	if err := run([]string{"package"}); err == nil || !strings.Contains(err.Error(), "release-notarized") {
		t.Fatalf("silently dropped the signed app: %v", err)
	}
}

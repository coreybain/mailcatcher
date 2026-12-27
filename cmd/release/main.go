// Command release prepares a GitHub release directory locally. It has no
// publishing credentials, Git write operations or network delivery code.
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"mailcatcher/internal/macinstall"
	"mailcatcher/internal/update"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "release:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	keyPath := os.Getenv("RELEASE_KEY")
	if !filepath.IsAbs(keyPath) {
		return errors.New("set RELEASE_KEY to an absolute path for a private PEM file outside the checkout")
	}
	if len(args) == 1 && args[0] == "keygen" {
		return generateKey(keyPath)
	}
	if len(args) != 1 || (args[0] != "package" && args[0] != "package-notarized") {
		return errors.New("use make release-key, make release or make release-notarized")
	}
	notarized := args[0] == "package-notarized"
	archive, team := os.Getenv("NOTARIZED_MAC_ZIP"), os.Getenv("DEVELOPER_TEAM")
	if notarized && (archive == "" || team == "") {
		return errors.New("set NOTARIZED_MAC_ZIP and DEVELOPER_TEAM for the signed Mac app")
	}
	if !notarized && archive != "" {
		return errors.New("use make release-notarized to include NOTARIZED_MAC_ZIP")
	}
	repo, tag := os.Getenv("RELEASE_REPO"), os.Getenv("RELEASE_TAG")
	if !update.ValidRepository(repo) {
		return errors.New("set RELEASE_REPO to a public GitHub owner/repository")
	}
	if tag == "" {
		ref, err := exec.Command("git", "describe", "--tags", "--exact-match", "--match", "v[0-9]*", "HEAD").Output()
		if err != nil {
			return errors.New("check out a vX.Y.Z tag or specify RELEASE_TAG=vX.Y.Z for local packaging")
		}
		tag = strings.TrimSpace(string(ref))
	}
	version, ok := strings.CutPrefix(tag, "v")
	if !ok || !update.ValidVersion(version) {
		return errors.New("expected a stable release tag such as v1.2.3")
	}
	highlights, err := readHighlights(filepath.Join("docs", "releases", tag+".md"))
	if err != nil {
		return err
	}
	key, err := readKey(keyPath)
	if err != nil {
		return err
	}
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		return errors.New("use an Apple silicon Mac with Xcode to package the Mac app and fleet")
	}
	out := filepath.Join("dist", "releases", tag)
	if _, err := os.Lstat(out); !os.IsNotExist(err) {
		return fmt.Errorf("refusing to overwrite %s", out)
	}
	if err := os.MkdirAll(filepath.Dir(out), 0755); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(filepath.Dir(out), ".package-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	build := filepath.Join(root, "build", "release")
	targets := []string{"fleet"}
	if notarized {
		dst := filepath.Join(stage, update.MacAsset)
		if err := exec.Command("/bin/cp", "--", archive, dst).Run(); err != nil {
			return fmt.Errorf("copy notarized ZIP %q: %w", archive, err)
		}
		if err := macinstall.VerifyDistribution(dst, version, team); err != nil {
			return fmt.Errorf("verify notarized ZIP: %w", err)
		}
	} else {
		targets = append(targets, "mac")
	}
	cmd := exec.Command("make", append(targets, "OUT="+stage, "MAC_BUILD="+filepath.Join(build, "apple"),
		"BIN="+filepath.Join(build, "mcatch"), "APP_VERSION="+version, "UPDATE_REPO="+repo, "UPDATE_PUBLIC_KEY="+publicKey(key))...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	if err := cmd.Run(); err != nil {
		return err
	}
	if err := sign(stage, repo, version, key, highlights); err != nil {
		return err
	}
	if err := os.Rename(stage, out); err != nil {
		return err
	}
	fmt.Printf("Prepared %s for %s. No files published.\n", out, repo)
	return nil
}

func publicKey(k ed25519.PrivateKey) string {
	return base64.StdEncoding.EncodeToString(k.Public().(ed25519.PublicKey))
}

func generateKey(path string) error {
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	err = pem.Encode(f, &pem.Block{Type: "PRIVATE KEY", Bytes: der})
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	fmt.Println("Release verification key:", publicKey(key))
	return nil
}

func readKey(path string) (ed25519.PrivateKey, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() > 4096 {
		return nil, errors.New("expected a private regular signing key file (0600)")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	block, _ := pem.Decode(b)
	if block != nil && block.Type == "PRIVATE KEY" {
		if k, err := x509.ParsePKCS8PrivateKey(block.Bytes); err == nil {
			if key, ok := k.(ed25519.PrivateKey); ok {
				return key, nil
			}
		}
	}
	return nil, errors.New("expected a PKCS#8 Ed25519 signing key")
}

func sign(dir, repo, version string, key ed25519.PrivateKey, highlights []update.Highlight) error {
	m := update.Manifest{Format: 1, Repository: repo, Version: version, Assets: map[string]update.Asset{}, Highlights: highlights}
	var sums strings.Builder
	for _, name := range update.Files() {
		path := filepath.Join(dir, name)
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		asset, err := update.Digest(f)
		f.Close()
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		m.Assets[name] = asset
		fmt.Fprintf(&sums, "%s  %s\n", asset.SHA256, name)
	}
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	envelope, err := json.Marshal(update.Envelope{Manifest: b, Signature: ed25519.Sign(key, b)})
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, "SHA256SUMS"), []byte(sums.String()), 0644); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, update.Metadata), append(envelope, '\n'), 0644)
}

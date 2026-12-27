package macinstall

import (
	"archive/zip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	bundleName = "Mailcatcher.app"
	bundleID   = "com.spiritdevs.Mailcatcher"
	helperPath = "Contents/Helpers/mcatch"
)

func tool(name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/"+name, args...)
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	cmd.WaitDelay = 2 * time.Second
	out, err := cmd.CombinedOutput()
	if ctx.Err() != nil {
		return nil, fmt.Errorf("%s: %w", name, ctx.Err())
	}
	if err != nil {
		return nil, fmt.Errorf("%s: %w: %s", name, err, strings.TrimSpace(string(out)))
	}
	return out, nil
}

// The release ZIP comes from ditto --keepParent. Check every path first, then
// let macOS restore the bundle's AppleDouble metadata from the private archive.
func unpack(archive, stage string) error {
	z, err := zip.OpenReader(archive)
	if err != nil {
		return err
	}
	defer z.Close()
	for _, entry := range z.File {
		name := strings.TrimSuffix(entry.Name, "/")
		if !fs.ValidPath(name) || strings.ContainsAny(name, "\\\x00") ||
			(name != bundleName && !strings.HasPrefix(name, bundleName+"/")) ||
			(!entry.Mode().IsRegular() && entry.Mode().Type() != fs.ModeDir) {
			return fmt.Errorf("unexpected path in update: %q", entry.Name)
		}
	}
	_, err = tool("ditto", "-x", "-k", archive, stage)
	return err
}

type bundleInfo struct {
	CFBundleIdentifier, CFBundleExecutable, CFBundlePackageType, CFBundleShortVersionString string
}

// VerifyDistribution applies the installer's checks to the exact archive that
// will be signed into the release manifest, including its nested SMTP helper.
func VerifyDistribution(archive, version, team string) error {
	if !teamID.MatchString(team) {
		return errors.New("expected a ten-character Apple developer team ID")
	}
	stage, err := os.MkdirTemp("", "mailcatcher-distribution-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	if err := unpack(archive, stage); err != nil {
		return err
	}
	app := filepath.Join(stage, bundleName)
	found, _, err := inspectBundle(app, team)
	if err != nil {
		return err
	}
	if found != version {
		return fmt.Errorf("expected Mailcatcher %s, found %s", version, found)
	}
	if _, err := tool("xcrun", "stapler", "validate", app); err != nil {
		return err
	}
	_, err = tool("spctl", "--assess", "--type", "execute", "--verbose=4", app)
	return err
}

func inspectBundle(app, currentTeam string) (version, team string, err error) {
	for _, path := range []string{"", "Contents", "Contents/MacOS", "Contents/Helpers"} {
		if info, err := os.Lstat(filepath.Join(app, path)); err != nil || !info.IsDir() {
			return "", "", fmt.Errorf("missing or linked app directory %q", path)
		}
	}
	for _, path := range []string{"Contents/Info.plist", "Contents/MacOS/Mailcatcher", helperPath} {
		file := filepath.Join(app, path)
		info, err := os.Lstat(file)
		if err != nil || !info.Mode().IsRegular() || (path != "Contents/Info.plist" && unix.Access(file, unix.X_OK) != nil) {
			return "", "", fmt.Errorf("missing or invalid app file %q", path)
		}
	}
	data, err := tool("plutil", "-convert", "json", "-o", "-", filepath.Join(app, "Contents/Info.plist"))
	if err != nil {
		return "", "", err
	}
	var info bundleInfo
	if json.Unmarshal(data, &info) != nil || info.CFBundleIdentifier != bundleID ||
		info.CFBundleExecutable != "Mailcatcher" || info.CFBundlePackageType != "APPL" {
		return "", "", errors.New("unexpected Mailcatcher bundle identity")
	}
	details, err := tool("codesign", "--display", "--verbose=2", app)
	if err != nil {
		return "", "", err
	}
	team, err = signingTeam(string(details), currentTeam)
	if err != nil {
		return "", "", err
	}
	// The nested helper also needs a valid signature. For a distributed build
	// require Developer ID Application certificates from the exact same team.
	bundleRequirement := `=identifier "` + bundleID + `"`
	helperArgs := []string{"--verify", "--strict"}
	if team != "" {
		// Apple TN3127 specifies the issuer and Developer ID leaf certificate extensions.
		requirement := "anchor apple generic" +
			" and certificate 1[field.1.2.840.113635.100.6.2.6] exists" +
			" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" +
			` and certificate leaf[subject.OU] = "` + team + `"`
		bundleRequirement += " and " + requirement
		helperArgs = append(helperArgs, "--test-requirement", "="+requirement)
	}
	if _, err = tool("codesign", "--verify", "--deep", "--strict", "--test-requirement", bundleRequirement, app); err != nil {
		return "", "", err
	}
	if _, err = tool("codesign", append(helperArgs, filepath.Join(app, helperPath))...); err != nil {
		return "", "", err
	}
	return info.CFBundleShortVersionString, team, nil
}

var teamID = regexp.MustCompile(`^[A-Z0-9]{10}$`)

func signingTeam(details, currentTeam string) (string, error) {
	var team string
	var adhoc bool
	for line := range strings.Lines(details) {
		line = strings.TrimSpace(line)
		if id, found := strings.CutPrefix(line, "TeamIdentifier="); found {
			team = id
		}
		if line == "Signature=adhoc" {
			adhoc = true
		}
	}
	if team == "not set" && adhoc && currentTeam == "" {
		return "", nil
	}
	if adhoc || !teamID.MatchString(team) || (currentTeam != "" && team != currentTeam) {
		return "", errors.New("Mailcatcher signing team missing or changed")
	}
	return team, nil
}

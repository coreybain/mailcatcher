package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"

	"mailcatcher/internal/macinstall"
	"mailcatcher/internal/update"
)

type appStatus struct {
	Current             string             `json:"current"`
	Configured          bool               `json:"configured"`
	Ready               string             `json:"ready,omitempty"`
	Repository          string             `json:"repository,omitempty"`
	Highlights          []update.Highlight `json:"highlights,omitempty"`
	InstalledHighlights []update.Highlight `json:"installedHighlights,omitempty"`
	Error               string             `json:"error,omitempty"`
}

// This private protocol keeps networking, verification and release selection
// identical in the desktop and the boot service.
func appUpdate(args []string) int {
	status := appStatus{Current: update.Version, Configured: runtime.GOOS == "darwin" && runtime.GOARCH == "arm64" && update.Configured()}
	relaunch, err := performUpdate(args, &status)
	if err != nil {
		status.Error = err.Error()
	}
	sendErr := json.NewEncoder(os.Stdout).Encode(status)
	// The parent exits on receipt of this response. Never wait for it before
	// closing the pipe. The installer can roll back if the parent stays alive.
	if relaunch != nil {
		os.Stdout.Close()
		if err := relaunch(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
	}
	if err != nil || sendErr != nil {
		return 1
	}
	return 0
}

func performUpdate(args []string, status *appStatus) (func() error, error) {
	if !status.Configured {
		if len(args) == 1 && (args[0] == "status" || args[0] == "prepare") {
			return nil, nil
		}
		return nil, update.ErrDisabled
	}
	status.Repository = update.Repository
	dir, err := os.UserCacheDir()
	if err != nil {
		return nil, err
	}
	cache, err := update.OpenCache(filepath.Join(dir, "com.spiritdevs.Mailcatcher", "Updates"))
	if err != nil {
		return nil, err
	}
	defer cache.Close()
	var release *update.Release
	switch {
	case len(args) == 1 && args[0] == "status":
		release = cache.Ready()
	case len(args) == 1 && args[0] == "prepare":
		release, err = cache.Prepare(context.Background())
	case len(args) == 3 && args[0] == "install" && args[1] == "--version":
		archive, err := cache.ForInstall(args[2])
		if err != nil {
			return nil, err
		}
		defer os.Remove(archive)
		return macinstall.Install(archive, args[2])
	default:
		err = errors.New("invalid app update request")
	}
	status.InstalledHighlights = cache.InstalledHighlights()
	if release != nil {
		status.Ready = release.Version
		status.Highlights = release.Highlights
	}
	return nil, err
}

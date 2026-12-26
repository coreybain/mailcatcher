//go:build !darwin

// Package macinstall replaces the running macOS app with a verified release.
package macinstall

import "errors"

// Install is only supported by the helper inside the macOS app.
func Install(archive, version string) (func() error, error) {
	return nil, errors.New("app updates require macOS")
}

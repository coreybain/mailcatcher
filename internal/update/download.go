package update

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

var client = &http.Client{
	Timeout: 5 * time.Minute,
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 || req.URL.Scheme != "https" || req.URL.User != nil {
			return http.ErrUseLastResponse
		}
		switch req.URL.Host {
		case "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com", "github-releases.githubusercontent.com":
			return nil
		}
		return http.ErrUseLastResponse
	},
}

func fetch(ctx context.Context, path string, max int64) (io.ReadCloser, error) {
	url := "https://github.com/" + Repository + "/releases/" + path
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/octet-stream")
	req.Header.Set("Accept-Encoding", "identity")
	req.Header.Set("User-Agent", "Mailcatcher/"+Version)
	res, err := client.Do(req)
	if err != nil {
		// A GitHub redirect can include temporary credentials in its query.
		return nil, errors.New("could not reach GitHub Releases")
	}
	if res.StatusCode != http.StatusOK || res.ContentLength > max {
		res.Body.Close()
		if res.StatusCode != http.StatusOK {
			return nil, fmt.Errorf("GitHub release unavailable (HTTP %d)", res.StatusCode)
		}
		return nil, errors.New("release file exceeds the expected size")
	}
	return res.Body, nil
}

func latest(ctx context.Context) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	res, err := fetch(ctx, "latest/download/"+Metadata, maxManifest)
	if err != nil {
		return nil, err
	}
	defer res.Close()
	return io.ReadAll(io.LimitReader(res, maxManifest+1))
}

// Download returns a verified, private temporary file. Its caller owns cleanup.
func (r *Release) Download(ctx context.Context, dir string) (string, error) {
	if !r.Available || !Newer(r.Version, Version) {
		return "", errors.New("no newer release to download")
	}
	res, err := fetch(ctx, "download/v"+r.Version+"/"+r.name, r.asset.Size)
	if err != nil {
		return "", err
	}
	defer res.Close()
	return r.stage(dir, res)
}

func (r *Release) stage(dir string, in io.Reader) (string, error) {
	f, err := os.CreateTemp(dir, ".mcatch-download-*")
	if err != nil {
		return "", err
	}
	a, err := Digest(io.TeeReader(io.LimitReader(in, r.asset.Size+1), f))
	if err == nil && a != r.asset {
		err = errors.New("release file failed verification")
	}
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		os.Remove(f.Name())
		return "", err
	}
	return f.Name(), nil
}

package server

import (
	"bytes"
	"context"
	"errors"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"syscall"
	"time"

	_ "golang.org/x/image/webp"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
)

// Check the address actually dialed, including every DNS answer attempted.
// The image transport never inherits cookies, authorization or a proxy.
var nonPublic = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"), netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"), netip.MustParsePrefix("2001::/23"),
	netip.MustParsePrefix("2001:db8::/32"), netip.MustParsePrefix("2002::/16"),
}

func imageDestination(_ context.Context, _, address string, _ syscall.RawConn) error {
	endpoint, err := netip.ParseAddrPort(address)
	ip := endpoint.Addr().Unmap()
	if err != nil || endpoint.Port() != 443 || !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" ||
		(ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip)) ||
		slices.ContainsFunc(nonPublic, func(block netip.Prefix) bool { return block.Contains(ip) }) {
		return errors.New("images require a public HTTPS address")
	}
	return nil
}

var imageHTTP = &http.Client{
	Transport: &http.Transport{
		DialContext:        (&net.Dialer{Timeout: 3 * time.Second, ControlContext: imageDestination}).DialContext,
		DisableCompression: true, MaxResponseHeaderBytes: 32 << 10, MaxConnsPerHost: 4, IdleConnTimeout: 20 * time.Second,
	},
	Timeout:       5 * time.Second,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

const maxImageBytes = 3 << 20

func fetchImage(ctx context.Context, client *http.Client, address string) []byte {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("Accept", "image/png, image/jpeg, image/gif, image/webp")
	res, err := client.Do(req)
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK || res.ContentLength > maxImageBytes {
		return nil
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, maxImageBytes+1))
	if err != nil || len(data) > maxImageBytes {
		return nil
	}
	config, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || config.Width < 1 || config.Height < 1 || config.Width > 8192 || config.Height > 8192 || config.Width*config.Height > 16_000_000 {
		return nil
	}
	return data
}

type imageResult struct {
	HTML   string `json:"html"`
	Failed int    `json:"failed"`
}

// Only URLs from the stored MIME part can be fetched. Never accept a URL from
// the caller. Keep the result in the response, outside storage and sync.
func imagePreview(ctx context.Context, m *model.Message, hosts []string, client *http.Client) imageResult {
	seen := map[string][]byte{}
	budget := 6 << 20
	failed := 0
	preview := capture.Preview(m, func(host, address string) []byte {
		if !slices.Contains(hosts, host) {
			return nil
		}
		data, found := seen[address]
		if !found && len(seen) < 24 && budget > 0 && ctx.Err() == nil {
			data = fetchImage(ctx, client, address)
			seen[address] = data
		}
		if len(data) == 0 || len(data) > budget {
			failed++
			return nil
		}
		budget -= len(data)
		return data
	})
	if preview.HTML == "" {
		return imageResult{HTML: m.HTML, Failed: failed + 1}
	}
	return imageResult{HTML: preview.HTML, Failed: failed}
}

func (s *Server) images(w http.ResponseWriter, r *http.Request, d Device) {
	var in struct {
		Hosts []string `json:"hosts"`
	}
	if !decode(w, r, &in, 8192) {
		return
	}
	if len(in.Hosts) == 0 || len(in.Hosts) > capture.MaxImageHosts {
		fail(w, 400, "choose image hosts for this message")
		return
	}
	m, err := s.db.Detail(r.PathValue("id"), d.scope())
	if err != nil {
		result(w, m, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 9*time.Second)
	defer cancel()
	respond(w, 200, imagePreview(ctx, m, in.Hosts, imageHTTP))
}

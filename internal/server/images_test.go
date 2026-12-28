package server

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/png"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"mailcatcher/internal/capture"
	"mailcatcher/internal/model"
	"mailcatcher/internal/store"
)

func imageMessage(html string) *model.Message {
	return capture.Parse([]byte("Subject: Test\r\nContent-Type: text/html\r\n\r\n"+html), "", nil)
}

func TestImagesInExistingMail(t *testing.T) {
	r := start(t, Config{Name: "relay", Relay: true})
	m := imageMessage(`<img src="https://CDN.example.test/logo.png"><img src="https://other.example.test/pixel">`)
	m.CapturedAt = time.Now()
	m.ID = store.NewID(m.CapturedAt)
	m.ImageHosts = nil // Previously saved with the offline preview only.
	if err := r.db.Insert(m, "", 0, false); err != nil {
		t.Fatal(err)
	}
	path := "messages/" + m.ID
	var d model.Message
	r.request(t, "GET", path, r.owner, nil, 200, &d)
	if !slices.Equal(d.ImageHosts, []string{"cdn.example.test", "other.example.test"}) || strings.Contains(d.HTML, "src=") || d.Source != m.Source {
		t.Fatal("offline preview or host extraction failed")
	}
	if rows := r.messages(t, r.owner); len(rows) != 1 || len(rows[0].ImageHosts) != 0 {
		t.Fatal("image hosts leaked into summary")
	}
	body := object{"hosts": []string{"not-in-message.example.test"}}
	r.request(t, "POST", path+"/images", "", body, 401, nil)
	r.request(t, "POST", path+"/images", r.owner, object{}, 400, nil)
	r.request(t, "POST", path+"/images", r.owner, object{"hosts": []string{"example.test"}, "url": "https://example.test/"}, 400, nil)
	var out imageResult
	r.request(t, "POST", path+"/images", r.owner, body, 200, &out)
	if out.HTML != m.HTML || out.Failed != 0 {
		t.Fatal("unexpected change without an allowed host")
	}
}

type imageTransport func(*http.Request) (*http.Response, error)

func (f imageTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestImagePreviewOnlyLoadsExactApprovedHosts(t *testing.T) {
	var buf bytes.Buffer
	if err := png.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 3, 2))); err != nil {
		t.Fatal(err)
	}
	embedded := "data:image/png;base64," + base64.StdEncoding.EncodeToString(buf.Bytes())
	m := imageMessage(`<img src="https://cdn.example.test/a"><img src="https://cdn.example.test/a">
 <img src="https://cdn.example.test/b"><img src="https://cdn.example.test/c">
 <img src="https://cdn.example.test/d"><img src="https://other.cdn.example.test/pixel">
 <img src="https://cdn.example.test.evil.test/pixel"><img src="http://cdn.example.test/a">
 <img src="https://cdn.example.test:8080/a"><img src="https://user@cdn.example.test/a">
 <img src="https://localhost/a"><img src="https://127.0.0.1/a"><img src="https://box.local/a">
 <img src="data:image/svg+xml;base64,PHN2Zz4="><img src="` + embedded + `">`)
	if len(m.ImageHosts) != 3 || strings.Count(m.HTML, "src=") != 1 || !strings.Contains(m.HTML, embedded) {
		t.Fatal(m.ImageHosts, m.HTML)
	}
	var hits []string
	fake := *imageHTTP
	fake.Transport = imageTransport(func(req *http.Request) (*http.Response, error) {
		if req.URL.Host != "cdn.example.test" || req.URL.Scheme != "https" || req.Method != "GET" || len(req.Header) != 1 || req.Header.Get("Accept") == "" {
			t.Fatalf("unapproved request %v", req)
		}
		hits = append(hits, req.URL.Path)
		res := &http.Response{StatusCode: 200, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(buf.Bytes()))}
		switch req.URL.Path {
		case "/b":
			res.StatusCode = 302
			res.Header.Set("Location", "https://other.test/redirect")
		case "/c":
			res.Body = io.NopCloser(strings.NewReader("<svg></svg>"))
		case "/d":
			res.ContentLength = maxImageBytes + 1
		}
		return res, nil
	})
	out := imagePreview(t.Context(), m, []string{"cdn.example.test"}, &fake)
	if !slices.Equal(hits, []string{"/a", "/b", "/c", "/d"}) || out.Failed != 3 || strings.Count(out.HTML, embedded) != 3 || strings.Contains(out.HTML, "https:") || strings.Count(m.HTML, embedded) != 1 {
		t.Fatalf("hits %v failed %d html %s", hits, out.Failed, out.HTML)
	}
}

func TestImageDestination(t *testing.T) {
	for _, addr := range []string{"127.0.0.1:443", "10.0.0.1:443", "169.254.169.254:443", "100.64.0.1:443", "[::ffff:192.168.1.1]:443", "[::1]:443", "[fd00::1]:443", "[64:ff9b::a00:1]:443", "[2001:db8::1]:443", "1.1.1.1:80", "example.test:443"} {
		if imageDestination(t.Context(), "tcp", addr, nil) == nil {
			t.Error("allowed", addr)
		}
	}
	for _, addr := range []string{"1.1.1.1:443", "[2606:4700:4700::1111]:443"} {
		if err := imageDestination(t.Context(), "tcp", addr, nil); err != nil {
			t.Error(addr, err)
		}
	}
}

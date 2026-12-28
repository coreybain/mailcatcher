package capture

import (
	"encoding/base64"
	"fmt"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/net/html"
)

func names(list string) map[string]bool {
	set := make(map[string]bool)
	for _, name := range strings.Fields(list) {
		set[name] = true
	}
	return set
}

var (
	elements   = names("a abbr address article b blockquote br caption center code col colgroup dd del div dl dt em figcaption figure font footer h1 h2 h3 h4 h5 h6 header hr i img ins kbd li main mark ol p pre s section small span strike strong sub sup table tbody td tfoot th thead tr tt u ul wbr")
	attributes = names("align alt bgcolor border cellpadding cellspacing color colspan dir face height lang rowspan size title valign width")
	properties = names("background background-color border border-collapse border-color border-radius border-spacing border-style border-width border-top border-right border-bottom border-left color display font font-family font-size font-style font-weight height letter-spacing line-height margin margin-top margin-right margin-bottom margin-left max-height max-width min-height min-width padding padding-top padding-right padding-bottom padding-left text-align text-decoration text-transform vertical-align white-space width word-break word-spacing box-sizing clear direction float opacity overflow table-layout visibility")
	literal    = regexp.MustCompile("^[a-zA-Z0-9%#.,' \"-]+$")
	color      = regexp.MustCompile("^(?:rgb|hsl)a?\\([0-9,.% ]+\\)$")
	important  = regexp.MustCompile("(?i)\\s*!\\s*important\\s*$")
)

// Emit only a static fragment. Discard navigation and remote content even if
// a client displays the result in a WebView with default settings.
func (p *parser) htmlPreview(links map[string]bool) string {
	var out strings.Builder
	p.marked.Reset()
	p.marks = nil
	p.msg.ImageHosts = []string{}
	if p.dressed {
		p.readStyles()
	}
	var anchors, references, missing, noAlt int
	z := html.NewTokenizer(strings.NewReader(p.htmlBody))
	skip := ""
	for {
		kind := z.Next()
		if kind == html.ErrorToken {
			break
		}
		t := z.Token()
		if skip != "" {
			if kind == html.EndTagToken && t.Data == skip {
				skip = ""
			} else if skip == "style" && kind == html.TextToken && p.sheet.Len() < maxSheet {
				p.sheet.WriteString(t.Data)
			}
			continue
		}
		switch kind {
		case html.TextToken:
			p.write(&out, t)
		case html.EndTagToken:
			if elements[t.Data] {
				p.write(&out, t)
			}
		case html.StartTagToken, html.SelfClosingTagToken:
			p.place = 0
			switch t.Data {
			case "title", "script", "style", "iframe", "noscript", "textarea":
				if kind == html.StartTagToken {
					skip = t.Data
				}
				continue
			case "body":
				if p.body == nil {
					p.body, p.page = safeAttributes(t.Attr), newMark(t)
					p.dressBody(t.Attr)
				}
				continue
			}
			if elements[t.Data] && !formatting[t.Data] {
				p.marks = append(p.marks, newMark(t))
				p.place = len(p.marks)
			}
			if t.Data == "a" || t.Data == "area" {
				if href, ok := attr(t, "href"); ok {
					anchors++
					if p.place > 0 {
						p.marks[p.place-1].number = anchors
					}
					p.link(links, href, fmt.Sprintf("HTML · link %d", anchors))
				}
			}
			if !elements[t.Data] {
				continue
			}
			src, _ := attr(t, "src")
			_, alt := attr(t, "alt")
			safe := p.styledAttributes(t.Attr)
			if t.Data == "img" {
				p.msg.Images++
				loc := fmt.Sprintf("HTML · image %d", p.msg.Images)
				if !alt {
					noAlt++
					p.add("image.missing_alt", "warning", loc, "Image has no alt attribute.", "Describe the image or use an empty alt attribute for decorative images.")
				}
				src = strings.TrimSpace(src)
				if len(src) >= 4 && strings.EqualFold(src[:4], "cid:") {
					references++
					id, _ := url.PathUnescape(src[4:])
					image, found := p.inlineImage(contentID(id))
					if !found {
						missing++
						p.add("image.missing_cid", "error", loc, "Referenced inline image is missing.", "Include the image with a matching Content-ID in multipart/related.")
					} else if image != "" {
						safe = append(safe, html.Attribute{Key: "src", Val: image})
					}
				} else if image := p.previewImage(src); image != "" {
					safe = append(safe, html.Attribute{Key: "src", Val: image})
				}
			}
			t.Attr = safe
			p.write(&out, t)
			p.place = 0
		}
		if out.Len() > 2*MaxMessageBytes {
			p.unreadable("html.limit", "HTML", "Preview exceeds the size limit.", "Reduce repeated inline images or inspect the original source.")
			return ""
		}
	}
	if p.msg.Images > 0 && noAlt == 0 {
		p.pass("image.missing_alt", "HTML", "All images have an alt attribute.")
	}
	if references > 0 && missing == 0 {
		p.pass("image.missing_cid", "HTML", "All referenced content IDs are present.")
	}
	return out.String()
}

// write emits a sanitized token twice: once for the preview, and once without
// pictures and with its mark, for reading the design.
func (p *parser) write(out *strings.Builder, t html.Token) {
	out.WriteString(t.String())
	if t.Type == html.StartTagToken || t.Type == html.SelfClosingTagToken {
		t.Attr = slices.DeleteFunc(slices.Clone(t.Attr), func(a html.Attribute) bool { return a.Key == "src" })
		if p.place > 0 {
			t.Attr = append(t.Attr, html.Attribute{Key: markKey, Val: strconv.Itoa(p.place - 1)})
		}
	}
	if p.marked.Len() <= maxMarkup {
		p.marked.WriteString(t.String())
	}
}

func safeAttributes(attrs []html.Attribute) []html.Attribute {
	safe := make([]html.Attribute, 0, len(attrs)+1)
	for _, a := range attrs {
		if a.Key == "style" {
			if a.Val = declarations(a.Val, false); a.Val == "" {
				continue
			}
		} else if !attributes[a.Key] {
			continue
		}
		safe = append(safe, a)
	}
	return safe
}

func newMark(t html.Token) mark {
	style, _ := attr(t, "style")
	m := inspectStyle(style)
	m.href, _ = attr(t, "href")
	m.src, _ = attr(t, "src")
	if image, ok := attr(t, "background"); ok && strings.TrimSpace(image) != "" {
		m.picture = true
	}
	class, _ := attr(t, "class")
	for name := range strings.FieldsSeq(strings.ToLower(class)) {
		m.class += " ." + name
	}
	if id, ok := attr(t, "id"); ok {
		m.class += " #" + strings.ToLower(strings.TrimSpace(id))
	}
	if _, ok := attr(t, "hidden"); ok {
		m.hidden = true
	}
	return m
}

func attr(t html.Token, key string) (string, bool) {
	for _, a := range t.Attr {
		if a.Key == key {
			return a.Val, true
		}
	}
	return "", false
}

// All sources, including embedded data, must actually contain a raster image.
func raster(data []byte) string {
	kind := http.DetectContentType(data)
	switch kind {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return "data:" + kind + ";base64," + base64.StdEncoding.EncodeToString(data)
	}
	return ""
}

func (p *parser) inlineImage(id string) (string, bool) {
	for _, a := range p.msg.Attachments {
		if id != "" && a.CID == id {
			return raster(a.Data), true
		}
	}
	return "", false
}

const MaxImageHosts = 24

var dnsLabel = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

func imageHost(src string) string {
	if len(src) > 4096 {
		return ""
	}
	u, err := url.Parse(src)
	if err != nil || u.Scheme != "https" || u.User != nil || (u.Port() != "" && u.Port() != "443") {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	if len(host) > 253 || !strings.Contains(host, ".") || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".localhost") {
		return ""
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return ""
	}
	for label := range strings.SplitSeq(host, ".") {
		if !dnsLabel.MatchString(label) {
			return ""
		}
	}
	return host
}

func (p *parser) previewImage(src string) string {
	if len(src) >= 5 && strings.EqualFold(src[:5], "data:") {
		header, encoded, ok := strings.Cut(src, ",")
		if !ok || len(header) > 40 || len(encoded) > 4<<20 {
			return ""
		}
		data, err := base64.StdEncoding.DecodeString(encoded)
		if err != nil || !strings.EqualFold(header, "data:"+http.DetectContentType(data)+";base64") {
			return ""
		}
		return raster(data)
	}
	host := imageHost(src)
	if host == "" {
		return ""
	}
	if !slices.Contains(p.msg.ImageHosts, host) {
		if len(p.msg.ImageHosts) >= MaxImageHosts {
			return ""
		}
		p.msg.ImageHosts = append(p.msg.ImageHosts, host)
	}
	if p.imageLoader == nil {
		return ""
	}
	return raster(p.imageLoader(host, src))
}

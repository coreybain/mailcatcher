package capture

import (
	"encoding/base64"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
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
	properties = names("background background-color border border-collapse border-color border-radius border-spacing border-style border-width border-top border-right border-bottom border-left color display font font-family font-size font-style font-weight height letter-spacing line-height margin margin-top margin-right margin-bottom margin-left max-height max-width min-height min-width padding padding-top padding-right padding-bottom padding-left text-align text-decoration text-transform vertical-align white-space width word-break word-spacing")
	literal    = regexp.MustCompile("^[a-zA-Z0-9%#.,' \"-]+$")
	color      = regexp.MustCompile("^(?:rgb|hsl)a?\\([0-9,.% ]+\\)$")
)

// Preserve simple email typography and layout. No escapes, comments, variables,
// resource references or functions other than numeric colors can pass.
func inlineStyle(input string) string {
	var out strings.Builder
	for decl := range strings.SplitSeq(input, ";") {
		key, value, ok := strings.Cut(decl, ":")
		key = strings.ToLower(strings.TrimSpace(key))
		value = strings.TrimSpace(value)
		if ok && properties[key] && (literal.MatchString(value) || color.MatchString(value)) {
			out.WriteString(key)
			out.WriteByte(':')
			out.WriteString(value)
			out.WriteByte(';')
		}
	}
	return out.String()
}

// Emit only a static fragment. Discard navigation and remote content even if
// a client displays the result in a WebView with default settings.
func (p *parser) htmlPreview(links map[string]bool) string {
	var out strings.Builder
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
			}
			continue
		}
		switch kind {
		case html.TextToken:
			out.WriteString(t.String())
		case html.EndTagToken:
			if elements[t.Data] {
				out.WriteString(t.String())
			}
		case html.StartTagToken, html.SelfClosingTagToken:
			switch t.Data {
			case "title", "script", "style", "iframe", "noscript", "textarea":
				if kind == html.StartTagToken {
					skip = t.Data
				}
				continue
			case "a", "area":
				if href, ok := attr(t, "href"); ok {
					anchors++
					p.link(links, href, fmt.Sprintf("HTML · link %d", anchors))
				}
			}
			if !elements[t.Data] {
				continue
			}
			safe := t.Attr[:0]
			src, _ := attr(t, "src")
			_, alt := attr(t, "alt")
			for _, a := range t.Attr {
				if a.Key == "style" {
					a.Val = inlineStyle(a.Val)
					if a.Val == "" {
						continue
					}
				} else if !attributes[a.Key] {
					continue
				}
				safe = append(safe, a)
			}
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
				}
			}
			t.Attr = safe
			out.WriteString(t.String())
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

func attr(t html.Token, key string) (string, bool) {
	for _, a := range t.Attr {
		if a.Key == key {
			return a.Val, true
		}
	}
	return "", false
}

// Never trust a sender's Content-Type or data URL. Only embed raster formats
// that we recognize from the bytes of a locally captured attachment.
func (p *parser) inlineImage(id string) (string, bool) {
	for _, a := range p.msg.Attachments {
		if id == "" || a.CID != id {
			continue
		}
		kind := http.DetectContentType(a.Data)
		switch kind {
		case "image/png", "image/jpeg", "image/gif", "image/webp":
			return "data:" + kind + ";base64," + base64.StdEncoding.EncodeToString(a.Data), true
		}
		return "", true
	}
	return "", false
}

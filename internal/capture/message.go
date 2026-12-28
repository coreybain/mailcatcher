package capture

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net/mail"
	"net/textproto"
	"path"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/net/html"
	"golang.org/x/net/html/charset"

	"mailcatcher/internal/model"
)

const (
	maxParts       = 256
	maxDepth       = 16
	maxHeaderBytes = 256 << 10
)

type parser struct {
	msg         *model.Message
	htmlBody    string
	imageLoader func(host, address string) []byte
	parts       int
	decoded     int
	incomplete  bool

	// What the sanitizer saw, kept to read the design afterwards.
	marked strings.Builder
	marks  []mark
	sheet  strings.Builder
	// Set when the preview should keep the email's own style blocks.
	dressed bool
	named   map[string]bool
	body    []html.Attribute
	page    mark
	place   int   // mark of the element being sanitized, counting from 1
	placed  []int // place of each finding
	doc     *Document
	opened  bool
}

// Parse retains the message even if a part is unreadable. Only the caller can
// assign the message's workstation, run and ID.
func Parse(raw []byte, from string, recipients []string) *model.Message {
	return parse(raw, from, recipients, nil)
}

// Preview reparses the original MIME so older captures can display images too.
// A nil loader keeps preview generation entirely offline.
func Preview(m *model.Message, loader func(host, address string) []byte) *model.Message {
	raw := m.SourceBytes
	if len(raw) == 0 {
		raw = []byte(m.Source)
	}
	return parse(raw, m.MailFrom, m.RcptTo, loader)
}

func parse(raw []byte, from string, recipients []string, loader func(string, string) []byte) *model.Message {
	p := read(raw, from, recipients, loader, loader != nil)
	// A preview with pictures is only for display.
	if loader == nil {
		p.analyze()
	}
	return p.msg
}

func read(raw []byte, from string, recipients []string, loader func(string, string) []byte, dressed bool) *parser {
	m := &model.Message{
		MailFrom: from,
		RcptTo:   append([]string(nil), recipients...),
		Source:   string(raw),
		Size:     int64(len(raw)),
	}
	// JSON strings must be UTF-8. Preserve the exact original separately when
	// an 8-bit transfer or malformed message cannot survive JSON encoding.
	if !utf8.Valid(raw) {
		m.SourceBytes = bytes.Clone(raw)
	}
	p := &parser{msg: m, imageLoader: loader, dressed: dressed}
	header, _, ok := strings.Cut(m.Source, "\r\n\r\n")
	if !ok {
		header, _, _ = strings.Cut(m.Source, "\n\n")
	}
	if len(header) > maxHeaderBytes {
		p.unreadable("header.size", "Headers", "Header section exceeds 256 KiB.", "Reduce the size of the message headers.")
	} else if message, err := mail.ReadMessage(bytes.NewReader(raw)); err != nil {
		p.unreadable("header.format", "Headers", "Could not parse the message headers.", "Separate the headers from the body with a blank line and check field names.")
	} else {
		h := textproto.MIMEHeader(message.Header)
		p.readHeaders(h)
		p.readPart(h, message.Body, "Body", 0)
	}
	p.inspect()
	return p
}

// document parses the sanitized HTML once. It is nil for an email with no HTML
// or with markup too tangled to read in time.
func (p *parser) document() *Document {
	if !p.opened && p.marked.Len() > 0 {
		p.doc = readDocument(p.marked.String(), p.marks, p.page, p.body, readSheet(p.sheet.String()))
		if p.doc != nil {
			p.doc.Sheet = strings.Join(strings.Fields(p.sheet.String()), " ")
		}
	}
	p.opened = true
	return p.doc
}

// analyze adds everything that depends on the design rather than the format.
func (p *parser) analyze() {
	doc := p.document()
	if doc != nil {
		p.locate(doc)
		p.inspectAccess(doc)
	} else if p.htmlBody != "" {
		p.report(model.Finding{
			Rule: "a11y.contrast", Severity: "unchecked", Location: "HTML", Message: "Not checked: the HTML is too large or too deeply nested",
			Fix: "Remove unclosed or repeated wrappers so the design can be read.", Detail: map[string]string{"reason": "markup"},
		})
	}
	m := p.msg
	if id := contentID(textproto.MIMEHeader(m.Headers).Get("Message-ID")); len(id) <= 998 {
		m.MessageID = id
	}
	m.Action = findAction(m, doc)
	p.inspectPrivacy(doc)
	m.Preheader = preheader(m, doc)
	m.Layout = p.layout(doc)
	m.Digest = p.digest(doc)
}

var words = &mime.WordDecoder{CharsetReader: charset.NewReaderLabel}

func decodeHeader(value string) string {
	decoded, err := words.DecodeHeader(value)
	if err != nil {
		return strings.ToValidUTF8(value, "�")
	}
	return strings.ToValidUTF8(decoded, "�")
}

func (p *parser) readHeaders(h textproto.MIMEHeader) {
	m := p.msg
	m.Headers = h
	m.From = decodeHeader(h.Get("From"))
	m.To = decodeHeader(strings.Join(h.Values("To"), ", "))
	m.ReplyTo = decodeHeader(h.Get("Reply-To"))
	m.Subject = decodeHeader(h.Get("Subject"))
	m.Project = strings.TrimSpace(h.Get("X-Mailcatcher-Project"))
	m.ProjectHeader = m.Project != ""
	m.Experiment = strings.TrimSpace(h.Get("X-Mailcatcher-Experiment"))
	m.Template = strings.TrimSpace(h.Get("X-Mailcatcher-Template"))
	var tags []string
	for _, value := range h.Values("X-Mailcatcher-Tags") {
		tags = append(tags, strings.Split(decodeHeader(value), ",")...)
	}
	if normalized, err := model.NormalizeTags(tags); err != nil {
		p.add("tag.invalid", "warning", "X-Mailcatcher-Tags", "The capture has invalid tags.", "Use up to 32 comma-separated tags of at most 64 bytes each, without control characters.")
	} else {
		m.Tags = normalized
	}
	p.inspectHeaders(h)
}

func (p *parser) unreadable(rule, location, message, fix string) {
	p.incomplete = true
	p.add(rule, "error", location, message, fix)
}

func (p *parser) readPart(h textproto.MIMEHeader, body io.Reader, location string, depth int) {
	p.parts++
	if depth > maxDepth || p.parts > maxParts {
		p.unreadable("mime.limit", location, "Message has too many parts or nested containers.", "Simplify the MIME structure.")
		return
	}
	kind, params, err := mime.ParseMediaType(h.Get("Content-Type"))
	if h.Get("Content-Type") == "" {
		kind = "text/plain"
	} else if err != nil {
		p.unreadable("mime.content_type", location, "Invalid Content-Type.", "Check the media type and parameter syntax.")
		return
	}
	encoding := strings.ToLower(strings.TrimSpace(h.Get("Content-Transfer-Encoding")))
	if encoding == "" {
		encoding = "7bit"
	}
	label := strings.ToLower(params["charset"])
	p.msg.Parts = append(p.msg.Parts, model.MIMEPart{
		Location: location, Type: kind, Encoding: encoding, Charset: label,
	})
	if strings.HasPrefix(kind, "multipart/") {
		p.multipart(body, params["boundary"], location, depth)
		return
	}

	disp, fields, _ := mime.ParseMediaType(h.Get("Content-Disposition"))
	name := fields["filename"]
	if name == "" {
		name = params["name"]
	}
	display := (kind == "text/plain" || kind == "text/html") && disp != "attachment" && name == ""
	switch encoding {
	case "7bit", "8bit", "binary":
	case "base64":
		body = base64.NewDecoder(base64.StdEncoding, body)
	case "quoted-printable":
		body = quotedprintable.NewReader(body)
	default:
		p.unreadable("mime.encoding", location, "Unknown transfer encoding.", "Use a standard MIME transfer encoding.")
		return
	}
	if display && label != "" && label != "utf-8" && label != "utf8" && label != "us-ascii" {
		body, err = charset.NewReaderLabel(label, body)
		if err != nil {
			p.unreadable("mime.charset", location, "Unknown character set.", "Use UTF-8 or a recognized MIME character set.")
			return
		}
	}
	// Transcoding can expand text. Bound the total even for many nested parts.
	budget := 2*MaxMessageBytes - p.decoded
	data, err := io.ReadAll(io.LimitReader(body, int64(budget+1)))
	if err != nil || len(data) > budget {
		p.unreadable("mime.decode", location, "Could not decode the complete MIME part.", "Check the transfer encoding, declared size and closing boundary.")
		return
	}
	p.decoded += len(data)
	if !display {
		name = attachmentName(decodeHeader(name), p.parts)
		p.msg.Attachments = append(p.msg.Attachments, model.Attachment{
			Name: name, Type: kind, CID: contentID(h.Get("Content-ID")), Data: data, Size: int64(len(data)),
		})
		return
	}
	if !utf8.Valid(data) {
		p.unreadable("mime.charset", location, "Text contains invalid characters.", "Match the declared character set to the body bytes.")
	}
	text := strings.ToValidUTF8(string(data), "�")
	if kind == "text/plain" {
		if p.msg.Text == "" {
			p.msg.Text = text
		}
	} else if p.htmlBody == "" {
		p.htmlBody = text
	}
}

func (p *parser) multipart(body io.Reader, boundary, location string, depth int) {
	if boundary != "" && len(boundary) <= 70 {
		reader := multipart.NewReader(body, boundary)
		for n := 1; ; n++ {
			part, err := reader.NextRawPart()
			if err == io.EOF && n > 1 {
				return
			}
			if err != nil {
				break
			}
			p.readPart(part.Header, part, fmt.Sprintf("%s.%d", location, n), depth+1)
			part.Close()
			if p.parts > maxParts {
				return
			}
		}
	}
	p.unreadable("mime.boundary", location, "Invalid or incomplete multipart boundary.", "Match each MIME delimiter to the declared boundary and include a final closing delimiter.")
}

func contentID(value string) string {
	return strings.Trim(strings.TrimSpace(value), "<>")
}

func attachmentName(value string, n int) string {
	leaf := path.Base(strings.ReplaceAll(value, "\\", "/"))
	leaf = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || r == ':' {
			return '_'
		}
		return r
	}, leaf))
	if leaf == "" || leaf == "." || leaf == ".." || leaf == "/" {
		return fmt.Sprintf("part-%d", n)
	}
	return leaf
}

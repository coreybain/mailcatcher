package capture

import (
	"fmt"
	"net"
	"net/mail"
	"net/textproto"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"mailcatcher/internal/model"
)

func (p *parser) add(rule, severity, location, message, fix string) {
	p.report(model.Finding{Rule: rule, Severity: severity, Location: location, Message: message, Fix: fix})
}

func (p *parser) report(f model.Finding) {
	const maxFindings = 256
	if len(p.msg.Findings) > maxFindings {
		return
	}
	place := p.place
	if len(p.msg.Findings) == maxFindings {
		place = 0
		f = model.Finding{
			Rule: "inspection.limit", Severity: "unchecked", Location: "Message",
			Message: "Additional findings omitted.", Fix: "Correct the reported issues and inspect a new capture.",
		}
	}
	p.msg.Findings = append(p.msg.Findings, f)
	p.placed = append(p.placed, place)
}

// locate gives findings about a link or picture the element they concern.
func (p *parser) locate(doc *Document) {
	paths := map[int]string{}
	for _, place := range p.placed {
		if place > 0 {
			paths[place] = ""
		}
	}
	doc.Body.Walk(func(n *Node) bool {
		if _, wanted := paths[n.place]; wanted && n.place > 0 {
			paths[n.place] = n.Path()
		}
		return true
	})
	for i, place := range p.placed {
		if place > 0 {
			p.msg.Findings[i].Path = paths[place]
		}
	}
}

func (p *parser) pass(rule, location, description string) {
	p.add(rule, "passed", location, description, "")
}

func (p *parser) inspectHeaders(h textproto.MIMEHeader) {
	addresses := mail.AddressParser{WordDecoder: words}
	if len(h.Values("From")) != 1 || h.Get("From") == "" {
		p.add("header.from", "error", "From", "Expected one From header.", "Set the author's address on the message.")
	} else if list, err := addresses.ParseList(h.Get("From")); err != nil || len(list) == 0 {
		p.add("header.from", "error", "From", "Invalid sender address.", "Check the mailbox syntax in From.")
	} else {
		p.pass("header.from", "From", "Sender address is present and readable.")
	}
	if _, err := mail.ParseDate(h.Get("Date")); len(h.Values("Date")) != 1 || err != nil {
		p.add("header.date", "error", "Date", "Missing or invalid origination date.", "Include a single Date header with a time zone.")
	} else {
		p.pass("header.date", "Date", "Origination date is readable.")
	}
	if strings.TrimSpace(h.Get("Message-ID")) == "" {
		p.add("header.message_id", "warning", "Message-ID", "Missing Message-ID.", "Generate a unique Message-ID for each send.")
	} else {
		p.pass("header.message_id", "Message-ID", "Message-ID is present.")
	}
}

var (
	placeholder = regexp.MustCompile(`\{\{[^{}\r\n]{1,120}\}\}|\$\{[a-zA-Z_][^{}\r\n]{0,119}\}|<%=[^%\r\n]{1,120}%>`)
	plainLink   = regexp.MustCompile(`(?i)https?://[^[:space:]<>"']+`)
)

func (p *parser) inspect() {
	m := p.msg
	links := make(map[string]bool)
	if p.htmlBody != "" {
		m.HTML = p.htmlPreview(links)
		if strings.TrimSpace(m.Text) == "" {
			if p.incomplete {
				p.add("mime.no_plain_text", "unchecked", "Body", "Could not verify the plain-text version.", "Resolve the decoding issues first.")
			} else {
				p.add("mime.no_plain_text", "warning", "Body", "No plain-text alternative.", "Add a plain-text part before the HTML in multipart/alternative.")
			}
		} else {
			p.pass("mime.no_plain_text", "Body", "Plain-text alternative present.")
		}
	}
	for i, ref := range plainLink.FindAllString(m.Text, maxLinks+1) {
		p.link(links, trimLink(ref), fmt.Sprintf("Plain text · link %d", i+1))
	}
	if placeholder.MatchString(m.Subject) || placeholder.MatchString(m.Text) || placeholder.MatchString(p.htmlBody) {
		p.add("template.unexpanded", "warning", "Subject or body", "Possible unexpanded template field.", "Check the template variables in the original source.")
	} else if !p.incomplete {
		p.pass("template.unexpanded", "Subject and body", "No unresolved template markers found.")
	}
	if p.incomplete {
		p.add("inspection.incomplete", "unchecked", "Message", "Inspection was incomplete.", "Check the source and fix the reported parsing errors.")
	}
	p.add("auth.spf", "unchecked", "SMTP", "Local capture does not establish SPF.", "Check the public sender IP at the receiving system.")
	p.add("auth.dkim", "unchecked", "Headers", "DKIM signature not verified.", "Verify the final signed message after the outbound mail service processes it.")
	p.add("auth.dmarc", "unchecked", "From", "DMARC alignment not evaluated.", "Check alignment with authenticated SPF or DKIM results at delivery.")
}

// trimLink drops punctuation that belongs to the sentence around a link.
func trimLink(ref string) string {
	ref = strings.TrimRight(ref, ".,!;:")
	for _, pair := range [][2]string{{"(", ")"}, {"[", "]"}, {"{", "}"}} {
		if strings.HasSuffix(ref, pair[1]) && strings.Count(ref, pair[0]) < strings.Count(ref, pair[1]) {
			ref = strings.TrimSuffix(ref, pair[1])
		}
	}
	return ref
}

const maxLinks = 512

// Keep original targets separate from the inert HTML. Matching the same
// destination in both alternatives counts only once.
func (p *parser) link(seen map[string]bool, target, location string) {
	target = strings.TrimSpace(target)
	if target == "" || seen[target] || strings.HasPrefix(target, "#") {
		return
	}
	if len(seen) >= maxLinks {
		if len(seen) == maxLinks {
			p.unreadable("link.limit", location, "More than 512 links in this message.", "Inspect the remaining links in the original source.")
			seen[target] = true
		}
		return
	}
	seen[target] = true
	u, err := url.Parse(target)
	if err != nil || (u.Scheme != "" && u.Scheme != "http" && u.Scheme != "https" && u.Scheme != "mailto" && u.Scheme != "tel") {
		p.add("link.unsupported", "warning", location, "Invalid or unsupported link.", "Use an absolute HTTPS destination.")
		return
	}
	p.msg.Links = append(p.msg.Links, target)
	if u.Scheme == "mailto" || u.Scheme == "tel" {
		return
	}
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	switch {
	case host == "" || u.Scheme == "":
		p.add("link.relative", "warning", location, "Link has no absolute web destination.", "Provide the full URL, including the scheme and host.")
	case host == "localhost" || strings.HasSuffix(host, ".localhost") || net.ParseIP(host).IsLoopback():
		p.add("link.localhost", "warning", location, "Link points to localhost.", "Use the target environment's base URL when testing on another device.")
	case forTesting(host):
		p.staging(host, location)
	}
}

// forTesting reports whether a host name says it is for testing. It ignores the
// domain itself, because qa.com may be anyone's.
func forTesting(host string) bool {
	labels := strings.Split(host, ".")
	for _, label := range labels[:max(0, len(labels)-2)] {
		for word := range strings.FieldsFuncSeq(label, func(c rune) bool { return c == '-' || c == '_' }) {
			switch word {
			case "staging", "stage", "uat", "preview", "qa":
				return true
			}
		}
	}
	return false
}

// staging is one finding for each host, however many links open it.
func (p *parser) staging(host, location string) {
	for i, f := range p.msg.Findings {
		if f.Rule == "link.staging" && f.Detail["host"] == host {
			n, _ := strconv.Atoi(f.Detail["links"])
			p.msg.Findings[i].Detail["links"] = strconv.Itoa(n + 1)
			return
		}
	}
	p.report(model.Finding{
		Rule: "link.staging", Severity: "warning", Location: location, Message: "Link points to staging.",
		Fix: "Use the live address before this goes to customers.", Detail: map[string]string{"host": host, "links": "1"},
	})
}

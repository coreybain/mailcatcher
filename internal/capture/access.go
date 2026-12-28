package capture

import (
	"fmt"
	"math"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"golang.org/x/net/publicsuffix"

	"mailcatcher/internal/model"
)

const (
	// Phones enlarge anything smaller, which can break a layout.
	smallText = 13
	maxPaths  = 50
)

// group is one problem that can appear in several places. Repeats become a
// count and a list of paths instead of more findings.
type group struct {
	finding model.Finding
	paths   []string
	count   int
}

type groups struct {
	list []*group
	at   map[string]*group
}

func (g *groups) add(key string, n *Node, make func() model.Finding) {
	if g.at == nil {
		g.at = map[string]*group{}
	}
	found := g.at[key]
	if found == nil {
		found = &group{finding: make()}
		found.finding.Path = n.Path()
		g.at[key] = found
		g.list = append(g.list, found)
	}
	found.count++
	if len(found.paths) < maxPaths {
		found.paths = append(found.paths, n.Path())
	}
}

func (p *parser) reportAll(g groups) {
	for _, found := range g.list {
		if found.count > 1 {
			if found.finding.Detail == nil {
				found.finding.Detail = map[string]string{}
			}
			found.finding.Detail["count"] = strconv.Itoa(found.count)
			found.finding.Detail["paths"] = strings.Join(found.paths, " ")
		}
		p.report(found.finding)
	}
}

func readable(s string) bool {
	return strings.ContainsFunc(s, func(r rune) bool { return unicode.IsLetter(r) || unicode.IsDigit(r) })
}

// ownText is text directly in the element, where its colour and size apply.
func (n *Node) ownText() string {
	var out strings.Builder
	for _, c := range n.Children {
		if c.Tag == "" {
			out.WriteString(c.Text)
			out.WriteByte(' ')
		}
	}
	return tidy(out.String())
}

func (n *Node) within(tags ...string) *Node {
	for ; n != nil; n = n.Parent {
		if slices.Contains(tags, n.Tag) {
			return n
		}
	}
	return nil
}

// Button reports whether a link is drawn as a button.
func (n *Node) Button() bool {
	if n.Tag != "a" {
		return false
	}
	if n.Own["background-color"] != "" || n.Own["padding"] != "" || strings.HasPrefix(n.Own["border"], "1") || strings.HasPrefix(n.Own["border"], "2") {
		return true
	}
	cell := n.Parent
	return cell != nil && cell.Tag == "td" && cell.Own["background-color"] != "" && cell.Words() == n.Words()
}

var footer = regexp.MustCompile(`(?i)unsubscribe|\byou(?:['’]re| are)? receiv|all rights reserved|©|privacy policy|manage (?:your )?(?:email )?preferences`)

func describe(n *Node) string {
	line := n
	for line.Parent != nil && line.Parent.Tag != "body" && !block(line) {
		line = line.Parent
	}
	if n.within("footer") != nil || footer.MatchString(line.Words()) {
		return "Footer text"
	}
	if a := n.within("a"); a != nil && a.Link != "" {
		if a.Button() {
			return "Button text"
		}
		return "Link text"
	}
	if n.within("h1", "h2", "h3", "h4", "h5", "h6") != nil {
		return "Heading"
	}
	if n.Style.Size > 0 && n.Style.Size < smallText {
		return "Small text"
	}
	return "Text"
}

func oneDecimal(v float64) string {
	return strconv.FormatFloat(math.Floor(v*10+1e-9)/10, 'f', 1, 64)
}

func shortNumber(v float64) string {
	return strconv.FormatFloat(math.Round(v*10)/10, 'f', -1, 64)
}

func (p *parser) inspectAccess(doc *Document) {
	var low, small, vague, unknown groups
	var measured, sized, links int
	seen := false
	doc.Body.Walk(func(n *Node) bool {
		if n.Tag == "" || n.Hidden {
			return false
		}
		if n.Tag == "a" && n.Link != "" {
			links++
			inspectLinkText(n, &vague)
		}
		s := n.Style
		if !readable(n.ownText()) || s.Size > 0 && s.Size <= 2 || s.Color.Known && s.Color.A == 0 {
			return true
		}
		if s.Size > 0 && n.within("sup", "sub") == nil {
			sized++
			// Compare what the finding prints, so it never says 13 is under 13.
			if size := shortNumber(s.Size); s.Size < smallText && size != strconv.Itoa(smallText) {
				small.add(size, n, func() model.Finding {
					return model.Finding{
						Rule: "a11y.small_text", Severity: "warning", Location: "HTML",
						Message: fmt.Sprintf("%s is %s px", describe(n), size), Fix: "Small text is hard to read on a phone. Use 13 px or more.",
						Detail: map[string]string{"size": size, "suggested": strconv.Itoa(smallText)},
					}
				})
			}
		}
		switch {
		case s.link:
			// Mail apps choose this colour, so there is nothing to measure.
		case s.Background.Picture:
			unknown.add("picture", n, func() model.Finding {
				return model.Finding{
					Rule: "a11y.contrast", Severity: "unchecked", Location: "HTML",
					Message: "Not checked: text over a picture", Fix: "The background is an image, so contrast can’t be measured.",
					Detail: map[string]string{"reason": "picture"},
				}
			})
		case !s.Background.Known || !s.Color.Known:
			unknown.add("styles", n, func() model.Finding {
				return model.Finding{
					Rule: "a11y.contrast", Severity: "unchecked", Location: "HTML",
					Message: "Not checked: text with colours from a style block", Fix: "Mailcatcher measures colours set on the element itself. Set them there to check this text.",
					Detail: map[string]string{"reason": "styles"},
				}
			})
		default:
			text, need := s.Color.over(s.Background), 4.5
			if s.Size >= 24 || s.Bold && s.Size >= 18.66 {
				need = 3
			}
			ratio := contrast(text, s.Background)
			if text.Hex() == s.Background.Hex() && !seen {
				return true // the usual way to hide a preheader
			}
			measured++
			if ratio < need {
				low.add(fmt.Sprint(text.Hex(), s.Background.Hex(), need), n, func() model.Finding {
					suggested := passing(text, s.Background, need).Hex()
					return model.Finding{
						Rule: "a11y.contrast", Severity: "warning", Location: "HTML",
						Message: describe(n) + " is hard to read",
						Fix:     fmt.Sprintf("The contrast is %s:1 and needs %s:1. Use %s or a stronger colour.", oneDecimal(ratio), shortNumber(need), suggested),
						Detail: map[string]string{
							"ratio": oneDecimal(ratio), "needs": shortNumber(need), "color": text.Hex(),
							"background": s.Background.Hex(), "suggested": suggested,
						},
					}
				})
			}
		}
		seen = true
		return true
	})
	for _, g := range []groups{low, small, vague, unknown} {
		p.reportAll(g)
	}
	if measured > 0 && len(low.list)+len(unknown.list) == 0 {
		p.pass("a11y.contrast", "HTML", "Text has enough contrast")
	}
	if sized > 0 && len(small.list) == 0 {
		p.pass("a11y.small_text", "HTML", "Text is large enough")
	}
	if links > 0 && len(vague.list) == 0 {
		p.pass("a11y.link_text", "HTML", "Links say where they go")
	}
}

var vagueText = names("click clickhere here more link this thislink readmore learnmore tap taphere go clickthislink clicktoview")

func inspectLinkText(n *Node, found *groups) {
	text, pictures := n.Words(), 0
	n.Walk(func(c *Node) bool {
		if c.Tag == "img" && !c.Hidden {
			pictures++
			text += " " + c.Alt
		}
		return true
	})
	if text = tidy(text); text == "" && pictures == 0 {
		return
	}
	location := fmt.Sprintf("HTML · link %d", n.number)
	if !readable(text) {
		if text == "" {
			found.add("", n, func() model.Finding {
				return model.Finding{Rule: "a11y.link_text", Severity: "warning", Location: location, Message: "Link has no text", Fix: "Give the picture alt text that says where the link goes."}
			})
		}
		return
	}
	plain := strings.ToLower(strings.Join(strings.FieldsFunc(text, func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) }), ""))
	if vagueText[plain] {
		found.add(plain, n, func() model.Finding {
			return model.Finding{Rule: "a11y.link_text", Severity: "warning", Location: location, Message: "Link text doesn’t say where it goes", Fix: "Name what the link opens, for example “View your quote”."}
		})
	}
}

func site(host string) string {
	domain, err := publicsuffix.EffectiveTLDPlusOne(host)
	if err != nil {
		return host
	}
	return domain
}

func webHost(target string) string {
	u, err := url.Parse(target)
	if err != nil || u.Scheme != "http" && u.Scheme != "https" {
		return ""
	}
	return strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
}

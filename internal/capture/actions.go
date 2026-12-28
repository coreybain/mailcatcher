package capture

import (
	"net/url"
	"regexp"
	"strings"
	"unicode"

	"mailcatcher/internal/model"
)

// A wrong code is worse than none. Every rule here needs the email to talk
// about signing in, and a value that is labelled as the code.
var (
	signingIn = regexp.MustCompile(`(?i)\b(?:sign(?:ing|ed)?[- ]?in|signin|log(?:ging|ged)?[- ]?in|login|verif(?:y|ying|ication)|authenticat\w+|one[- ]time|passcode|two[- ](?:factor|step)|2fa|mfa|otp|security code|magic (?:link|code)|reset(?:ting)? (?:your |the |my )?password|password reset|confirm (?:your |this )?(?:e-?mail|identity|account|it['’]s you))\b`)
	codeWord  = regexp.MustCompile(`(?i)\b(?:code|passcode|otp|pin)\b`)
	// Codes that belong to a purchase, a place or a machine.
	otherCode = regexp.MustCompile(`(?i)\b(?:promo(?:tion(?:al)?)?|discount|coupon|voucher|gift|referral|refer|invit(?:e|ation)|offer|post|zip|area|dial(?:ling)?|country|error|status|product|item|sort|swift|bank|branch|tracking|order|booking|reservation|reference|ref|quote|invoice|ticket|pick[- ]?up|collection|delivery|door|gate|entry|room|locker|building|alarm|qr|bar|source|tax|vat|event|class|meeting|conference|dress|colou?r|unlock|redeem|checkout|supplier|cost|cabin|property|apartment|wi-?fi|safe|lockbox|parking|garage)[- ]?(?:card |access |entry )?(?:code|pin|number|no)\b|\b(?:postcode|zipcode|barcode)\b`)
	// The code is for a shop or a door, whatever it is called.
	elsewhere = regexp.MustCompile(`(?i)% off\b|\bdiscount|\bsave\b|\bsale\b|\bfree shipping\b|\bat (?:the )?(?:checkout|gate|door|desk|counter|reception|kiosk|entrance|property|cabin)\b|\bcheck[- ]?in\b`)
	// Airlines and hotels call their booking reference a confirmation code.
	confirmation = regexp.MustCompile(`(?i)\bconfirmation (?:code|pin)\b`)
	trip         = regexp.MustCompile(`(?i)\b(?:booking|booked|reservation|reserved|flight|itinerary|trip|stay|order|appointment|delivery|tickets?)\b`)
	// A number after one of these names a thing, not a code.
	numbered = regexp.MustCompile(`(?i)(?:\b(?:no\.?|number|ref(?:erence)?|order|invoice|quote|booking|ticket|account|acct|case|phone|tel|call|fax|mobile|text us on|ext|abn|acn|vat|gst|flight|room|level|unit|suite|floor|year|since|ending(?: in| with)?|po box|box|road|street|st|avenue|ave|nsw|vic|qld|tas|act|total|amount|usd|aud|nzd|gbp|eur|id)|[#$€£¥+])[ :]*$`)
	measure  = regexp.MustCompile(`(?i)^\s*(?:%|(?:st|nd|rd|th|px|kb|mb|gb|am|pm|km|kg|x)\b|(?:-?\s*)(?:minutes?|mins?|hours?|hrs?|days?|weeks?|months?|years?|seconds?|items?|people|guests|nights?|points|dollars|euros|pounds|(?:usd|aud|nzd|gbp|eur)|digits?|characters?|users?|emails?|messages?)\b)`)

	digitCode = regexp.MustCompile(`\d{3}[ -]\d{3}|\d{4}[ -]\d{4}|\d{2} \d{2} \d{2}|\d(?: \d){3,7}|\d{4,8}`)
	wordCode  = regexp.MustCompile(`[A-Z0-9]{3,4}-[A-Z0-9]{3,4}|[A-Z0-9]{4,8}`)
	shouted   = regexp.MustCompile(`[A-Z]{4}`)
	direct    = regexp.MustCompile(`(?i)\b(?:code|passcode|otp|pin)\b(?:\s+(?:is|below|to (?:sign in|log in|continue|verify)[^.:]{0,30}))?\s*[:=–-]?\s*$`)
	following = regexp.MustCompile(`(?i)^\s*(?:is|as) (?:your|the)\b[^.]{0,40}\b(?:code|passcode|otp|pin)\b`)
	shouting  = names("CODE CODES HERE LOGIN VERIFY SIGN CONFIRM EMAIL BELOW TEAM NOTE VALID THIS YOUR WITH FROM ENTER CLICK HELLO THANKS WELCOME PASSWORD RESET HELP NEVER SHARE EXPIRES MINUTES IMPORTANT SECURITY ACCOUNT CONTINUE UTC AEST AEDT ONCE ONLY EXPIRED OTP PIN HTML")
)

type candidate struct {
	value string
	score int
}

// best returns the highest score, or nothing when two values share it.
func best(list []candidate, least int) string {
	value, top, tied := "", 0, false
	scores := map[string]int{}
	for _, c := range list {
		scores[c.value] = max(scores[c.value], c.score)
	}
	for v, score := range scores {
		switch {
		case score > top:
			value, top, tied = v, score, false
		case score == top:
			tied = true
		}
	}
	if tied || top < least {
		return ""
	}
	return value
}

func findAction(m *model.Message, doc *Document) *model.Action {
	lines := passages(doc)
	if len(lines) == 0 {
		lines = textLines(m.Text)
	}
	subject := clip(tidy(m.Subject), maxPassageText)
	a := model.Action{Code: findCode(subject, lines)}
	a.Link, a.Label, a.OneTime = findLink(m, subject, lines, doc)
	if a == (model.Action{}) {
		return nil
	}
	return &a
}

func findCode(subject string, lines []passage) string {
	about := signingIn.MatchString(subject)
	context, booked := about, trip.MatchString(subject)
	for _, line := range lines {
		booked = booked || trip.MatchString(line.text)
		context = context || signingIn.MatchString(webAddress.ReplaceAllString(line.text, " "))
	}
	if !context {
		return ""
	}
	at := func(i int) string {
		if i < 0 || i >= len(lines) {
			return ""
		}
		return lines[i].text
	}
	var found []candidate
	scan := func(text string, node *Node, before, after string) {
		if !digits(text) && !shouted.MatchString(text) {
			return
		}
		text = webAddress.ReplaceAllString(text, " ")
		// The nearest words decide what a value on its own line is.
		label := before + " " + after
		purchase := otherCode.MatchString(text) || otherCode.MatchString(before) || elsewhere.MatchString(text) || booked && confirmation.MatchString(text+" "+label)
		for _, kind := range []*regexp.Regexp{digitCode, wordCode} {
			for _, span := range kind.FindAllStringIndex(text, 24) {
				value, left, right := text[span[0]:span[1]], text[:span[0]], text[span[1]:]
				if purchase || !standsAlone(left, right) || numbered.MatchString(left) && !direct.MatchString(left) || strings.TrimSpace(left) == "" && numbered.MatchString(before) || measure.MatchString(right) {
					continue
				}
				code := compact(value)
				if len(code) < 4 || len(code) > 8 {
					continue
				}
				words := kind == wordCode
				if words && (shouting[value] || !strings.ContainsFunc(code, unicode.IsLetter)) {
					continue
				}
				named := direct.MatchString(left) || following.MatchString(right)
				alone := !readable(left) && !readable(right) && node != nil || strings.TrimSpace(text) == value
				near := alone && codeWord.MatchString(label) && !otherCode.MatchString(label)
				if !named && !near {
					continue
				}
				close := text + " " + label
				if !about && !signingIn.MatchString(close) {
					continue
				}
				score := 0
				if named {
					score += 4
				}
				if near {
					score += 4
				}
				if about {
					score += 2
				}
				if node != nil {
					if node.Style.Size >= 20 {
						score += 2
					}
					if node.Style.Bold || node.Own["letter-spacing"] != "" {
						score++
					}
				}
				if doubtful(code) && !(named || node != nil && node.Style.Size >= 20) {
					continue
				}
				if words && !strings.ContainsFunc(code, unicode.IsDigit) {
					score-- // letters alone are more often a word
				}
				found = append(found, candidate{value: code, score: score})
			}
		}
	}
	scan(subject, nil, "", "")
	for i, line := range lines {
		text, before := line.text, at(i-1)
		// Some emails draw one box per digit.
		if len(text) == 1 && len(before) == 1 {
			continue
		}
		if len(text) == 1 {
			end := i
			for end < len(lines) && len(lines[end].text) == 1 && unicode.IsDigit(rune(lines[end].text[0])) {
				end++
			}
			if digits := end - i; digits >= 4 && digits <= 8 {
				text = ""
				for _, digit := range lines[i:end] {
					text += digit.text
				}
				scan(text, line.node, before, at(end))
			}
			continue
		}
		if !codeWord.MatchString(before) && at(i-2) != "" && len(before) < 80 {
			before = at(i-2) + " " + before
		}
		scan(text, line.node, before, at(i+1))
	}
	return best(found, 6)
}

func compact(value string) string {
	return strings.NewReplacer(" ", "", "-", "").Replace(value)
}

// standsAlone rejects part of a longer value, such as HL-2841, 10:42 or 4.50.
func standsAlone(left, right string) bool {
	if left != "" {
		last := []rune(left)[len([]rune(left))-1]
		if unicode.IsLetter(last) || unicode.IsDigit(last) || strings.ContainsRune("-./:_#$€£¥+@,", last) && !strings.HasSuffix(left, ": ") && !strings.HasSuffix(strings.ToLower(left), "code:") {
			return false
		}
		// A phone number continues past the part that looks like a code.
		if t := strings.TrimRight(left, " ()-"); t != "" && t != left && unicode.IsDigit(rune(t[len(t)-1])) {
			return false
		}
	}
	if right != "" {
		first := []rune(right)[0]
		if unicode.IsLetter(first) || unicode.IsDigit(first) || strings.ContainsRune("-/:_@", first) {
			return false
		}
		if strings.ContainsRune(".,", first) && len(right) > 1 && unicode.IsDigit(rune(right[1])) {
			return false
		}
		if t := strings.TrimLeft(right, " ()-"); t != "" && t != right && unicode.IsDigit(rune(t[0])) {
			return false
		}
	}
	return true
}

// doubtful values need a direct label: a year, or a run such as 0000.
func doubtful(code string) bool {
	return len(code) == 4 && (code[:2] == "19" || code[:2] == "20") || strings.Trim(code, code[:1]) == ""
}

type intent struct {
	name        string
	text, about *regexp.Regexp
}

// The link's own words and the email's words must agree.
var intents = []intent{
	{"Reset password", regexp.MustCompile(`(?i)\breset\b(?:.{0,12}\bpassword\b|$)|\b(?:choose|create|set|pick) (?:a |your |my )?(?:new )?password\b|\bchange (?:my |your )?password\b`),
		regexp.MustCompile(`(?i)\b(?:reset|forgot(?:ten)?|new|change)\b.{0,20}\bpassword\b|\bpassword reset\b`)},
	{"Verify email", regexp.MustCompile(`(?i)\b(?:verify|confirm)\b(?:$|.{0,14}\b(?:e-?mail|address|account|identity|it['’]s me|sign[- ]?(?:in|up))\b)|\bactivate (?:my |your )?account\b`),
		regexp.MustCompile(`(?i)\b(?:verify|confirm|activate|verification|confirmation)\b.{0,24}\b(?:e-?mail|address|account|identity|sign[- ]?(?:in|up))\b|\b(?:e-?mail|account) (?:verification|confirmation|activation)\b`)},
	{"Sign in", regexp.MustCompile(`(?i)\b(?:sign|log)[- ]?in\b|\bmagic link\b`),
		regexp.MustCompile(`(?i)\b(?:sign|log)(?:ging|ing)?[- ]?in\b|\bmagic link\b|\blogin\b`)},
}

func findLink(m *model.Message, subject string, lines []passage, doc *Document) (link, label string, oneTime bool) {
	type option struct {
		label  string
		intent string
	}
	options := map[string]option{}
	var found []candidate
	// A long email can hold thousands of links. Read its words once.
	said := map[string]bool{}
	says := func(in intent, body string) bool {
		if _, known := said[in.name]; !known {
			said[in.name] = in.about.MatchString(body)
		}
		return said[in.name]
	}
	consider := func(target, text string, button bool, body string) {
		if webHost(target) == "" || len(target) > 4096 || len(text) > 120 {
			return
		}
		for _, in := range intents {
			if !in.text.MatchString(text) {
				continue
			}
			token, about := oneTimeLink(target), in.about.MatchString(subject)
			// "Sign in" sits in the footer of many emails. Without a token or
			// a subject that says so, it is only a way back to the site.
			if !about && !(token && says(in, body)) {
				return
			}
			score := 4
			if about {
				score += 3
			}
			if token {
				score += 2
			}
			if button {
				score++
			}
			if _, known := options[target]; !known {
				options[target] = option{text, in.name}
			}
			found = append(found, candidate{target, score})
			return
		}
	}
	if doc != nil {
		var body strings.Builder
		linked := map[string]bool{}
		doc.Body.Walk(func(n *Node) bool {
			if n.Link != "" {
				linked[n.Words()] = true
			}
			return true
		})
		for _, line := range lines {
			if !linked[line.text] && body.Len() < 64<<10 {
				body.WriteString(line.text)
				body.WriteByte('\n')
			}
		}
		words := body.String()
		doc.Body.Walk(func(n *Node) bool {
			if n.Hidden {
				return false
			}
			if n.Tag == "a" && n.Link != "" {
				consider(n.Link, n.Words(), n.Button(), words)
			}
			return true
		})
	} else {
		for i, line := range lines {
			for _, span := range plainLink.FindAllStringIndex(line.text, 4) {
				text := strings.TrimRight(tidy(line.text[:span[0]]), " :<([")
				if text == "" && i > 0 {
					text = strings.TrimRight(lines[i-1].text, " :")
				}
				consider(trimLink(line.text[span[0]:span[1]]), text, false, m.Text[:min(len(m.Text), 64<<10)])
			}
		}
	}
	link = best(found, 6)
	if link == "" {
		return "", "", false
	}
	label = options[link].label
	if doc == nil || len([]rune(label)) > 40 {
		label = options[link].intent
	}
	return link, label, oneTimeLink(link)
}

var tokenKeys = names("t token tok code key k sig signature hash otp ticket auth secret nonce verification confirmation_token reset_token access_token login_token invitation_token oobcode magic jwt")

func oneTimeLink(target string) bool {
	u, err := url.Parse(target)
	if err != nil {
		return false
	}
	for key, values := range u.Query() {
		for _, value := range values {
			if tokenKeys[strings.ToLower(key)] && len(value) >= 4 || random(value) {
				return true
			}
		}
	}
	for part := range strings.SplitSeq(u.Path+"/"+u.Fragment, "/") {
		if random(part) {
			return true
		}
	}
	return false
}

// random spots a token by its length and mix, so a page name never counts.
func random(s string) bool {
	if len(s) < 16 || strings.ContainsAny(s, " /") {
		return false
	}
	return mixed(s) && entropy(s) >= 3
}

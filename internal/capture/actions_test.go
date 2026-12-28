package capture

import (
	"strings"
	"testing"

	"mailcatcher/internal/model"
)

func email(subject, body string) string {
	return "From: Studio <login@studio.test>\r\nTo: Priya Shah <priya@northside.test>\r\n" +
		"Date: Wed, 10 Jun 2026 09:41:02 +1000\r\nMessage-ID: <a1@studio.test>\r\n" +
		"Subject: " + subject + "\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" + body
}

func plainEmail(subject, body string) string {
	return strings.Replace(email(subject, strings.ReplaceAll(body, "\n", "\r\n")), "text/html", "text/plain", 1)
}

func parseEmail(raw string) *model.Message {
	return Parse([]byte(raw), "bounce@studio.test", []string{"priya@northside.test"})
}

func TestCodes(t *testing.T) {
	const box = `<div><span style="font-size:31px;font-weight:700;letter-spacing:5px">`
	for _, tc := range []struct{ name, subject, body, code string }{
		{"split digits in their own box", "Your QuoteCloud sign-in link", `<h1>Sign in to QuoteCloud</h1><p>Use this code to finish signing in. It lasts 10 minutes.</p>` + box + `482 913</span></div><p>Or open the link on this device.</p>`, "482913"},
		{"sentence", "Verify your email", `<p>Your verification code is 7204. It expires in 15 minutes.</p>`, "7204"},
		{"bold in a sentence", "Sign in to Studio", `<p>Your code is <b>119604</b> and works once.</p>`, "119604"},
		{"code before the words", "Studio login", `<p>730225 is your Studio login code.</p>`, "730225"},
		{"subject and body agree", "905118 is your Studio verification code", `<p>Enter 905118 to sign in.</p>`, "905118"},
		{"only in the subject", "905118 is your Studio verification code", `<p>Enter it to finish.</p>`, "905118"},
		{"one box per digit", "Confirm your email address", `<p>Your code</p><table><tr><td>4</td><td>8</td><td>2</td><td>9</td><td>1</td><td>3</td></tr></table><p>Do not share it.</p>`, "482913"},
		{"spaced digits", "Your one-time code", `<p>Your one-time code:</p><p>4 8 2 9 1 3</p>`, "482913"},
		{"letters and digits", "Your login code", `<p>Login code: KX7-PQ2</p>`, "KX7PQ2"},
		{"letters in a box", "Sign in to Studio", `<p>Enter this code:</p>` + box + `BCDFGH</span></div>`, "BCDFGH"},
		{"labelled year shape", "Your sign-in code", `<p>Your sign-in code is 2031</p>`, "2031"},
		{"beside a footer address", "Your sign-in code", `<p>Your code:</p>` + box + `264870</span></div><p>Studio, 14 Wharf Road<br>Melbourne VIC<br>3000</p><p>Call 1300 555 123</p>`, "264870"},
		{"beside an order number", "Verify your order email", `<p>Order 48213</p><p>Your verification code is 551397</p>`, "551397"},
		{"label ends with sign in", "Your Studio code", `<p>Use this code to sign in</p>` + box + `482913</span></div>`, "482913"},
		{"confirmation code", "Studio confirmation code: KQ7-X2M", `<p>Confirm your email address</p><p>Enter your confirmation code and we'll help you get signed in.</p><div style="font-size:30px">KQ7-X2M</div>`, "KQ7X2M"},
		{"dash between groups", "Two-factor code", `<p>Security code:</p><p><strong>551-397</strong></p>`, "551397"},

		{"quote number", "Your quote Q-204100 is ready", `<h1>Quote 204100</h1><p>Sign in to see quote 204100.</p>`, ""},
		{"quote code label", "Quote ready", `<p>Quote code: 204100</p><a href="https://studio.test/login">Sign in</a>`, ""},
		{"order total", "Sign in to pay", `<p>Total</p><p>4620</p><p>Sign in to pay $4620 or 4620.00 today.</p>`, ""},
		{"amount beside code words", "Your security code settings", `<p>We charged $4820 to your card.</p>`, ""},
		{"phone", "Sign in help", `<p>Lost your code? Call 9555 1234 or 1300 555 123.</p>`, ""},
		{"phone on its own", "Sign in help", `<p>Lost your security code?</p><p>Call us</p><p>+61 3 9555 1234</p>`, ""},
		{"year", "Your sign-in is changing", `<p>From July 2026 you will need a code to sign in.</p><p>© 2026 Studio</p>`, ""},
		{"year on its own", "New sign-in code rules", `<p>What changes about your code in</p><p>2026</p>`, ""},
		{"postcode", "Verify your address", `<p>Is this postcode right?</p><p>3000</p>`, ""},
		{"address lines", "Sign in to Studio", `<p>Open the link to sign in.</p><p>14 Wharf Road<br>Melbourne VIC<br>3000</p>`, ""},
		{"duration", "Sign in to Studio", `<p>Your code lasts</p><p>1440 minutes</p>`, ""},
		{"booking code", "Your booking confirmation", `<p>Your booking code is HL2841.</p><a href="https://studio.test/login">Log in to manage it</a>`, ""},
		{"airline confirmation code", "Your flight to Hobart", `<p>Sign in to manage your trip. Your confirmation code:</p>` + box + `KQ7X2M</span></div>`, ""},
		{"meeting passcode", "Priya is inviting you to a meeting", `<p>Meeting ID: 885 1234 5678<br>Passcode: 482913</p><p>Sign in to join</p>`, ""},
		{"meeting dial-in", "Standup", `<p>Join, or dial +61 2 9051 4567 PIN: 482913552#</p><p>Log in to change it</p>`, ""},
		{"order and tracking", "Order 48213 confirmed", `<p>Tracking number: 1Z999AA10123456784</p><p>Log in to your account</p><p>14 Wharf Rd, Melbourne VIC 3000</p>`, ""},
		{"promo code", "Verify your email for 20% off", `<p>Use promo code SAVE20 at checkout.</p>`, ""},
		{"discount in a box", "Sign in and save", `<p>Your discount code</p>` + box + `SAVE20</span></div>`, ""},
		{"offer without the word promo", "Sign in and save", `<p>Use code SAVE20 for 20% off.</p>`, ""},
		{"cabin access code", "Your stay", `<p>Your cabin access code is 4829.</p><p>Log in to manage your booking.</p>`, ""},
		{"code at the door", "Sign in on arrival", `<p>Enter code 4829 at the door.</p>`, ""},
		{"card ending", "Verify your account", `<p>Your security code is on the back of the card ending</p><p>4242</p>`, ""},
		{"pickup pin", "Your order is ready", `<p>Your pickup PIN is 4829. Log in to change the time.</p>`, ""},
		{"no sign-in words", "Your code", `<p>Your code is 482913</p>`, ""},
		{"two codes", "Your sign-in codes", `<p>Your code is 482913</p><p>Your code is 119604</p>`, ""},
		{"code in a link", "Sign in", `<p>Sign in: https://studio.test/code/482913</p>`, ""},
		{"shouted word", "Your login code", `<p>Your code</p><p>EXPIRED</p>`, ""},
		{"time", "Your sign-in code", `<p>Requested code at</p><p>10:42</p>`, ""},
		{"hidden", "Your sign-in code", `<div style="display:none">Your code is 482913</div><p>Open the app.</p>`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := ""
			if a := parseEmail(email(tc.subject, tc.body)).Action; a != nil {
				got = a.Code
			}
			if got != tc.code {
				t.Errorf("got %q, want %q", got, tc.code)
			}
		})
	}
}

func TestPlainTextActions(t *testing.T) {
	m := parseEmail(plainEmail("Your sign-in code", "Hi Priya,\n\nYour code is 482 913\n\nOr sign in here:\nhttps://studio.test/auth?t=8f2c91\n\nStudio, 14 Wharf Road, Melbourne 3000\n"))
	want := model.Action{Code: "482913", Link: "https://studio.test/auth?t=8f2c91", Label: "Sign in", OneTime: true}
	if m.Action == nil || *m.Action != want {
		t.Errorf("got %+v", m.Action)
	}
	if m := parseEmail(plainEmail("Invoice 48213", "Total 4620\nhttps://studio.test/pay/48213\n")); m.Action != nil {
		t.Errorf("invoice: %+v", m.Action)
	}
}

func TestActionLinks(t *testing.T) {
	const token = "https://studio.test/auth?t=8f2c"
	for _, tc := range []struct {
		name, subject, body, link, label string
		once                             bool
	}{
		{"magic link", "Your Studio sign-in link", `<a href="` + token + `">Sign in</a>`, token, "Sign in", true},
		{"reset", "Reset your password", `<p>This link works once.</p><a href="https://studio.test/reset?t=c71e">Choose a new password</a>`, "https://studio.test/reset?t=c71e", "Choose a new password", true},
		{"reset beats the footer", "Reset your password", `<a href="https://studio.test/reset/9f8a7b6c5d4e3f2a1b0c">Reset password</a><p><a href="https://studio.test/login">Sign in</a></p>`, "https://studio.test/reset/9f8a7b6c5d4e3f2a1b0c", "Reset password", true},
		{"verify", "Welcome", `<p>Please verify your email address to start.</p><a href="https://studio.test/v?token=abcdef">Verify email</a>`, "https://studio.test/v?token=abcdef", "Verify email", true},
		{"same link twice", "Confirm your email", `<a href="` + token + `">Confirm email</a><p><a href="` + token + `">` + token + `</a></p>`, token, "Confirm email", true},
		{"no token", "Sign in to Studio", `<a href="https://studio.test/login">Sign in</a>`, "https://studio.test/login", "Sign in", false},

		{"receipt footer", "Your receipt", `<p>Thanks for paying.</p><a href="https://studio.test/login">Sign in</a>`, "", "", false},
		{"confirm a booking", "Confirm your booking", `<a href="https://studio.test/b?token=abcdef">Confirm booking</a>`, "", "", false},
		{"review a quote", "Your quote is ready", `<a href="https://studio.test/q/2041">Review quote</a>`, "", "", false},
		{"two different links", "Sign in to Studio", `<a href="https://studio.test/a?t=1111">Sign in</a><a href="https://studio.test/b?t=2222">Sign in</a>`, "", "", false},
		{"unsafe target", "Sign in to Studio", `<a href="javascript:alert(1)">Sign in</a>`, "", "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var got model.Action
			if a := parseEmail(email(tc.subject, tc.body)).Action; a != nil {
				got = *a
			}
			if got.Link != tc.link || got.Label != tc.label || got.OneTime != tc.once {
				t.Errorf("got %+v", got)
			}
		})
	}
}

package capture

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestPrivacy(t *testing.T) {
	const random = "7f3Kq92LmZxP04tYvB8sWc1R"
	for _, tc := range []struct{ name, body, rule, message, secret string }{
		{"product key", `<p>Here is the key you asked for.</p><p>studio_live_EXAMPLE7f3Kq92LmZx</p>`, "privacy.api_key", "API key in the email body", "EXAMPLE7f3Kq92LmZx"},
		{"provider key", `<p>Use sk-ant-` + random + `</p>`, "privacy.api_key", "API key in the email body", random},
		{"labelled secret", `<p>Client secret: ` + random + `</p>`, "privacy.api_key", "API key in the email body", random},
		{"label above", `<p>Your API token</p><code>` + random + `</code>`, "privacy.api_key", "API key in the email body", random},
		{"password", `<p>Your temporary password is Harbour#92</p>`, "privacy.password", "Password in the email body", "Harbour#92"},
		{"password in a table", `<table><tr><td>Password</td><td>xK7!pq2</td></tr></table>`, "privacy.password", "Password in the email body", "xK7!pq2"},
		{"card number", `<p>Card 4242 4242 4242 4242</p>`, "privacy.card", "Card number in the email body", "4242 4242"},
		{"amex", `<p>3782-822463-10005</p>`, "privacy.card", "Card number in the email body", "822463"},
		{"card details", `<p>Hi Priya Shah,</p><p>Billing card ending 4242, expires 08/29.</p>`, "privacy.personal", "Name and card details", "4242"},
		{"card details without a name", `<p>Billing card ending 4242, expires 08/29.</p>`, "privacy.personal", "Card details", "4242"},
		{"birth date", `<p>Date of birth: 14 March 1988</p>`, "privacy.personal", "Date of birth in the email body", "1988"},
		{"identity", `<p>Passport number: PA1234567</p>`, "privacy.personal", "Identity number in the email body", "1234567"},

		{"publishable key name", `<p>Your API key has changed. Open the dashboard to see it.</p>`, "", "", ""},
		{"key in a link", `<p>API key: https://studio.test/keys/` + random + `</p>`, "", "", ""},
		{"long words", `<p>API key: documentation_and_examples_for_teams</p>`, "", "", ""},
		{"password sentence", `<p>Your password is about to expire. Password: required</p>`, "", "", ""},
		{"password rule", `<p>Password must have 8+ characters.</p>`, "", "", ""},
		{"password placeholder", `<p>Password: {{password1}}</p>`, "", "", ""},
		{"one-time password", `<p>Your one-time password is 482913</p>`, "", "", ""},
		{"hidden password", `<p>Password: ••••••••</p>`, "", "", ""},
		{"fails the checksum", `<p>Card 4242 4242 4242 4241</p>`, "", "", ""},
		{"tracking number", `<p>Tracking 4111111111111111 left the depot</p>`, "", "", ""},
		{"last four only", `<p>Paid with Visa ending 4242.</p>`, "", "", ""},
		{"offer expiry", `<p>Order ending 4242 expires 08/29/2027.</p>`, "", "", ""},
		{"phone and dates", `<p>Call 1300 555 123 before 11/01/2027. ABN 51 824 753 556.</p>`, "", "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := parseEmail(email("Your account", tc.body))
			var got []string
			for _, f := range m.Findings {
				if !strings.HasPrefix(f.Rule, "privacy.") {
					continue
				}
				got = append(got, f.Rule+" "+f.Message)
				encoded, _ := json.Marshal(f)
				if tc.secret != "" && strings.Contains(string(encoded), tc.secret) {
					t.Errorf("the finding repeats the secret: %s", encoded)
				}
				if text := content(element(t, m, f.Path)); !strings.Contains(text, tc.secret) {
					t.Errorf("path %s holds %q", f.Path, text)
				}
			}
			want := []string{tc.rule + " " + tc.message}
			if tc.rule == "" {
				want = nil
			}
			if strings.Join(got, "; ") != strings.Join(want, "; ") {
				t.Errorf("got %q, want %q", got, want)
			}
		})
	}
}

func TestPrivacyReportsBothPartsOnce(t *testing.T) {
	const key = "studio_live_EXAMPLE7f3Kq92LmZx"
	raw := "Subject: Key\r\nContent-Type: multipart/alternative; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nKey: " + key +
		"\r\n--b\r\nContent-Type: text/html\r\n\r\n<p>" + key + "</p>\r\n--b--\r\n"
	found := findings(parseEmail(raw), "privacy.api_key", "error")
	if len(found) != 1 || found[0].Location != "HTML" || found[0].Detail["prefix"] != "studio_live_" {
		t.Errorf("%+v", found)
	}
	found = findings(parseEmail(strings.Replace(raw, "<p>"+key, "<p>Open Studio", 1)), "privacy.api_key", "error")
	if len(found) != 1 || found[0].Message != "API key in the plain-text version" || found[0].Path != "" {
		t.Errorf("%+v", found)
	}
}

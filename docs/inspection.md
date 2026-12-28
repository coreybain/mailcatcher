# Inspecting captured mail

The [interactive mockup](mockups/inspector.html) uses fictional data. It shows the proposed experience for one booking confirmation. It does not parse real email.

## What the developer sees

Run 42 checked that the message contained `HL-2841` and one link. Both assertions passed. The link points to localhost and the email has no plain-text alternative. Those are separate findings. Selecting the warning count opens **Checks**.

Expand a finding to see the affected part, its effect on the reader and a suggested fix. **Preview fixes** simulates a revised email and estimates its size. It never changes the original, visits a link or adds a capture to history. The preview has no SMTP timing or test results of its own. To verify a real fix, send the revised template through the same development server and inspect the new capture.

In the inbox, show the most severe issue and its count in words as well as colour. Keep repeat warnings in the inbox. Offer one notification per watched run when it crosses the developer's chosen threshold. Omit recipients and message content from lock-screen notifications.

## Inspection rules

| Result | Examples | What to do |
| --- | --- | --- |
| Error | Missing From or Date, malformed MIME boundary, a referenced inline image missing from the message, an API key or password in the email | Identify the header or part and explain what to change. Keep the original available. |
| Warning | Localhost or staging link, missing plain-text alternative in an HTML email, absent Message-ID, missing image alt attribute, likely unexpanded template field, text that is hard to read, card or personal details | Report the evidence. Let the developer decide whether the issue matters in this environment. |
| Passed | The inspected rule ran and found no issue | Name the rule and its scope. An image having an alt attribute says nothing about the quality of the description. |
| Not checked | Missing input, an unreadable part, text over a picture or a check requiring external evidence | Explain what is missing. Exclude the check from passes and failures. |

Require [From and Date](https://www.rfc-editor.org/rfc/rfc5322.html#section-3.6). Treat a [missing Message-ID](https://www.rfc-editor.org/rfc/rfc5322.html#section-3.6.4) as a warning. A plain-text alternative is a product recommendation. When the sender supplies both, place the simpler alternative first in [multipart/alternative](https://www.rfc-editor.org/rfc/rfc2046.html#section-5.1.4). An [empty alt attribute](https://www.w3.org/WAI/tutorials/images/decorative/) is valid for decorative artwork.

## Design checks

| Rule | Reports |
| --- | --- |
| `a11y.contrast` | Text below the [WCAG contrast minimum](https://www.w3.org/TR/WCAG22/#contrast-minimum). That is 4.5:1, or 3:1 from 24 px and for bold from 18.66 px. `detail` has `ratio`, `needs`, `color`, `background` and `suggested`, the nearest shade of the same hue that passes. |
| `a11y.small_text` | Text under 13 px. `detail` has `size` and `suggested`. |
| `a11y.link_text` | Links that say only "click here", "read more" or similar, and picture links with no alt text. |

Colour and size come from inline styles and older attributes such as `bgcolor`, including what an element inherits. Contrast is `unchecked` when the text sits over a picture or gradient, or when a style block sets its colours, because the check reads only what is set on the element. `detail.reason` is `picture`, `styles` or `markup`. The check skips a link with no colour of its own, because each mail app picks that colour.

The same problem in several places is one finding. `detail.count` gives the number of places and `detail.paths` lists up to 50 of them, separated by spaces.

## Private details

| Rule | Severity | Reports |
| --- | --- | --- |
| `privacy.api_key` | Error | A key with a known provider prefix, a key shaped like `product_live_…`, a private key block, or a long random value labelled as a key, token or secret. `detail.prefix` has the public prefix when there is one. |
| `privacy.password` | Error | A value labelled as a password. One-time codes don't count. |
| `privacy.card` | Warning | A full card number with a valid check digit. |
| `privacy.personal` | Warning | A card's last four digits with its expiry date, a date of birth, or an identity number. `detail.found` names the kinds of detail. |

A finding never repeats the value it found. These rules look for known shapes, so an email with no privacy finding can still hold private details.

## Links

`link.localhost` reports each link to the computer that sent the email. `link.staging` reports each host with a name such as `staging`, `stage`, `uat`, `preview` or `qa` in front of its domain. `detail` has `host` and `links`, the number of links that open it.

## Style blocks

The preview keeps an email's own `<style>` rules, so phone layouts and dark mode look as the sender wrote them. The service rebuilds the rules from an allowlist. It keeps type, colour and layout properties, width conditions and `prefers-color-scheme`. It drops anything that could load a file, position an element over another, animate or add text. Rules for print or for one mail app are dropped too.

Phone rules follow the width chosen in View As, not the size of the window. An email with dark rules of its own shows those in the dark preview. Any other email gets simulated colours. Only the Mac app has a dark preview.

## Image previews

Embedded PNG, JPEG, GIF and WebP images can display offline. For remote images, use the image menu in Preview. **Load Once** applies while viewing that message. **Always Allow** remembers the exact host on this device. Other hosts, including subdomains, still need permission. Use **Stop Trusting This Host** in the same menu to undo that choice.

Loading an image can reveal when you opened the email. The relay fetches images for fleet messages and the listener fetches them for local messages. Both accept public HTTPS image hosts on port 443, omit cookies and credentials, and refuse redirects. The reader receives a static preview with embedded images. The original message and its checks stay unchanged.

## Details and analytics

Keep the [SMTP envelope](https://www.rfc-editor.org/rfc/rfc5321.html#section-4.1.1) separate from the author, visible recipients and reply address in the message headers. A bounce address can differ from From. A blind copy can appear only in the envelope. Neither difference warrants an automatic error.

Show selected headers, part types and encodings, inline image references, attachment names and sizes, and original link targets. Link findings point into the source. Do not load remote images, follow redirects or visit one-time links during inspection.

Compare captures from one project that share an explicit template identifier or the same layout. A group matched by layout is a suggestion until someone names it. Do not guess based on the subject alone. Count a capture once, even if the listener retries its upload. Mark history as partial when a workstation has unsynced mail.

| Metric | Definition |
| --- | --- |
| Size | Encoded message bytes including headers, MIME framing and body parts. Display decimal KB. Exclude SMTP commands and assets referenced only by URL. |
| SMTP time | Elapsed time from MAIL FROM through parsing on the listener. This excludes the final database write, which must succeed before the SMTP client receives confirmation. Relay sync and external delivery are separate. |
| Warnings | Number of warning findings on that capture. Count each affected message once in the summary of messages with warnings. |
| Links | Distinct link targets across the HTML and plain-text alternatives. The same URL in both counts once for `--links 1`. Image sources count separately. |

The example uses seven captures. Run 42 grew by 12 KB and lost its plain-text part. Four captures had warnings. The median local SMTP time is 29 ms. The sample records no recipient opens, clicks or inbox placement.

## Agent contract

The [service mockup](mockups/terminal.html) shows CLI and MCP examples. Both must check that the caller has access to the requested run. The run number alone grants no access. Agents receive results for their own messages only. Cross-run analytics belong to the developer.

Return a stable rule ID, severity, part location and suggested fix for each finding. Keep message bodies and full URLs out of default logs. The sample uses `link.localhost` and `mime.no_plain_text`. Make warnings advisory by default. With `--fail-on warning`, warnings or errors produce a failing exit status. Rules that start with `a11y.` or `privacy.` don't count towards `--fail-on` unless you pass `--design`, so tests written before these rules keep their result. Distinguish an inspection that could not run from a clean result.

## What local capture cannot prove

The inspector leaves three production checks open. [SPF](https://www.rfc-editor.org/rfc/rfc7208.html#section-4.1) depends on the sending IP and identity that a receiver sees. [DKIM](https://www.rfc-editor.org/rfc/rfc6376.html#section-6.1) needs a signature and the corresponding verification key. A downstream sender might sign after local capture. [DMARC](https://www.rfc-editor.org/rfc/rfc9989.html#section-4.4) needs an authenticated domain aligned with the From domain. In this example none of those results is available.

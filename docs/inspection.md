# Inspecting captured mail

The [interactive mockup](mockups/inspector.html) uses fictional data. It shows the proposed experience for one booking confirmation. It does not parse real email.

## What the developer sees

Run 42 checked that the message contained `HL-2841` and one link. Both assertions passed. The link points to localhost and the email has no plain-text alternative. Those are separate findings. Selecting the warning count opens **Checks**.

Expand a finding to see the affected part, its effect on the reader and a suggested fix. **Preview fixes** simulates a revised email and estimates its size. It never changes the original, visits a link or adds a capture to history. The preview has no SMTP timing or test results of its own. To verify a real fix, send the revised template through the same development server and inspect the new capture.

In the inbox, show the most severe issue and its count in words as well as colour. Keep repeat warnings in the inbox. Offer one notification per watched run when it crosses the developer's chosen threshold. Omit recipients and message content from lock-screen notifications.

## Inspection rules

| Result | Examples | What to do |
| --- | --- | --- |
| Error | Missing From or Date, malformed MIME boundary, a referenced inline image missing from the message | Identify the header or part and explain what to change. Keep the original available. |
| Warning | Localhost link, missing plain-text alternative in an HTML email, absent Message-ID, missing image alt attribute, likely unexpanded template field | Report the evidence. Let the developer decide whether the issue matters in this environment. |
| Passed | The inspected rule ran and found no issue | Name the rule and its scope. An image having an alt attribute says nothing about the quality of the description. |
| Not checked | Missing input, an unreadable part or a check requiring external evidence | Explain what is missing. Exclude the check from passes and failures. |

Require [From and Date](https://www.rfc-editor.org/rfc/rfc5322.html#section-3.6). Treat a [missing Message-ID](https://www.rfc-editor.org/rfc/rfc5322.html#section-3.6.4) as a warning. A plain-text alternative is a product recommendation. When the sender supplies both, place the simpler alternative first in [multipart/alternative](https://www.rfc-editor.org/rfc/rfc2046.html#section-5.1.4). An [empty alt attribute](https://www.w3.org/WAI/tutorials/images/decorative/) is valid for decorative artwork.

## Details and analytics

Keep the [SMTP envelope](https://www.rfc-editor.org/rfc/rfc5321.html#section-4.1.1) separate from the author, visible recipients and reply address in the message headers. A bounce address can differ from From. A blind copy can appear only in the envelope. Neither difference warrants an automatic error.

Show selected headers, part types and encodings, inline image references, attachment names and sizes, and original link targets. Link findings point into the source. Do not load remote images, follow redirects or visit one-time links during inspection.

Compare retained captures for one project and an explicit template identifier. Do not guess based on the subject alone. Without that identifier, show per-message figures and explain why there is no comparison. Count a capture once, even if the listener retries its upload. Expired messages leave the comparison. Mark history as partial when a workstation has unsynced mail.

| Metric | Definition |
| --- | --- |
| Size | Encoded message bytes including headers, MIME framing and body parts. Display decimal KB. Exclude SMTP commands and assets referenced only by URL. |
| SMTP time | Elapsed time from MAIL FROM through parsing on the listener. This excludes the final database write, which must succeed before the SMTP client receives confirmation. Relay sync and external delivery are separate. |
| Warnings | Number of warning findings on that capture. Count each affected message once in the summary of messages with warnings. |
| Links | Distinct link targets across the HTML and plain-text alternatives. The same URL in both counts once for `--links 1`. Image sources count separately. |

The example uses seven captures. Run 42 grew by 12 KB and lost its plain-text part. Four captures had warnings. The median local SMTP time is 29 ms. The sample records no recipient opens, clicks or inbox placement.

## Agent contract

The [service mockup](mockups/terminal.html) shows CLI and MCP examples. Both must check that the caller has access to the requested run. The run number alone grants no access. Agents receive results for their own messages only. Cross-run analytics belong to the developer.

Return a stable rule ID, severity, part location and suggested fix for each finding. Keep message bodies and full URLs out of default logs. The sample uses `link.localhost` and `mime.no_plain_text`. Make warnings advisory by default. With `--fail-on warning`, warnings or errors produce a failing exit status. Distinguish an inspection that could not run from a clean result.

## What local capture cannot prove

The inspector leaves three production checks open. [SPF](https://www.rfc-editor.org/rfc/rfc7208.html#section-4.1) depends on the sending IP and identity that a receiver sees. [DKIM](https://www.rfc-editor.org/rfc/rfc6376.html#section-6.1) needs a signature and the corresponding verification key. A downstream sender might sign after local capture. [DMARC](https://www.rfc-editor.org/rfc/rfc9989.html#section-4.4) needs an authenticated domain aligned with the From domain. In this example none of those results is available.

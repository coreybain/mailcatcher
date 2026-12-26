# Testing tagged emails

The [interactive example](mockups/inspector.html#tags) edits sample data in memory. Reloading restores the original tags. To try the live comparison, launch the Mac app and run `make demo`. The [agent guide](agents.md) covers CLI and MCP calls.

## Find a message

Choose a subject to edit its tags. Type a tag and press Enter to add it. Remove a tag with its close button. Mailcatcher trims surrounding spaces and compares names in lowercase. Editing tags leaves the captured email and its source intact.

Select several tags to require all of them. In the example, `checkout` matches both booking versions and the receipt. Add `variant-b` to select just the compact version. Choose **All** to clear filters. Project filters can include ordinary mail. Agent queries are always limited to the agent's own run.

For automated tests, supply the labels when the development server sends the email. These development headers describe version B.

```text
X-Mailcatcher-Project: Harbour
X-Mailcatcher-Template: booking-compact
X-Mailcatcher-Experiment: cabin-confirmation
X-Mailcatcher-Tags: checkout, booking, variant-b
```

The listener records the original headers and seeds the editable tags. Keep these fields out of production sends. The listener determines run ownership separately using the run's SMTP settings. A label in an email cannot grant access or move the message to another run.

## Sync an edit

An edit in a paired reader reaches the relay first. The originating listener fetches changed labels on its next heartbeat, normally within 20 seconds and more often during an active run. A disconnected listener receives pending edits after it reconnects, provided the capture still exists. If an agent replaced the local labels before an older reader edit arrived, the newer local revision wins. Another workstation or test run cannot claim the capture by choosing the same labels.

## Compare two versions

The [A/B example](mockups/inspector.html#compare) compares a large illustrated email with a compact version. The inspector's original message is A. The suggested fixes preview is only a simulation and cannot be B. The booking history tracks the original template. B is a separate captured template in the same experiment.

| Run 42 | A · m82 | B · m83 |
| --- | --- | --- |
| Variant tag | `variant-a` | `variant-b` |
| Booking reference | HL-2841 | HL-2841 |
| Distinct links | 1 | 1 |
| Plain-text alternative | Missing | Present |
| HTTPS destination | No | Yes |
| Test result | 2 of 4 passed | 4 of 4 passed |

The earlier two assertions checked only the reference and link count. **Check both emails** also requires plain text and HTTPS. It inspects the captured data without visiting the destination. A better result on these checks says nothing about recipient preference, opens or conversion.

## Agent workflow

1. Start a private run before triggering the test. Send both versions through its listener with the same experiment name and distinct variant tags.
2. Find the intended capture by run, experiment and tags. Search existing captures first, then wait until the configured timeout for any missing message.
3. Require exactly one message for each variant and two different message IDs. Report missing or duplicate matches explicitly. Never substitute the newest email or fall back to another run. Record the selected IDs and tags with the result so later edits cannot change a completed test.
4. Apply identical checks to each variant. Return the message ID, failed assertions and separate inspection warnings for each.

The [terminal mockup](mockups/terminal.html) shows the proposed commands under **Tags & A/B**. For example, the following selection and assertions target just version B.

```sh
mcatch wait --run 42 --experiment cabin-confirmation --tag checkout --tag variant-b --json
# The sample returned m83. Use the ID from the actual result.
mcatch check m83 --run 42 --contains HL-2841 --links 1 --require-text --https-only
```

For MCP, use `wait_for_mail` with a `tags` list and `check_mail` with the returned ID. The `compare_mail` tool selects both variants within one authorized run and evaluates both against the supplied assertions.

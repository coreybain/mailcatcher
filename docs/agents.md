# Test development mail with an agent

Start a private run **before** the test sends mail. Each run gets a loopback SMTP port. Two tests can send to the same address with the same subject and still see only their own captures. Mail sent to the ordinary SMTP port stays in the developer's inbox.

## Try a checkout test

Use an existing local listener or run `mcatch serve` in a separate terminal. The client uses `http://127.0.0.1:1080` by default. Set `MCATCH_URL` to the listener's HTTP or HTTPS origin if you changed its address. Run creation requires loopback. The client rejects plaintext HTTP outside loopback and refuses redirects.

Start a shell for one test.

```sh
mcatch run --project hinterland --name checkout -- sh
```

The shell inherits `SMTP_HOST`, `SMTP_PORT` and `SMTP_URL`. Start the development server in that shell or point its mailer at those settings. An already-running server won't pick up new environment variables on its own. The shell also gets `MCATCH_RUN_ID` and `MCATCH_RUN_TOKEN`. Keep both in the test process and its trusted children. Avoid dumping the environment in test logs.

Run your own checkout test, or send two example messages from the shell with Python 3.

```sh
python3 - <<'PY'
import os
import smtplib
from email.message import EmailMessage
from email.utils import formatdate, make_msgid

with smtplib.SMTP(os.environ["SMTP_HOST"], int(os.environ["SMTP_PORT"])) as smtp:
    for variant in ("variant-a", "variant-b"):
        msg = EmailMessage()
        msg["From"] = "checkout@example.test"
        msg["To"] = "guest@example.test"
        msg["Subject"] = "Your cabin is booked"
        msg["Date"] = formatdate()
        msg["Message-ID"] = make_msgid()
        msg["X-Mailcatcher-Experiment"] = "cabin-confirmation"
        msg["X-Mailcatcher-Tags"] = f"checkout, {variant}"
        link = "https://example.test/booking"
        if variant == "variant-b":
            msg.set_content(f"Booking HL-2841 {link}")
        msg.add_alternative(f'<a href="{link}">Booking HL-2841</a>', subtype="html")
        smtp.send_message(msg)
PY
```

Find version B. The first query includes messages that arrived before the wait began.

```sh
mcatch list --tag checkout
mcatch wait --experiment cabin-confirmation --tag checkout --tag variant-b --json
```

Use the returned `message` string as the ID. For example, if the result contains `"message":"m83"`, run the following commands.

```sh
mcatch check m83 --contains HL-2841 --links 1 --require-text --https-only
mcatch inspect m83 --fail-on warning
```

Compare both versions with the same assertions. This example deliberately exits with status 1. Version A lacks plain text. Version B passes all four assertions.

```sh
mcatch compare --experiment cabin-confirmation --tag checkout \
  --variant variant-a --variant variant-b \
  --contains HL-2841 --links 1 --require-text --https-only --json
```

Use `mcatch tag m83 --tag checkout --tag variant-b --tag reviewed` to **replace** the full tag set, or `mcatch tag m83 --clear` to remove all tags. Editing tags leaves the original message intact. Use nonsecret labels and experiment names because results include them.

Exit the shell to close its SMTP port and revoke its token. For CI, put the send and check steps in one script and run `mcatch run --project hinterland --name checkout -- ./test-checkout`. The wrapper returns the command's exit code. It also attempts cleanup if the command fails to start. Closing a run leaves its captures visible to the developer until they expire.

## Selection and checks

All mail commands accept `--json` and an optional `--run ID`. The ID must match `MCATCH_RUN_ID`. The client still requires the run token. It never reads the owner's credentials.

- `list`, `wait` and `compare` accept an exact `--subject`, an exact `--experiment` and repeated `--tag` filters. Tags ignore case and surrounding spaces. Every requested tag must match.
- `wait` requires exactly one capture. `compare` requires an experiment and two distinct variant tags. The order of the two `--variant` flags determines A and B. Each must match exactly one capture, and their IDs must differ. Results record both IDs and tag sets.
- Both commands poll for missing mail for up to 30 seconds. Use `--timeout 5s` to change the deadline or `--timeout 0` for one query. Duplicate matches fail immediately. The listener returns up to 500 captures before subject and variant filtering. At the limit, `list` reports `limited: true` and unique selection fails. Narrow the search with an experiment or shared tags.
- `check` needs at least one assertion or a finding threshold. `compare` can also report size, SMTP time and findings without assertions.

| CLI flag | MCP field | What passes |
| --- | --- | --- |
| `--contains TEXT` | `contains` | The case-sensitive literal occurs in the plain text or the sanitized HTML after decoding entities. |
| `--links N` | `links` | The message has exactly N distinct link targets across both alternatives. |
| `--require-text` | `plainText` | The plain-text part contains more than whitespace. |
| `--https-only` | `httpsOnly` | Every target is an absolute HTTPS URL. Use `--links` too if a link must be present. |

Link checks never visit destinations. They fail if the inspector reports an incomplete link list or an unsupported target. Results omit message bodies, addresses, subjects, link targets and expected assertion values.

[Inspection findings](inspection.md) are separate from failed assertions. By default, findings are advisory. For `check`, `compare` and `inspect`, `--fail-on warning` fails on warnings or errors and `--fail-on error` fails on errors. Unchecked rules count separately. If no rule could run, `inspection.available` is false and `inspect` or a requested threshold fails.

Mail commands return 0 on success, 1 on test or runtime failure and 2 for command syntax errors. JSON results include `ok`. Check `failed` for assertion names, `inspection.findings` for rule IDs and fixes, and `error` for selection or request failures.

## Connect a coding agent over MCP

Configure a local stdio server with command `mcatch` and argument `mcp`. Use an absolute path to the executable if the agent has a different `PATH`. A client that accepts `mcpServers` can use this configuration.

```json
{
  "mcpServers": {
    "mailcatcher": { "command": "mcatch", "args": ["mcp"] }
  }
}
```

Use one MCP process per agent. It keeps its own run tokens in memory and ignores CLI run credentials. Call `start_run` with `{"project":"hinterland","name":"checkout"}`. Configure the sender with the returned `smtpHost` and `smtpPort` or `smtpUrl`. Keep the connection open while the test runs. Replace the sample IDs below with the returned `run` and `message` strings.

| Tool | Example arguments |
| --- | --- |
| `list_mail` | `{"run":"r1","tags":["checkout"]}` |
| `wait_for_mail` | `{"run":"r1","experiment":"cabin-confirmation","tags":["checkout","variant-b"],"timeoutMs":5000}` |
| `check_mail` | `{"run":"r1","id":"m83","contains":"HL-2841","links":1}` |
| `inspect_mail` | `{"run":"r1","id":"m83","failOn":"warning"}` |
| `compare_mail` | `{"run":"r1","experiment":"cabin-confirmation","variants":["variant-a","variant-b"],"checks":{"contains":"HL-2841","links":1,"plainText":true,"httpsOnly":true}}` |
| `tag_mail` | `{"run":"r1","id":"m83","tags":["checkout","variant-b","reviewed"]}` |
| `end_run` | `{"run":"r1"}` |

`wait_for_mail` and `compare_mail` accept `timeoutMs`. Pass zero to check once. For `compare_mail`, put assertions inside `checks` and `failOn` at the top level. Tool results include JSON text and `structuredContent`. A failed test sets `isError` and still returns the reports for both variants when selection succeeded.

Call `end_run` when the test finishes. Closing stdin cancels pending waits and closes any remaining runs.

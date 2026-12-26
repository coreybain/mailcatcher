# Client contract

A local listener serves HTTP on `127.0.0.1:1080` and accepts SMTP on `127.0.0.1:1025` by default. A [fleet relay](fleet.md) serves the same inbox API and has no SMTP port. Use its HTTPS origin for remote clients. Only native clients should call this API. The service rejects browser requests with an Origin or Sec-Fetch-Site header.

Send `Authorization: Bearer TOKEN` on authenticated requests. Use JSON for bodies. Errors include an `error` string. Timestamps use UTC ISO 8601 with optional fractional seconds. Treat IDs as opaque strings and decode null collections as empty.

## Inbox

| Request | Result |
| --- | --- |
| `GET /v1/messages?limit=100` | Returns a `messages` array, newest first. The limit is 1 to 500. Filter by `project`, `run`, `experiment` and repeated `tag` parameters. Every requested tag must match. |
| `GET /v1/messages/{id}` | Returns a [full message](../internal/model/model.go) with source, MIME parts, headers, bodies, links, findings and attachments. |
| `PATCH /v1/messages/{id}` | Replaces labels with the supplied array, for example `{"tags":["booking","variant-a"]}`. Send an empty array to clear labels. Returns the updated message and preserves the source. |
| `GET /v1/status` | Returns the service name, mode, version, active private run count (`activeRuns`), SMTP address, retention and sync status. Requires a reader or the owner. |

Summaries omit body content, source, MIME parts, headers and attachment bytes. A message with an empty run came through the ordinary SMTP port. Merge captures from the listener and relay by message ID. Two messages with the same subject and recipient can belong to different tests.

Attachment data is base64. When the original message contains invalid UTF-8, use the optional base64 `sourceBytes` for a byte-for-byte export. For display, use sanitized `html` with scripts, external loads and navigation blocked. Only open original or explicitly mapped URLs at the reader’s request.

Each finding includes `rule`, `severity`, `location`, `message` and `fix`. Severity can be `error`, `warning`, `passed` or `unchecked`. See the [inspection rules](inspection.md).

## Pairing with a relay

Approve the first reader with `mcatch approve --code CODE` on the relay host. See the [service directory settings](fleet.md#2-approve-your-first-reader). The owner credential stays on the server. A paired reader can approve other readers and uploaders.

1. Send an unauthenticated `POST /v1/pair` with `{"name":"My phone","role":"reader"}`. The response contains `id`, `code` and a private `secret`. Display the six-digit code, including leading zeros. The request expires in two minutes.
2. On an approved reader, call `GET /v1/pair` for the `requests` array. Compare the name, role and code before sending `POST /v1/pair/{id}/approve` with `{}`.
3. Poll `GET /v1/pair/{id}` with the secret as a bearer token every two seconds. HTTP 202 means pending. HTTP 200 returns the approved device token once. Store it securely. Start a fresh request if the old one expires.

A listener can also pair readers for its own inbox. Only a relay can approve an uploader. Readers and owners can list paired devices with `GET /v1/devices`. Only the owner can revoke a device with `DELETE /v1/devices/{id}`.

## Push registrations

A paired reader or owner can register on a [push-enabled relay](notifications.md). Generate a random UUID v4 per installation and pairing. Reuse it on provider token refresh and generate a new one after disconnecting or disabling alerts.

| Request | Result |
| --- | --- |
| `PUT /v1/push/{installationId}` | Choose one destination below. Returns HTTP 200 and `{"registered":true}`. |
| `GET /v1/push/{installationId}/events?after=CURSOR` | A live reader can wait up to 15 seconds for `{"cursor":"…","messageIds":["…"]}`. Omit `after` initially. Treat a timeout as an empty array and store the returned cursor per installation. |
| `DELETE /v1/push/{installationId}` | Removes the caller’s registration. Returns HTTP 204, including when it was already removed. |

| Destination | Registration body | Rules |
| --- | --- | --- |
| iPhone | `{"platform":"apns","token":"…"}` | Use the hexadecimal device token. Add `"sandbox":true` for development. |
| Android push | `{"platform":"android","token":"…"}` | Pass the opaque Android delivery identifier unchanged. Mailcatcher uses a Firebase Installation ID here. Keep it separate from the UUID in the URL. Use 1–2048 printable ASCII characters without spaces. Omit `sandbox`. |
| Mac or Android live events | `{"platform":"live"}` | Omit `token` and `sandbox`. |

A registration belongs to its grant. A different reader cannot edit it. Reuse the UUID when switching between live and native delivery. A successful switch replaces the subscription and ends its old feed. A failed switch preserves the previous registration. Registering the same provider token on a new installation moves the destination. Revoking a grant removes its subscriptions and cancels pending deliveries.

HTTP 503 means the requested delivery method is unavailable. Older relays and listeners can return 404. Android readers can try live registration and continue checking the inbox if that fails.

The live cursor is empty or 32 base64url characters. Use one outstanding request per installation with an HTTP timeout over 20 seconds. Reset the cursor on HTTP 400. Back off on 429 or 503. Re-register on 404. Deduplicate message IDs across reconnects, live events and inbox checks.

The relay alone calls Webbuildr’s `/_ve/notify/v1/capabilities`, `publish` and `wait` endpoints using the project integration key. A missing `android` capability means Android push is unavailable. The relay publishes `delivery:"android"` to the same endpoint as Apple and live events. Only an explicit HTTP 410 from Webbuildr retires the current device token.

APNs supplies `installationId` and `messageId` at the payload root. Android receives the same two strings in the data payload. Verify the installation, then use the saved connection and credential to request `GET /v1/messages/{messageId}` on tap. Never take a server address, link or credential from the alert.

## Workstation sync

The listener owner can start upload pairing with `POST /v1/listener/pair` and `{"url":"https://relay.example.test","name":"My Mac"}`. It returns an ID and code. The listener polls for approval and uploads retained captures. The relay accepts captures at `POST /v1/upload`. Listeners append `?history=1` for pairing backfills to suppress push without changing the upload body. The uploader exchanges status, label changes and receipts at `POST /v1/heartbeat`. See [how edits sync](tags.md#sync-an-edit).

The listener owner can stop uploads with `DELETE /v1/listener/pair`. Local captures remain. The listener clears its upload queue and retries `POST /v1/uploader/retire` with the old grant, even after a restart.

Status includes `name`, `mode`, `smtp`, `retentionHours`, `retentionSeconds`, `pending`, `expiredUploads`, `relayURL`, `relayState`, `pendingRevocations` and `workstations`. Use `retentionSeconds` when present to handle short retention windows. The listener’s relay state can be `off`, `pending`, `connected`, `offline`, `expired` or `revoked`. Each workstation on the relay has an ID, name, role, pending count, expired upload count and optional `lastSeen` and `lastSync` timestamps. Use the ID for identity even when names match.

## Agent runs

On a loopback listener, `POST /v1/runs` with `{"project":"Harbour","name":"booking"}` allocates a private SMTP port. HTTP 201 returns `id`, `token`, `smtpHost` and `smtpPort`. Credentials last up to four hours. The run token can list, read and label only its own captures. The token or listener owner can call `DELETE /v1/runs/{id}` to close the port and invalidate the token. The developer can still read the messages until they expire. The [CLI and MCP tools](agents.md) manage these credentials for tests.

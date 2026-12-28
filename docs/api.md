# Client contract

A local listener serves HTTP on `127.0.0.1:1080` and accepts SMTP on `127.0.0.1:1025` by default. A [fleet relay](fleet.md) serves the same inbox API and has no SMTP port. Use its HTTPS origin for remote clients. Only native clients should call this API. The service rejects browser requests with an Origin or Sec-Fetch-Site header. The only exceptions are the [agent addresses](#agents-over-http) on a relay with agent access turned on.

Send `Authorization: Bearer TOKEN` on authenticated requests. Use JSON for bodies. Errors include an `error` string. Timestamps use UTC ISO 8601 with optional fractional seconds. Treat IDs as opaque strings and decode null collections as empty.

## Inbox

| Request | Result |
| --- | --- |
| `GET /v1/messages?limit=100` | Returns a `messages` array, newest first. The limit is 1 to 500. Filter by `project`, `run`, `experiment` and repeated `tag` parameters. Every requested tag must match. |
| `GET /v1/messages/{id}` | Returns a [full message](../internal/model/model.go) with source, MIME parts, headers, bodies, links, findings and attachments. |
| `GET /v1/messages/{id}/changes?since=SOURCE` | Lists [what changed](#changes) since an earlier capture. SOURCE is a message ID or `version:TEMPLATE_ID:N`. |
| `POST /v1/messages/{id}/images` | A reader or owner can send `{"hosts":["cdn.example.org"]}` to request images from approved hosts listed in the message's `imageHosts`. Returns static `html` with embedded images and a `failed` count for approved images that could not load. |
| `PATCH /v1/messages/{id}` | Replaces labels with the supplied array, for example `{"tags":["booking","variant-a"]}`. Send an empty array to clear labels. Returns the updated message and preserves the source. |
| `GET /v1/status` | Returns the service name, mode, version, active private run count (`activeRuns`), SMTP address, retention and sync status. Requires a reader or the owner. |
| `GET /v1/status?projects=1` | Also returns `projects`, a map of saved project names to sender arrays, and the shared [project settings and message states](#project-settings). An empty map means no projects have been saved. Older services omit these fields. |
| `GET /v1/templates` | Returns a `templates` array with the [versions of each template](#templates). Requires a reader or the owner. |
| `GET /v1/library` | Returns [shared settings](#shared-settings) such as journeys and ignored changes. Requires a reader or the owner. |
| `PUT /v1/projects` | A reader or owner can create a project, replace its sender list or change its settings. Returns the updated `projects` and `projectSettings` maps. |
| `POST /v1/projects/assign` | A reader or owner can [preview, apply or undo an assignment](#assign-mail). |
| `POST /v1/projects/action` | A reader or owner can [save, clear or restore](#save-clear-and-restore) messages in a project. Returns `{"ids":["…"]}`. |

Create a project with `{"name":"Harbour","senders":["booking@example.test"]}`. An empty array keeps the project visible without any matching mail. For edits, include the last saved array as `previous`, even when empty. A stale edit or duplicate creation returns HTTP 409. To remove the project and its rules, include `"remove":true`, the previous list and an empty `senders` array. Removing a project preserves all captures.

Project names allow up to 128 bytes. Mailcatcher reserves `Unsorted`. Each project accepts up to 256 exact sender addresses, and each address can belong to one project. The service matches From without regard to case, falling back to the SMTP sender when From is empty. Runs, explicit project headers and project SMTP ports take priority over every rule. Summaries, details, tag responses and filters use the current rules, including for older captures. The optional `projectSender` field identifies the address eligible for sorting. The listener and relay store separate rules.

### Project settings

Status returns `projectSettings`, a map from project name to an object. It omits empty fields and projects without settings. `savedIDs` and `trashedIDs` are always arrays. A listener also returns `projectSMTP`, a map from project name to the address of each project port that is open now.

To reuse a cached project catalogue, pass the last nonempty `projectRevision` in the query alongside `projects=1`. If it matches, the response omits `projects`, `projectSettings` and `projectAssignments`. Reuse those maps from the same service and revision. Always read the new saved IDs, trashed IDs and port addresses.

| Field | Rule |
| --- | --- |
| `displayName`, `environment` | Up to 128 and 64 bytes, without control characters. |
| `icon`, `color` | An SF Symbols name and `#RRGGBB`. |
| `logo` | A base64 PNG or JPEG up to 64 KiB decoded and 2,048 pixels per side. All logos on a service share 2 MiB. |
| `domains`, `recipients` | Up to 256 each. A domain matches exactly. A provider entry such as `*.example.co.uk` matches the registrable domain itself and its subdomains. Recipients match the SMTP envelope. Each value can belong to one project. |
| `keywords` | Up to 256 subject substrings of up to 128 bytes, matched without regard to case. |
| `autoTags` | Up to 32 tags. |
| `expectedSender`, `expectedLinkHost` | An email address and a hostname. The service stores these for clients to check. |
| `retentionHours` | Hides project mail after this many hours. Use 0 to inherit. The service rejects a value above its own retention. |
| `archived` | A display setting. Rules and the SMTP port of an archived project keep working. |
| `smtpPort` | A loopback port from 1024 to 65535 on this listener, or 0. A relay rejects any other value. |

Add `settings` to the `PUT` body to replace every setting, and the last saved object as `previousSettings`. Omit `previousSettings` only if the project had no settings. A mismatch returns HTTP 409 and changes nothing. Omit `settings` to keep the saved ones, as older clients do when they edit senders. A service keeps up to 256 projects.

The service tries manual assignments first, then exact senders, exact domains, providers, recipients and keywords. When several projects match a keyword, the first project name in byte order wins. Rules and automatic tags apply when the service reads a message. They never change the capture or its upload. A label edit ignores automatic tags in the array, so only the project setting can remove them. A message shows up to 32 tags, including automatic ones.

Mail sent to a project port belongs to that project unless it has a project header, and uploads keep that project. The listener opens the port before it saves the setting and returns HTTP 400 if another program has it. If the port is taken after a restart, the listener starts without it and retries every minute.

### Assign mail

Send `{"name":"Harbour","ids":["…"]}` to `POST /v1/projects/assign` to preview moves to a saved, active project. The service returns available `choices` and the matching message summaries in `messages`. Each choice includes a `scope`, a `snapshot` and the IDs that would change. Only scopes shared by every selected message are offered. The service excludes expired mail, Trash, private runs, project headers and dedicated project ports.

Send the original name and selection again with the chosen `scope` and `snapshot`. The scopes are `selected`, `sender`, `domain` and `provider`. Leave `future` false to assign existing mail manually. Set it to true on a sender, domain or provider choice to save a rule in the same transaction. A `conflict` names a project whose rules overlap, so only a manual move is available. Shared hosts such as Gmail and Outlook do not offer domain or provider moves. A stale snapshot returns HTTP 409. Preview again before retrying.

The service returns an `undo` value. The same reader can send `{"undo":"…"}` to reverse the assignment and any new rule until the next project edit or assignment. The service keeps up to 10,000 manual assignments in `projectAssignments`, a map of capture IDs to project names returned with the catalogue. Deleting a project releases its manual assignments. Relay readers share one catalogue. A standalone listener keeps its own.

### Save, clear and restore

Send `{"name":"Harbour","action":"trash","ids":["…"]}` to `POST /v1/projects/action`. Use any project name shown in the inbox, including `Unsorted`.

| Action | Result |
| --- | --- |
| `preview` | Lists the messages a clear can remove. It leaves out saved messages. |
| `list` | Lists every message in the project except cleared ones, for export. |
| `hidden` | Lists unexpired messages in Trash that match the project’s current rules. |
| `trash` | Clears the given messages and skips saved ones. |
| `restore` | Brings messages back by ID, whatever project they belong to now. Automatic cleanup then leaves them alone. |
| `save`, `unsave` | Protects messages from clearing and automatic cleanup for everyone, or removes that protection. |

`preview`, `hidden` and `list` ignore `ids`. The other actions return the requested IDs that now have the requested state, so a retry gives the same answer. They skip expired messages. If a message has moved to another project, or someone cleared a message you are saving, the service returns HTTP 409 and changes nothing. One action covers up to 10,000 messages, and a service holds up to 10,000 saved and 10,000 cleared messages. Beyond that it returns HTTP 413 without a partial result.

Clearing hides messages from `GET /v1/messages`. `GET /v1/messages/{id}` still returns them until they expire. Saved and cleared messages both expire with the service's own retention. Export a message to keep it longer. [Template history](#templates) keeps its own copy of one message per version. A run token always lists its own captures, so a clear cannot break a running test.

About once a minute the service clears mail past its project's `retentionHours`. It adds those messages to `trashedIDs`, and you can restore them. At the 10,000 limit it leaves mail visible instead.

Summaries omit body content, source, MIME parts, headers and attachment bytes. A message with an empty run came through the ordinary SMTP port. Merge captures from the listener and relay by message ID. Two messages with the same subject and recipient can belong to different tests.

Attachment data is base64. When the original message contains invalid UTF-8, use the optional base64 `sourceBytes` for a byte-for-byte export. For display, use sanitized `html` with scripts, external loads and navigation blocked. Only open original or explicitly mapped URLs at the reader’s request.

Only request images while displaying a preview. Intersect `imageHosts` with the exact hostnames the user has approved for this device or this view. The service derives image URLs from the original MIME body. It accepts up to 24 hostnames and attempts at most 24 distinct URLs within nine seconds. Each image can use up to 3 MiB, 8,192 pixels per side and 16 megapixels. The combined remote image budget is 6 MiB before base64 encoding. Keep the returned HTML in memory and retain the original offline preview for later reads.

Each finding includes `rule`, `severity`, `location`, `message` and `fix`. Severity can be `error`, `warning`, `passed` or `unchecked`. A finding about one element also has a `path`, and some have a `detail` map of strings. See the [inspection rules](inspection.md).

A `path` is a list of child indexes from `body`, joined with dots. `0.2.1` is the first element in the body, then its third element, then that element's second. Text and comments don't count. Resolve it in the sanitized `html` with an HTML5 parser. An empty or missing path means the whole email.

## Message analysis

Summaries and full messages include these fields. The relay works them out again from the original bytes. Older captures and services omit them.

| Field | Meaning |
| --- | --- |
| `messageID` | The Message-ID header without angle brackets. |
| `styles` | `{"css","dark","body"}`. The email's own style rules, its rules for dark mode, and the attributes of its body tag, all cleaned. Put `css` after your own base styles. Only a single message has it, never a list. The service works it out on request and adds the class names it needs to `html`. |
| `preheader` | `{"text","explicit"}`. The words a mail app shows after the subject, including alt text, up to 200 characters. `explicit` is true when the email starts with hidden text for this purpose. |
| `digest` | Matches between captures with the same subject, visible text, plain text, link targets and attachment bytes. Omitted when part of the email couldn't be read. |
| `layout` | Matches between captures with the same design. Omitted when the HTML couldn't be read. |
| `action` | `{"code","link","label","oneTime"}`. A sign-in code, a sign-in link or a password reset. Omitted when unsure. `code` has no spaces or dashes. `oneTime` means the link carries a token, so opening it may use it up. |

`layout` ignores digits, dates, amounts, email addresses, the recipient's own names, link paths and queries, and how many product rows there are. It keeps structure, styles, fixed words, link hosts, pictures and whether there is a plain-text part. It has two gaps. A customer's company name counts as fixed words unless it is in their address. A product row counts as one only when it has a price.

## Changes

`GET /v1/messages/{id}/changes?since=SOURCE` returns `{"since":{"id","version","capturedAt"},"changes":[…]}`. `version` appears only for a template version. Readers and the owner can compare any two captures. A run token can compare two captures from its own run and gets HTTP 403 for a template version. HTTP 404 means either email is no longer available.

| Field | Meaning |
| --- | --- |
| `id` | Names the kind and place of the change, such as `text:total`. It stays the same when the value changes again, so a client can keep it ignored. |
| `op` | `removed`, `changed` or `added`. They arrive in that order, with `size` last. |
| `kinds` | Any of `content`, `colour`, `images` and `spacing`. Empty for the plain-text part and size. |
| `title`, `before`, `after` | The change in plain words. Show `before` and `after` following the title, for example "Total is", "$4,200", "$4,620". |
| `detail`, `label` | An optional sentence, and a short label for an outline. |
| `name` | What a list of ignored changes calls it, such as "Quote number". |
| `path`, `beforePath` | The element in the newer and older capture. |

The list holds up to 60 changes. If there are more, one with the ID `more` says how many are missing. A new token or ID in a link path is not a change. When a link opens another host, `before` and `after` are the two hosts. Its ID is `button:link` for the first button, `button:link:2` for the second, and `link:` with the link's words otherwise. Outside buttons, a gap that moves by less than 4 px is left out. When the email's style block changes, the list says so without naming each colour or size.

## Templates

A template is one kind of email in one project. Mail with the same `X-Mailcatcher-Template` header belongs to the same template. The service groups other mail by its `layout`, a hash of the design, and lists each group as a suggestion until someone names it. Check for `templates` in the status `features` first.

| Request | Result |
| --- | --- |
| `GET /v1/templates` | Returns `{"templates":[…]}`. Named templates come first, by project and name, then suggestions from newest to oldest. |
| `PUT /v1/templates/{id}` | Send one of `{"name":"welcome"}`, `{"exclude":3}` or `{"include":3}`. Returns the updated `template` and `merged`. |
| `GET /v1/templates/{id}/versions/{n}` | Returns that version as a full message, even after the original expired or was cleared. |
| `DELETE /v1/templates/{id}` | Removes the history and its copies. Mail in the inbox stays. New mail starts again at version 1. |

Each template has an `id`, `project`, `name`, `suggested`, `total` and `versions`, highest number first. A suggestion uses the subject of its newest email as its name. The service records suggestions for `Unsorted` mail but does not list them. Assign that mail to a project and they appear with their history. Templates named by a header are listed in any project. `total` leaves out excluded versions. All four requests require a reader or the owner. A run token cannot use them.

A version is a distinct design. It has a `number`, `firstSeen`, `lastSeen`, `captures` and, when true, `excluded`. Its `messageId`, `size`, `warnings` and `plainText` describe its newest capture. `warnings` counts findings with severity `warning` or `error`.

Numbers follow the order in which mail reaches the service. They never change, and the service never gives one to a different design. If a design returns, it gets its old number back. When a workstation uploads late, its older mail can get a higher number than newer mail, so sort by `lastSeen` for time order.

Naming a suggestion makes later mail with that layout join it. If the project already has a template with that name, the service merges the two and returns `"merged":true` with the ID of the existing template. The existing versions keep their numbers and the added ones follow. A template named by a header cannot be renamed here, so the service returns HTTP 400. Names allow up to 128 bytes.

An excluded version keeps its number and still counts its captures. Mail with that design and no header can then appear as a new suggestion. Including the version again takes that suggestion with it. If you exclude the only version of a suggestion, its `total` stays 0 when more of that mail arrives, so a client can hide it.

Templates follow the same [project rules](#project-settings) as mail. A version belongs to the project of its newest capture. When all versions move, the template keeps its ID and numbers. When some move, they keep their numbers unless the other project has already used them. Undoing an assignment restores the old numbers. If both projects had the same design, that version goes wherever its newest capture goes. A manual assignment still applies to history after its message expires. Deleting a project sends its templates wherever the rules now send their mail.

Mail captured before this version of Mailcatcher has no layout and does not appear in the history.

## Shared settings

Some settings belong to everyone who reads the inbox. Check for `library` in the status `features` first. Status returns `libraryRevision`, which is empty until the first change. Read the library again when it differs from the `revision` you have.

`GET /v1/library` returns `{"revision":"…","items":{"journeys":{},"ignored":{},"environments":{}}}`. Each kind maps a key to a JSON object.

| Kind | Key | Value |
| --- | --- | --- |
| `journeys` | A random string of up to 64 letters, digits, dashes or underscores. | `{"name":"Quote to acceptance","project":"Harbour","order":0,"steps":[{"title":"Receipt","template":"receipt","times":1,"within":30}]}`. Use 1 to 100 steps. `times` is 0 to 100, and 0 means any number. `within` is up to 86,400 seconds. |
| `ignored` | A template ID. | `{"ids":["text:total"]}`, the changes to leave out of comparisons. List each once, in up to 512 bytes. |
| `environments` | `colors` | `{"Production":"#cc2f2a"}`, with up to 64 names. |
| `environments` | A project and a workstation name with a line break between them. | `{"environment":"Staging"}`, in up to 64 bytes. |

Save one setting with `PUT /v1/library/{kind}/{key}` and `{"value":{…},"previous":{…}}`. Percent-encode the key, including any slash or line break. `previous` is the value you last read. Omit it for a new key. Send `"value":null` to delete. The service returns the new `revision` and the saved `value`. If someone else changed the setting first, it returns HTTP 409 and changes nothing.

Include every field and no others. The service returns HTTP 400 for any other shape, because every reader decodes the whole library. A value can use 32 KiB, a key 512 bytes, and each kind 500 keys. Deleting a template also deletes its ignored changes.

## Pairing with a relay

Approve the first reader with `mcatch approve --code CODE` on the relay host. See the [service directory settings](fleet.md#2-approve-your-first-reader). The owner credential stays on the server. A paired reader can approve other readers and uploaders.

1. Send an unauthenticated `POST /v1/pair` with `{"name":"My phone","role":"reader"}`. The response contains `id`, `code` and a private `secret`. Display the six-digit code, including leading zeros. The request expires in two minutes.
2. On an approved reader, call `GET /v1/pair` for the `requests` array. Compare the name, role and code before sending `POST /v1/pair/{id}/approve` with `{}`.
3. Poll `GET /v1/pair/{id}` with the secret as a bearer token every two seconds. HTTP 202 means pending. HTTP 200 returns the approved device token once. Store it securely. Start a fresh request if the old one expires.

A listener can also pair readers for its own inbox. Only a relay can approve an uploader. Readers and owners can list paired devices with `GET /v1/devices`. Only the owner can revoke a device with `DELETE /v1/devices/{id}`.

## Webbuildr pairing and the fleet map

On a relay with [Webbuildr sign-in](webbuildr-link.md), include `"webbuildr": true` in the pair request. The relay adds a `signIn` URL and extends this request to ten minutes. Open the HTTPS URL in a browser after validating the request ID. The native client keeps polling with the secret. Only an approved request returns a token. An already paired reader can also approve the request.

The listener owner can send the same flag to `POST /v1/listener/pair`. The listener returns the review URL, code and ID and keeps the polling secret. The browser sees the request ID only. The private sign-in service uses a dedicated key on loopback to review and approve a single matching request through `/v1/webbuildr/{id}`. Keep that route private.

Relay status adds `readers`, `deviceID` and `webbuildr` alongside `workstations`. The relay updates each reader’s last seen time when it checks status. Readers may be idle while an app is closed. Workstations report their own uploads and heartbeats. Device IDs distinguish machines that share a name. The listener reports its relay pairing ID in `uploaderID`. Existing listeners learn this ID from the updated heartbeat response. When the relay origins match, the Mac joins its local uploader to its own reader for display. The grants remain independent.

## Features

`GET /v1/status` and the heartbeat reply include `features`, a sorted array of what this service understands. Hide anything it does not list. An older service omits the array and rejects unknown JSON fields, so never send it a newer field.

## Workstation reports

A listener that sees `fleet` in the heartbeat reply adds `version`, `startedAt`, `diskFree` in bytes, `capturedToday`, `retentionSeconds` and `managed` to its heartbeats. The relay copies them to that entry in `workstations`. They are missing for a listener that predates them. `capturedToday` follows the workstation's own calendar day. The heartbeat reply also has `time`, the relay's clock.

## Commands

A reader or the owner can ask a workstation to do one of three things. An administrator must first [turn on management](service.md#manage-a-listener-from-another-device) on that computer.

| Request | Result |
| --- | --- |
| `POST /v1/workstations/{id}/commands` | Takes `{"kind":"update"}`, `{"kind":"diagnose"}` or `{"kind":"retention","hours":72}`. Omit `hours` to go back to the configured time. Returns HTTP 201 and a [`Command`](../internal/model/next.go). |
| `GET /v1/workstations/{id}/commands/{commandId}` | Returns the command with its current `state`, `percent`, `from`, `to`, `detail` and `steps`. |
| `GET /v1/uploader/commands?wait=20` | For listeners. Waits up to 25 seconds for `{"command":{…},"expiresIn":600}`, or returns `{"command":null}`. A new request replaces an open one from the same workstation. |

HTTP 409 means the workstation is offline, busy, unmanaged or too old. Show its `error`, which says what to do. When it is busy the reply also has the running `command`. HTTP 404 means the workstation was removed or paired again, which drops its command. The relay keeps the latest command per workstation.

| State | Meaning |
| --- | --- |
| `queued` | The workstation has it, or will within ten minutes. |
| `waiting` | An update waits for a private run. `detail` names the run. |
| `downloading`, `verifying`, `restarting` | An update is on its way. `percent` belongs to the download. |
| `checking` | An update waits for the listener to answer. Diagnostics use it while their steps run. |
| `lost` | The workstation stopped answering during an update. Only a later heartbeat with its version ends this state. |
| `restoring`, `restored` | The new version did not answer. `restored` appears once the old version answers again. |
| `done`, `failed` | Finished. `detail` gives the reason for a failure. |

Diagnostics return five `steps` in this order: `smtp`, `capture`, `space`, `upload` and `clock`. A step is `waiting`, `running`, `ok` or `problem`. Space is a problem under 2 GB. If keeping less mail would fix it, that step has `hours` and `frees`. Send those hours as a `retention` command.

The listener reports progress as `results` in its heartbeat. Each has the command's `id`, a rising `sequence` and the fields above. The relay ignores a lower sequence and any claim that the reported version contradicts.

## Run numbers

`POST /v1/runs` also returns `runNumber`, which counts up per project on that listener. Messages from the run carry the same `runNumber`. A listener uploads it only to a relay that lists `runNumber`.

## Simulate delivery problems

A listener with `simulate` can open one temporary SMTP port that misbehaves on purpose. A reader or the owner can use it. Port 1025 stays normal.

| Request | Result |
| --- | --- |
| `POST /v1/simulations` | Starts one and returns HTTP 201 with `id`, `smtpHost`, `smtpPort`, `left`, `finished`, `expiresAt` and `log`. HTTP 409 includes the `id` of one that is still running. |
| `GET /v1/simulations/{id}` | Returns the same object with its current log. |
| `DELETE /v1/simulations/{id}` | Closes the port. |

| Scenario | What the port does |
| --- | --- |
| `{"scenario":"reject","count":3}` | Answers 451 to the next emails, up to 100. |
| `{"scenario":"delay","seconds":10}` | Holds one email, up to 120 seconds, then accepts it. |
| `{"scenario":"recipient","recipient":"sam@example.test"}` | Answers 550 to that recipient once. Without an address it rejects the first one. |
| `{"scenario":"drop"}` | Reads one email, answers 421 and closes the connection. |

After its scenario the port accepts mail until it expires, ten minutes after the start, or you delete it. The port is 1031 when that is free. Log entries have a `kind` of `note`, `rejected` or `accepted`. "Same Message-ID" appears only when an earlier attempt had that ID.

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

The listener reports `canToggleUploads` for the authenticated caller. The listener owner can send `PUT /v1/listener/uploads` with `{"enabled":false}` to pause an approved uploader or `{"enabled":true}` to resume. While `relayState` is `paused`, local capture continues and queued messages remain subject to retention. The setting survives restart. HTTP 409 means the listener needs an active pairing. Use `DELETE /v1/listener/pair` to remove the grant and queue.

The listener owner can start upload pairing with `POST /v1/listener/pair` and `{"url":"https://relay.example.test","name":"My Mac"}`. It returns an ID and code. The listener polls for approval and uploads retained captures. The relay accepts captures at `POST /v1/upload`. Listeners append `?history=1` for pairing backfills to suppress push without changing the upload body. The uploader exchanges status, label changes and receipts at `POST /v1/heartbeat`. See [how edits sync](tags.md#sync-an-edit).

The heartbeat response also has a `marks` array with the `id`, `state` and `version` of each message saved, cleared or restored on the relay. The listener applies them to its own copies before it uploads anything, then returns `markReceipts`. The relay holds an undelivered change for seven days past its own retention, so a workstation that was offline still clears its copy. An older listener ignores `marks` and keeps showing its local copy. Hide any message listed in the relay's `trashedIDs` when you merge both inboxes.

States travel from the relay to the workstation only. A listener never uploads mail that someone cleared on it, unless they restore it first. Clearing a message on the listener after it has uploaded does not clear the relay's copy.

The listener owner can stop uploads with `DELETE /v1/listener/pair`. Local captures remain. The listener clears its upload queue and retries `POST /v1/uploader/retire` with the old grant, even after a restart.

Status includes `name`, `mode`, `smtp`, `retentionHours`, `retentionSeconds`, `pending`, `expiredUploads`, `relayURL`, `relayState`, `pendingRevocations` and `workstations`. `features` and `libraryRevision` appear on newer services. Use `retentionSeconds` when present to handle short retention windows. The listener’s relay state can be `off`, `pending`, `connected`, `offline`, `expired` or `revoked`. Each workstation on the relay has an ID, name, role, pending count, expired upload count and optional `lastSeen` and `lastSync` timestamps. Use the ID for identity even when names match.

## Fix requests

A fix request points an agent at one part of a captured email. Check for `fixes` in the status `features` first.

| Request | Who | Result |
| --- | --- | --- |
| `POST /v1/fixes` | Reader | Saves a [request](../internal/model/next.go) and returns it with HTTP 201, without the picture. |
| `GET /v1/fixes` | Reader, agent | Returns `{"fixes":[…]}`, newest first. Filter with `status`. Add `wait`, up to 25 seconds, to hold the answer until one matches. |
| `GET /v1/fixes/{id}` | Reader, agent | Returns one request with its picture. |
| `GET /v1/fixes/{id}/email` | Reader, agent | Returns the reduced email an agent may read. HTTP 410 means it expired. |
| `PATCH /v1/fixes/{id}` | Reader, agent | Changes `status`, `reply`, `thread` or `sent`. An agent can change only the first two. |
| `DELETE /v1/fixes/{id}` | Reader | Removes the request. |
| `POST /v1/fixes/access` | Reader | Send `{"name":"Codex on Mac"}`. Returns `id`, `name`, `role` and a `token`, once. |
| `DELETE /v1/fixes/access` | Agent | Ends the agent's own access. |

The owner can do everything a reader can. Send the capture ID as `email.messageId`. The service fills in the project, subject, sender, recipient, times, workstation, run, tags, links and findings from its own copy, and the element's HTML when `selection.path` resolves. It keeps the client's `environment`, `version` and `changes`, and its `template` when the email has no template header. Leave `email.to` empty to keep the recipient's address out of everything the agent reads.

A comment is required, up to 4,000 bytes. The body can be up to 6 MiB. The picture is a PNG of up to 16 megapixels, which leaves room for about 4 MB. Selected text is cut at 8 KiB and HTML at 32 KiB. `status` is `open`, `working`, `fixed` or `declined`. `sent` is `t3`, `claude`, `codex`, `copied` or empty. A reply is one line of up to 500 bytes. Show it as plain text, because an agent wrote it.

The list leaves out pictures, HTML, styles, links, findings and changes. A single request adds `search`, fixed words that are likely to be in the template. On a relay with agent access on, a reader's list also has `connector`, the address to paste into Claude or ChatGPT.

A service keeps 200 requests for 30 days each. When it is full, a new one replaces the oldest finished one. If none is finished, it returns HTTP 409. A request outlives its email and keeps the part, the picture and the facts.

A token from `POST /v1/fixes/access` has the role `fixer`. It appears in `GET /v1/devices`, and the owner can revoke it there. A service allows 32. Every route outside this table refuses it.

## Agents over HTTP

A relay can serve the fix request tools to remote MCP clients. It is off until someone runs [`mcatch agent-access enable`](agents.md#connect-claude-or-chatgpt-on-the-web). Until then these addresses return HTTP 404.

| Address | Purpose |
| --- | --- |
| `POST /mcp` | MCP over streamable HTTP. Protocol versions 2026-07-28, 2025-11-25 and 2025-06-18. Answers with JSON, and has no sessions or event stream. |
| `GET /.well-known/oauth-protected-resource` | Protected resource metadata. Also at `/.well-known/oauth-protected-resource/mcp`. |
| `GET /.well-known/oauth-authorization-server` | Authorization server metadata. |
| `POST /oauth/register` | Dynamic client registration for public clients. |
| `GET /oauth/authorize` | Starts a request and shows its code. |
| `POST /oauth/token` | Exchanges a code or a refresh token. |

The approval appears in `GET /v1/pair` with the role `fixer`. Show the user that an agent is asking, and what it can read, before `POST /v1/pair/{id}/approve`. A request lasts five minutes.

PKCE with S256 is required. Redirect addresses must be HTTPS or loopback and match exactly, including the port. Access tokens last 30 minutes and work only at `/mcp`. Each refresh token works once and lasts 30 days. Using an old one, or a used code, ends the whole connection. Every answer to the app includes `iss`.

`/mcp` also accepts a saved `fixer` token. It refuses every other token. A request with an Origin header must come from the relay itself, claude.ai, claude.com or chatgpt.com.

A relay keeps 100 registered apps, eight waiting requests and 32 agents. The oldest unused app makes room for a new one.

## Agent runs

On a loopback listener, `POST /v1/runs` with `{"project":"Harbour","name":"booking"}` allocates a private SMTP port. HTTP 201 returns `id`, `token`, `smtpHost` and `smtpPort`. Credentials last up to four hours. The run token can list, read and label only its own captures. The token or listener owner can call `DELETE /v1/runs/{id}` to close the port and invalidate the token. The developer can still read the messages until they expire. The [CLI and MCP tools](agents.md) manage these credentials for tests.

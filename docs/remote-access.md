# Reading test mail away from a workstation

Design notes, 26 December 2026. We chose [short encrypted history for paired devices](adr/0001-encrypted-history-for-paired-devices.md). The first build uses a [dedicated relay](fleet.md) on a host you control.

## What must work offline

Each workstation catches mail and answers local test queries on its own. An agent can start a checkout test, trigger a receipt and check its content while the internet is down. The listener acknowledges SMTP after saving locally. The outbox retries independently.

## What happens when a workstation sleeps

Suppose a Linux box catches a receipt at 09:14 and sleeps at 09:15. The phone was offline until 09:20.

| Approach | What the phone can show at 09:20 | Cost |
| --- | --- | --- |
| Live connection | The workstation's last known status | Reading any mail requires the workstation to reconnect. |
| Live connection with a device cache | Previously downloaded mail, with the time of the last sync | The receipt is missing until the workstation reconnects. |
| Short encrypted history on a relay | The receipt, if the workstation finished uploading it before sleeping | The system must handle access for paired devices, expiry and deletion of attachments. |

The inbox should distinguish a workstation's last successful sync from the last time it was online. An offline workstation may have local messages that the relay has never seen.

## Links to a development server

A phone opening a link to `localhost` would reach the phone itself. Keep the original link intact. Offer a separate action for a configured project preview on the originating workstation. The stored email remains readable when the workstation sleeps, but a live preview needs the dev server. Never follow links while rendering a message.

## Where Webbuildr fits

The [native notification integration](notifications.md) uses Webbuildr for live events and push delivery to Apple and Android devices. The relay authenticates with a key scoped to a single Webbuildr application and environment. Phones and Macs continue to use their own approved reader grants. There is no second sign-in.

The notification endpoints authenticate each request separately. They receive routing IDs, expiry and any required device token. Email contents, attachments, inspection results and pairing approvals remain on the dedicated relay. A failed notification never blocks local SMTP or removes a synced message.

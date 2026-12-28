# Set up a personal fleet

Choose one always-on host you trust to process test messages. On every other workstation the only required process is a listener. Local SMTP works even before you pair a listener.

## 1. Run the relay

Use `make fleet` to build the binaries. Copy the matching executable to the host and name it `mcatch`. For this example the relay host is Linux with systemd.

```sh
sudo ./mcatch service install --mode relay --name 'Fleet relay'
./mcatch service status --mode relay
```

On that host, route a dedicated HTTPS origin through your existing reverse proxy to `127.0.0.1:1081`. An example Caddy site block follows. Replace the hostname with one that your workstations and phones can reach.

```caddyfile
mail.your-domain.example {
    reverse_proxy 127.0.0.1:1081
}
```

Pass the Authorization header and allow at least 24 MiB request bodies for encoded uploads. Keep request bodies and authorization values out of logs. Do not expose the workstation’s API or SMTP port. The relay does not accept SMTP.

If the proxy restricts paths, include `PUT /v1/projects`, `POST /v1/projects/action` and `POST /v1/projects/assign`. Include `GET /v1/library`, `PUT /v1/library/*` and every method on `/v1/templates` for template history, journeys and ignored changes. The proxy must pass percent-encoded paths through unchanged. With `rl`, add `--allow-path /v1/projects` to the existing rules to cover all three routes. If the inbox works but saving a project returns HTTP 401 with `realm="rl"`, check the tunnel rules before pairing again. Mailcatcher still requires a reader or owner token.

For remote management, also allow `/v1/workstations` and `/v1/uploader`. Listeners hold `GET /v1/uploader/commands` open for 20 seconds, so set the proxy's read timeout above 30 seconds.

Agents need `/v1/fixes` too. Claude and ChatGPT on the web need [a few more addresses](agents.md#connect-claude-or-chatgpt-on-the-web), and only after you turn agent access on.

For a local trial, start `./mcatch relay` in a terminal and use `http://127.0.0.1:1081` from a Mac on the same machine. For the Android debug emulator use `http://10.0.2.2:1081`. A physical phone needs a reachable HTTPS address.

To terminate TLS in the executable, run `mcatch relay --http 0.0.0.0:1081 --cert CHAIN.pem --key KEY.pem` instead of the service with a proxy. Add `--https --tls-name mail.your-domain.example` to local relay administration commands so they check the certificate against the correct hostname. Use `--ca CA.pem` for a private issuing authority. Readers and uploaders need a certificate trusted by their operating systems.

## 2. Approve your first reader

If you use [Webbuildr sign-in](webbuildr-link.md), choose **Continue with Webbuildr**, verify the invited email and compare the device code. The private build already knows the address. For a manual connection, choose **Other connection options** and follow the steps below.

Open **Settings → Devices** on the Mac or **Devices** on your phone. Choose **Other connection options**, select device approval, enter the relay address and name the device. On the relay host, list pending requests, verify the name, role and six digits, then replace CODE with those digits.

```sh
sudo ./mcatch approve --data-dir /var/lib/mcatch-relay
sudo ./mcatch approve --data-dir /var/lib/mcatch-relay --code CODE
```

A request expires after two minutes. The relay’s owner token can stay on the server. For a foreground relay using your own account, omit `sudo` and `--data-dir`. For a macOS relay service, use `/private/var/db/mcatch-relay`.

Approve each subsequent device on an existing reader. A **reader** can view and label all recent messages and approve new readers and uploaders. An **uploader** can publish its workstation’s captures and receive tag changes for those captures. It has no fleet inbox access. A **fixer** is an agent. It can read fix requests and the emails they point to, and reply to them.

## 3. Connect the workstations

For a Webbuildr fleet, open **Fleet map → Link another device** and copy the command for the new service. On a preconfigured machine, use `sudo mcatch link`. A linked machine keeps its grant across restarts. Use the steps below for manual pairing.

On the MacBook, open **Settings → Devices**, turn on **Upload from this Mac** and approve the separate uploader request. Use the same switch to pause and resume uploads without pairing again. On a remote Linux workstation, install the service and request upload permission.

```sh
sudo ./mcatch service install --name 'Linux 01'
sudo ./mcatch pair --data-dir /var/lib/mcatch-listener --url https://mail.your-domain.example
```

For a remote Mac use `/private/var/db/mcatch-listener`. Approve the uploader on your phone or Mac. This includes messages already retained on the workstation. Give workstations distinct names so a developer can recognize them in lists and link mappings.

```sh
sudo ./mcatch status --data-dir /var/lib/mcatch-listener
```

Look for `connected` and zero pending uploads. A new capture goes into the outbox in the same transaction as its local copy. The relay reports recent contact, the last confirmed sync, the current backlog and uploads that expired before confirmation. When a workstation is asleep it cannot report newer local mail.

## 4. Send a test

Point the local development server at `127.0.0.1:1025`. Use [these headers](tags.md) to label related messages, or let [a test run](agents.md) supply its own SMTP port and project. Confirm the capture appears on another paired device. Stop the originating listener for a trial and open a different synced email on the phone.

For a localhost link, use the message’s link action. Map the original origin to a trusted HTTPS route to the same development server. The apps preserve the path and query and show the destination before opening it. Set up that route separately. Opening the live page requires the dev server to be awake. Reading the email does not.

## Update and check workstations from here

Run `sudo mcatch service enable-management` once on each workstation you want to manage. Its entry in the fleet then offers updates and diagnostics. See [what this allows](service.md#manage-a-listener-from-another-device). Any reader paired with the relay can use it, so revoke devices you no longer trust. Revoking a workstation, or pairing it again, drops its pending command.

Diagnostics send one test email through the workstation's own SMTP port. The listener saves, reads and removes it outside the inbox. It never reaches the relay, a phone or a template's history.


## New mail alerts

Turn on **New mail** on each reader. Follow the [Webbuildr setup guide](notifications.md) for live delivery and iPhone and Android background alerts. Keep the integration key on the relay. Only Webbuildr needs Apple signing keys and Google sending credentials.

## Stop or revoke

Run `sudo ./mcatch unpair --data-dir /var/lib/mcatch-listener` to stop uploads while retaining local capture. The listener retries retiring its old grant if the relay is offline. `pendingRevocations` reports outstanding requests. Disconnecting a reader removes its saved connection independently. Use the relay host to revoke a lost device by ID.

```sh
sudo ./mcatch devices --data-dir /var/lib/mcatch-relay
sudo ./mcatch devices --data-dir /var/lib/mcatch-relay --revoke DEVICE_ID
```

Revocation prevents new requests. It cannot retract a file already exported or clear data on an offline device. [Service removal](service.md) keeps the data directory so a reinstall can resume.

## Storage and trust

Both processes keep a local encrypted database with a default 24-hour retention period from capture. For foreground processes set `--retention 6h`, for example. The shorter window can expire a queued upload. Each process hides expired messages immediately on query and prunes its database at startup and approximately once a minute while running. A stopped machine cannot prune until restart. Expiry does not promise physical erasure from disk or backups.

Template history outlives this window. The service keeps one encrypted copy of each version of a template, including its attachments, for 90 days after that design was last seen. Clearing mail does not remove it. Each service holds up to 200 templates with 40 versions each. That includes the 30 most recent suggestions in projects and the 30 most recent for unsorted mail. The copies can use 512 MiB in total. Past any of these limits the service drops whatever it saw longest ago. Listeners and the relay each keep their own history. To remove a template's copies, delete the template on every service that has it.

Use a separate private directory for each process. It contains the store key and owner token. Anyone with access to the entire directory can read that inbox. Message IDs, ordering and timestamps remain visible in the database. So do template IDs and the kinds of shared settings. Project, workstation and template names are encrypted. The relay decrypts messages to inspect them and serve authorized readers. This is encryption at rest with HTTPS in transit. It does not offer end-to-end encryption against the relay operator.

Local runs separate cooperating test clients through a dedicated loopback SMTP port and a short-lived run credential. A process with permission to read the owner’s files or another process’s environment is outside that isolation boundary. The listener accepts local test mail without SMTP authentication. Keep it on a trusted development machine.

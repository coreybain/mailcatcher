# Link a private Mailcatcher fleet with Webbuildr

On Mac, choose **Connect fleet** in the sidebar. On a phone, open **Devices**. Choose **Continue with Webbuildr**. A private build already has the address. Otherwise copy the fleet address from a trusted reader under **Fleet map → Link another device** and paste it once.

Sign in with the invited email. Enter the email code on the Webbuildr page, then check that the device name, role and second code match the requesting device. Approve the request and return to Mailcatcher. It expires in ten minutes. Your browser never needs the relay owner token.

- A reader can read recent mail and approve other devices. A Mac asks separately before uploading its local captures.
- A workstation uploads new and retained mail. On a machine with the boot listener installed, use **Copy Link Command** on a reader or run `sudo mcatch link` if the machine has a fleet address. Open the printed link on a phone or Mac and compare the code. The listener finishes linking in the background.
- **Fleet map** shows workstations and readers. Select a workstation to see its last contact, sync time and backlog. A dashed connection means no contact in two minutes or an unreachable relay. A closed reader may be idle. If the relay is offline, the last reported figures may be stale.

Use **Other connection options** to pair with an existing reader or use the relay owner token. Revocation and local storage work as described in the [fleet guide](fleet.md#stop-or-revoke). Signing out of a browser does not revoke a device.

## Set up the private service

Use a dedicated Webbuildr checkout with workspace dependencies, Node 24 or newer, and a separate HTTPS sign-in hostname. The relay and the sign-in service run on the same host. Use the Webbuildr access list, login routes and email outbox with a dedicated database. The invitation is independent of Webbuildr editor accounts and notification credentials.

From the Mailcatcher checkout, first run the integration test. It uses a disposable database and an in-memory email transport.

```sh
export MAILCATCHER_DIR="$PWD"
export WEBBUILDR_DIR=/path/to/webbuildr
make link-test WEBBUILDR_DIR="$WEBBUILDR_DIR"

cd "$WEBBUILDR_DIR"
export MCATCH_IDENTITY_HOME="$HOME/.local/share/mailcatcher/identity"
export MCATCH_SIGNIN_ORIGIN=https://login.example.org
export MCATCH_OWNER_EMAIL=owner@example.org
node --import tsx "$MAILCATCHER_DIR/connect/webbuildr.mjs" init
```

Keep the identity directory private and include it in protected backups. Install only its `webbuildr-link.json` in the relay data directory, owned by the relay account with mode 0600. Restart the relay with the updated binary and its existing data directory. The file contains an approval key. It is separate from the optional notifications file `webbuildr.json`. Never put either in a distributed app.

Run the following as a supervised, unprivileged service at boot. Use a protected environment file with `RESEND_API_KEY` and `VE_MAIL_FROM` for Webbuildr. Leave `DATABASE_URL`, `VE_AUTH_STUB` and `VE_OAUTH_DOUBLE` unset.

```sh
cd "$WEBBUILDR_DIR"
export MCATCH_MAIL_FILE=/private/path/to/webbuildr-mail.env
export MCATCH_RELAY=http://127.0.0.1:1081
export MCATCH_SIGNIN_PORT=1082
node --import tsx "$MAILCATCHER_DIR/connect/webbuildr.mjs" serve
```

Forward only `/signin/` and `/_ve/access` and its subpaths from the sign-in host to the loopback sign-in port. Preserve the public Host, Origin and cookie headers. Disable request recording and caching. Keep the relay’s own HTTPS endpoint separate. Expose only its required [native API routes](api.md). Do not forward `/v1/webbuildr/` externally.

## Configure the address once

For private Mac, iOS and Android builds, set `MCATCH_FLEET_URL` to the relay HTTPS origin when running `make mac`, `make ios`, `make testflight` or `make android`. The address is visible in the build. Leave it unset for public downloads.

For a boot listener, place the same HTTPS origin on a single line in `fleet.url` inside the listener data directory. The defaults are `/private/var/db/mcatch-listener` on macOS and `/var/lib/mcatch-listener` on Linux. For a foreground listener, pass `--data-dir` to `mcatch link`. The explicit `--url` option overrides the file. Link only to an address you trust with your development mail.

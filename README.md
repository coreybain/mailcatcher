<img src="assets/AppIcon.png" width="72" height="72" alt="">

# Mailcatcher

Catch development email on a Mac or Linux workstation and read it on a Mac, iPhone or Android phone. The listener accepts SMTP on loopback and never delivers the email to a recipient. Choose a project to see ordinary mail and private test runs together.

[Download the Mac app](https://github.com/coreybain/mailcatcher/releases/latest/download/Mailcatcher-macOS-arm64.zip) · [Mac and Linux services](https://github.com/coreybain/mailcatcher/releases/latest) · [Agent quickstart](docs/agents.md) · [MIT license](LICENSE)

![Mailcatcher showing a booking email, its test run and two warnings](docs/images/inbox.png)

## Catch your first email

On an Apple silicon Mac with macOS 14 or later, unzip the Mac download, move `Mailcatcher.app` into `~/Applications` and open it. The app includes the listener. If macOS blocked the 0.2.0 download, replace it with the signed and notarized Mac app from 0.2.1 or later. You can also [build from source with updates enabled](docs/updates.md#build-a-mac-app-that-follows-the-public-releases).

For a headless Mac or Linux workstation, download the matching `mcatch-<os>-<architecture>` file. Rename it to `mcatch`, run `chmod +x mcatch`, then start `./mcatch serve` or [install the boot service](docs/service.md).

Set your development server's SMTP host to `127.0.0.1` and port to `1025`. Leave authentication and TLS off. Mail without a project or matching sender appears in **Unsorted**. The Mac app stops its bundled listener when you quit. A system listener can run independently of the app.

In Preview, choose **Load images** to approve a remote image host for this message or select **Always Allow** to remember it on this device. Loading an image can tell the host when you opened the message. [How image previews work](docs/inspection.md#image-previews)

## Sort mail into projects

On Mac, click **+** beside **Projects** in the sidebar. Click **Projects** or **Workstations** to collapse or expand that section. On your phone, choose **New project** beside the project filter. Enter a name, add sender addresses or pick from recent unsorted senders, then save. You can also open an unsorted email and choose **More → Assign sender** to use its address.

Drag an email onto a saved project, or Control-click the email and choose **Assign to Project**. Use Command-click or Shift-click to select more than one email. Option-drag a single email to assign it immediately.

A normal drop opens a preview. Choose the selection, an exact sender, a domain or the provider and its subdomains. Click **Review** to check matching mail across the inbox, including mail outside your current filters. Turn on **Automatically assign future matches** to save a rule. For shared hosts such as Gmail and Outlook, stick to exact addresses. If another project owns an overlapping rule, you can move existing mail without changing that rule.

**Undo** reverses the last assignment and any rule it created, provided nobody has changed the project catalogue since. On a paired Mac, wait for local mail to upload before assigning it. Other readers see the changes when they refresh.

On Mac, hover over a project and click **•••**, or Control-click the row. Choose **Project Settings → Rules** to add senders, domains, recipients, subject keywords and automatic tags. The preview shows which loaded messages would move. **Settings → Projects** also suggests domains that appear more than once in Unsorted.

Manual assignments take priority over automatic rules. Mailcatcher checks sender addresses first, then exact domains, providers, recipients and subject keywords. Each address can belong to one project. Changes apply to existing and future mail. Mailcatcher matches the full From address without regard to case and uses the SMTP sender if From is missing. Private runs and the `X-Mailcatcher-Project` header take priority.

To change a project’s icon, colour or logo, open **Project Settings → Appearance**. The [Mac guide](apple/README.md#project-settings) covers alerts, testing, saved examples, cleanup and recovery.

The relay shares its projects with all paired readers. A standalone listener keeps its own projects. Update the relay or standalone listener along with the app to enable project editing.

## Try the booking example

With the Mac app running, wait for **Listening on 1025**. Run this command from the source checkout with Python 3.

```sh
~/Applications/Mailcatcher.app/Contents/Helpers/mcatch run --project Harbour --name "Cabin booking" -- python3 examples/booking.py --inbox
```

The example sends six fictional booking emails in one private run. Open **Your cabin is booked** and select the two warnings. Then choose **Compare A/B** in the message menu. Both versions contain `HL-2841`. Only B has a plain-text alternative and an HTTPS destination.

For a development build, use Go 1.26 or newer, Xcode and Python 3. Run these commands from the repository root, then use `make demo` once the listener is ready.

```sh
make mac
open build/apple/Build/Products/Release/Mailcatcher.app
```

## Use it across your fleet

With [Webbuildr sign-in](docs/webbuildr-link.md), choose **Continue with Webbuildr** and approve the device code. Private builds know the fleet address. Open **Fleet map** on Mac or **Devices** on a phone to check sync status, inspect a workstation or link a new service.

| Where | What to run |
| --- | --- |
| MacBook | Open the [native Mac app](apple/README.md). It merges local and synced mail by capture ID. |
| Always-on host | Run one [relay](docs/fleet.md). It keeps an encrypted copy for 24 hours by default. |
| Remote Macs and Linux boxes | Install the [headless service](docs/service.md) once. It starts at boot, including before login, and retries interrupted uploads. |
| iPhone | Install an [internal TestFlight build](apple/README.md#internal-testflight-builds) or run the app from Xcode. Pair through Devices. |
| Android | Install the [Android app](android/README.md) and request approval. |
| CI and coding agents | Use [the CLI or stdio MCP](docs/agents.md) on the workstation sending the email. |

The relay can read synced messages. Use a host you control and HTTPS for remote access. Each workstation keeps catching mail when the relay is offline. A phone can open an email after the workstation sleeps if the upload completed first. The [fleet guide](docs/fleet.md) covers pairing, revocation, retention, and localhost preview links.

For a private alert on each new capture, turn on **Settings → General → Notify me about new mail** on Mac or **Devices → New mail** on your phone. Tap the alert to open the exact email. One [Webbuildr connection](docs/notifications.md) on the relay handles live alerts on Mac and push delivery to iPhone and Android. Android builds without the [optional receiver](android/README.md#optional-android-push-receiver) use live updates while open and periodic background checks.

## Updates

After you install a [release-enabled build](docs/updates.md), the Mac app checks GitHub Releases in the background. Click **Update ready** in the sidebar to read the highlights, open the full release notes or choose **Restart & Update**. Use **Settings → Updates** to check manually or turn off automatic downloads. Headless Mac and Linux services update only if you [enable their schedules](docs/service.md#update-a-service). Phone distribution stays separate.

## Test an email

Run the following example with a local listener running. Each test gets its own SMTP port and run credential. The CLI returns a failing exit code when an assertion fails.

```sh
make build
export PATH="$PWD/build:$PATH"
mcatch run --project Harbour --name booking -- sh -ec '
  python3 examples/booking.py
  mcatch compare --experiment cabin-confirmation --tag checkout \
    --variant variant-a --variant variant-b --contains HL-2841 --links 1
'
```

Add `--require-text --https-only` to reproduce the two deliberate failures in A. Use `--json` for a machine-readable report. To connect an agent, register the executable as a stdio MCP server with argument `mcp`. See [the eight tools and examples](docs/agents.md), [tagging](docs/tags.md) and [inspection rules](docs/inspection.md).

## Build and verify

| Command | Result |
| --- | --- |
| `make build` | Local `build/mcatch` binary. Run `build/mcatch serve` for standalone capture. |
| `make fleet` | macOS and Linux arm64 and amd64 binaries and checksums in `dist/`. |
| `make mac` | Locally signed arm64 app with the listener embedded, plus a ZIP. |
| `make release` | Packages an ad hoc development build, four service executables and a signed update manifest locally. |
| `make release-notarized` | Verifies the finished Mac ZIP and packages the [public release](docs/updates.md#notarize-the-mac-download). |
| `make ios` | iOS Simulator app and ZIP. Use Xcode signing to run on a physical phone. |
| `make testflight DEVELOPMENT_TEAM=TEAM_ID` | Archives the iOS app and uploads it to Apple for internal TestFlight testing. |
| `make android` | Debug APK. Requires JDK 17 and Android SDK 35. |
| `make test smoke` | Go race suite, vet, and a real SMTP, CLI and MCP test on disposable ports. |
| `make notifications-test WEBBUILDR_DIR=/path/to/webbuildr` | Sends real SMTP mail through a temporary relay and Webbuildr’s local notification test server. |
| `make apple-test` | Swift model and integration tests using a temporary listener and relay. |
| `make android-test` | Android JVM tests and lint. |

The local `make mac` build uses an ad hoc signature. Android uses a debug certificate. The iOS simulator and TestFlight builds are separate. See [verification notes](docs/verification.md) for the test history and remaining limits.

## Design and implementation

The [brief](docs/brief.md) and [glossary](GLOSSARY.md) describe the workflow. The [original mockups](docs/mockups/index.html) use the same booking example. See [artwork prompts](docs/mockups/prompts.md), [backend rationale](docs/remote-access.md), [API](docs/api.md), [encrypted history](docs/adr/0001-encrypted-history-for-paired-devices.md) and [run isolation](docs/adr/0002-scope-agent-access-to-a-run.md).

Created in [T3 Code](https://t3.codes).

# Mailcatcher for Mac and iPhone

The Xcode project has one multiplatform SwiftUI target. It supports macOS 14 and iOS 17 or later. Use Xcode 16 or later with Swift 6 and run the following commands from the repository root.

## Build

Build the native listener before the Mac app. The Mac build copies it into the app’s Helpers directory. A release build requires the helper. For a different path, pass an absolute path in the Xcode build setting `MCATCH_BINARY`.

```sh
mkdir -p build
go build -o build/mcatch ./cmd/mcatch
xcodebuild -project apple/Mailcatcher.xcodeproj -scheme Mailcatcher \
  -destination 'platform=macOS' -derivedDataPath build/apple \
  -configuration Debug -jobs 3 build
open build/apple/Build/Products/Debug/Mailcatcher.app

xcodebuild -project apple/Mailcatcher.xcodeproj -scheme Mailcatcher \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/apple-ios \
  -configuration Debug -jobs 3 CODE_SIGNING_ALLOWED=NO build
```

For an iPhone, open the project in Xcode, choose your development team under Signing & Capabilities and select the phone as the destination. The phone connects to a relay and does not run an SMTP listener.

## Update Mailcatcher on Mac

Build with `make mac-updating` to follow public Mailcatcher releases. Mailcatcher checks GitHub Releases when it opens and about every six hours while it runs. It downloads and verifies new versions in the background. Click **Update ready** at the bottom of the inbox sidebar to read the highlights without leaving your email. **Full notes** opens the matching release on GitHub. Close the popover to keep working or choose **Restart & Update** to install that version. After restarting, choose **Mailcatcher → What’s New in Mailcatcher…** to read the installed version’s highlights again.

Choose **Mailcatcher → Check for Updates…** to check now and download any available update. **Settings → Updates** shows the installed version, the last successful check and any problems. Failed background checks leave your inbox undisturbed.

Turn off **Automatically check for and download updates** to use manual checks only. Mailcatcher still verifies any previous download locally at launch. Development builds without an update source show the installed version with update controls disabled. See [how to package a release](../docs/updates.md#package-a-release) to set the repository and verification key.

## Internal TestFlight builds

The iOS app uses bundle ID `com.spiritdevs.Mailcatcher`. The first upload requires an [App Store Connect record](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/) for that ID. Xcode Organizer can also create the record during distribution.

On a Mac signed into Xcode with access to that app, replace TEAM_ID with the Apple developer team ID and run this command from the repository root. It **uploads a build to Apple** for internal testing.

```sh
make testflight DEVELOPMENT_TEAM=TEAM_ID
```

The [export settings](TestFlight.plist) use the archive’s team, let Xcode manage build numbers and include debug symbols. After Apple processes the build, add the tester to an [internal group](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/). On the iPhone, accept the invitation in TestFlight, install Mailcatcher and choose **Connect to Relay**. Use the [fleet setup guide](../docs/fleet.md) to pair the phone.

## Mac settings

Press **⌘,** or click the gear in the inbox. **General** controls notifications and lists the sites you trust to load images. In **Projects**, click **+** to create a project. You can also open archived projects and restore mail from Trash here. **Devices** opens the fleet map. **This Mac** shows the local capture status, SMTP address and upload controls. **Updates** shows your installed version and lets you check for a new one.

## Project settings

Hover over a project in the sidebar and click **•••**, or Control-click its name. Use **Edit Senders** to jump straight to the rules. **Project Settings** opens five tabs. Press **⌘1** through **⌘5** to switch between them.

| Tab | What you can change |
| --- | --- |
| Appearance | Set the display name, symbol and colour, or drop in a PNG or JPEG. The original project name still works in mail headers. Choose what the sidebar counts and whether to flag issues. |
| Rules | Add senders, exact domains, recipients, subject keywords and tags. Check the preview before saving. Test runs and explicit project headers take priority. |
| Notifications | Pick which mail triggers an alert, set a sound, group alerts by test run or set quiet hours. Enable notifications in General first. |
| Testing | Pick a workstation, identify the environment and flag unexpected senders or link destinations. To route mail from one app, enable a separate SMTP port, save and point that app to the address shown here. |
| Storage | Shorten the time before mail moves to Trash, archive a project or delete its settings and rules. Both archiving and deleting keep its messages. Find archived projects in **Settings → Projects**. |

If you watch a test run, its one-time warning takes priority over project notification filters.

A relay shares appearance, rules, checks, archiving, retention and saved examples with its readers. The sidebar count, pin, read status, alerts, default filters and extra SMTP ports belong to this Mac. Each port accepts connections only from this machine.

To compare an email with a previous version, choose **More → Save as Example** on the first one. Open another email in that project and choose **More → Compare with Saved Example**.

**Clear Messages** covers the whole project, even with a filter on. When connected to a relay, clearing and exporting skip mail that exists only on this Mac. Upload it first to include it or save it as an example. It skips saved examples and messages that arrive after the preview. Choose **Undo** or **Settings → Projects → Trash** to bring mail back. A restored message skips automatic project cleanup. The host still expires every message, including saved examples. Choose **Export Messages** before then to keep a copy with attachments.

## Choose a listener

The Mac app starts its bundled listener on launch, restarts it if it exits unexpectedly and stops it when you quit. Closing the inbox window leaves the listener running. Point your development server at SMTP host `127.0.0.1` and port `1025`, with TLS and authentication off. The private API listens on loopback port `1080`. The listener stores its encrypted inbox and owner credential in `~/Library/Application Support/Mailcatcher/Listener`. Set `MAILCATCHER_DATA_DIR` to a fresh absolute directory for an isolated test run.

If a boot service already occupies those ports, open **Settings → This Mac → Pair with System Listener**. Compare the six digits, then approve the reader within two minutes. For the default service directory, replace CODE with the number on screen.

```sh
sudo mcatch approve --relay=false --data-dir /private/var/db/mcatch-listener --code CODE
```

The desktop app saves the local reader key separately from the fleet key in Keychain. Quitting or forgetting the local reader leaves the boot service running. Manage that service’s uploads through its owner account.

## Connect the fleet

Open **Devices** on iPhone or **Settings → Devices** on Mac. Choose **Other connection options**, enter the relay’s HTTPS address, choose **Device approval** and select **Request Pairing**. For the first reader, run the following command on the relay host within two minutes. Replace CODE with the six digits shown in the app. If the relay uses a custom data directory, add `--data-dir DIR`.

```sh
mcatch approve --code CODE
```

The relay’s owner token stays on the host. For subsequent readers, check the device name, role and code on an approved reader before approving the request. A relay reader can read the fleet’s recent mail and approve other devices.

For the bundled listener, open **Settings → Devices** and turn on **Upload from this Mac**. On first use, compare the code and approve the uploader. The fleet map and list show this Mac once, with both roles. The sidebar uses the fleet name for the local workstation.

Turning the switch off pauses uploads and keeps the pairing across restarts. Local capture and reading continue. Turning it back on uploads queued mail that has not expired. Choose **This Mac → Unpair Uploader** to remove the upload grant and clear the queue. **Devices → Relay details → Disconnect Reader** removes this app’s relay connection independently. The relay retains previously uploaded messages until expiry.

The inbox displays up to 500 recent captures per service and merges copies by ID. Devices shows the last contact, last successful sync, queue and expired uploads. A workstation can go offline before syncing a message. The inbox and analytics flag incomplete history. Opened messages use a bounded in-memory cache. The encrypted history on the relay remains available when a workstation sleeps.

The inspector shows local delivery checks, MIME parts, headers, envelope data and recent template metrics.

## New mail notifications

On Mac, open **Settings → General** and turn on **Notify me about new mail**. On iPhone, turn on **Devices → New mail**. Allow notifications when prompted. Tap an alert to open the exact message, even if another project is selected or the message is older than the latest 500. An expired capture or disconnected reader shows a message unavailable screen.

The first successful sync on each connection sets a baseline. Subsequent checks ignore edits, duplicate uploads and old history. The apps use your existing relay pairing. Configure [Webbuildr on the relay](../docs/notifications.md) for live updates on Mac and background delivery to iPhone. The Webbuildr integration key stays on the relay.

On Mac, Mailcatcher waits for a live event from the relay while the app is running. When an event arrives, it refreshes the inbox and checks the actual capture before showing an alert. The app checks the local listener, pending approvals and watched runs every four seconds. It also rereads the relay inbox about every 30 seconds to catch missed events. If live updates are unavailable, the Mac resumes checking the relay inbox every four seconds.

In a message, choose **More → Watch Run** to alert once on the next error or warning that meets your threshold. Watches last for the current app session while Mailcatcher checks mail. In the foreground a watched warning takes priority over a generic arrival alert. Alerts omit the sender, recipients, subject, message body and links. Only opaque IDs identify the capture and app installation.

### iPhone delivery

For device builds, enable Push Notifications on the Apple developer account’s App ID and use a provisioning profile that includes it. The iPhone target signs Debug with the development entitlement and Release with production. Webbuildr delivers alerts through Apple Push Notification service (APNs) for `com.spiritdevs.Mailcatcher`.

Opting in sends this installation’s random ID, APNs token and environment to the paired relay. The relay passes the routing IDs and device token to Webbuildr for delivery. TestFlight uses the production endpoint. If registration fails, Webbuildr isn’t configured or the app is running in Simulator, the foreground app continues to check for new mail every four seconds.

Turning alerts off or disconnecting rotates the installation ID and requests removal from the relay. If the relay is unreachable, removal may be unconfirmed. A stale notification cannot open mail from a new pairing.

## Read mail on Mac

Click the sender in the toolbar to see full addresses, the workstation, the run and tags. Click the tags to edit them or the check result to open the inspector.

In Preview, Text and Source, the subject scrolls with the email. Click the compact subject in the toolbar to return to the top, or choose **More → Message Details** without leaving your place. In a narrow window, the display options move into a menu and the inspector opens in a sheet.

## Read mail on iPhone

Open a message to see its subject above the email. The toolbar shows the sender, recipient, time and check status. Tap the sender for full addresses, workstation, run, tags and checks.

Scroll down to move the subject into the toolbar. Tap the compact subject to return to the top. To check the sender without losing your place, choose **More → Message Details**. **More → Delivery Details** opens the inspector for SMTP and MIME information.

## Verify

```sh
MCATCH_BINARY="$PWD/build/mcatch" swift test --package-path apple -j 3
```

The integration test starts a listener and relay on temporary loopback ports. It sends a test email, checks inspection results, pairs readers and an uploader, checks permissions, stops uploads and verifies the synced message is readable after the listener exits. A separate temporary relay without `webbuildr.json` verifies that registration falls back to polling and removal can be repeated. Without `MCATCH_BINARY`, Swift runs the unit tests and skips the integration tests.

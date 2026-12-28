# Mailcatcher for Android

The Android app reads a [Mailcatcher relay](../docs/api.md) or a single listener. The app needs Android 9 or newer.

## Build

Use JDK 17 and the Android SDK with platform 35 installed. Set `ANDROID_HOME` or add `sdk.dir` to an untracked `local.properties` file in this directory. From this directory, run the following command.

```sh
./gradlew :app:assembleDebug :app:testDebugUnitTest :app:lintDebug
```

The APK lands at `app/build/outputs/apk/debug/app-debug.apk`. Its application ID is `app.mailcatcher.android`. Android Studio can also open this directory directly.

## Connect

1. Enter the HTTPS origin of your relay and give the phone a name.
2. Tap **Request approval**. On a paired phone or Mac, open **Devices**, check the name, role and six-digit code, then approve. The code expires after two minutes.
3. To connect with a server token instead, tap **Use an access token**. An owner token grants more access than a paired reader needs.

A debug build on an emulator fills in `http://10.0.2.2:1080` for a listener running on the host. Change the port for a local relay. Debug builds allow HTTP only for the emulator host, localhost and 127.0.0.1. Release builds require HTTPS. No build contains a preset token.

## Read and test

- The inbox refreshes while open. Filter the latest 100 captures by project, workstation, issues or several tags. A message must match every selected tag.
- Project names, icons, colors and logos come from the shared settings. Mailcatcher picks a similar Android icon for each SF Symbol and keeps the default when it has no match. Tap **Archived** beside the projects to show archived ones. Their mail stays under **All projects**.
- Saved mail has a bookmark and still expires with the server's retention window. Mail in Trash is hidden. Manage both, along with appearance and domain, recipient or keyword rules, in the Mac app.
- Open **Devices** to check the last sync, pending count and number of messages that expired before the relay confirmed upload. Analytics flags partial history even after the pending count returns to zero.
- Open a message to read it. Tap the status row or the information icon for checks, tags, SMTP and MIME details, attachments, template history and the original source. Saving a file uses Android’s document picker.
- Under **Checks**, choose **Preview fixes** to simulate a missing plain-text part or local link replacements. The approximate size excludes changes to MIME boundaries and transfer encoding. The app never submits this preview as a capture.
- Select **Links** to see a destination before launching it. For localhost links, save the HTTPS origin of an existing, trusted route to your development server. A mapping is specific to the project, workstation and original origin. The preview sends the original path and query to your chosen server only when you tap **Open preview**. Mailcatcher does not create the route.
- To compare two captures, give each the same experiment and run. Tag one `variant-a` and the other `variant-b`. Tap **Compare A/B**, enter the expected text and choose **Check both emails**. The checks cover the expected text, one distinct link, a plain-text part and HTTPS destinations. The comparison requires an online server.

## Notifications

Under **Devices**, turn on **New mail**, **Run notifications** or both. Grant Android notification permission when prompted. Run alerts support **Errors only** and **Watched runs only**. Select **Watch this run** in the message inspector to follow a run.

Tap an alert to open its exact message, even with the app closed or the inbox filtered. A run alert opens a capture with a matching issue. The app uses a one-time reference on this phone and retrieves the capture by ID. An expired or unavailable message shows an error. Turning off an alert type clears its outstanding notifications. Disconnecting clears all local notification references.

### Delivery through Webbuildr

The phone registers with your [paired relay](../docs/notifications.md). Webbuildr handles delivery. Only Webbuildr holds sender credentials and sends Android pushes. The phone has no sender account or Webbuildr API key.

The default build uses live updates while Mailcatcher is open. The relay holds each request for up to 15 seconds and responds when a capture arrives. Mailcatcher cancels the request when it leaves the foreground. If live updates are unavailable, regular inbox checks continue while the app retries. Check **Devices** for the current delivery mode.

### Optional Android push receiver

To receive new-mail alerts while the app is closed, build with the Android client configuration for the Firebase project used by Webbuildr.

1. Register the Android app ID `app.mailcatcher.android` in that project and download its [Android client configuration](https://firebase.google.com/docs/cloud-messaging/android/get-started).
2. Put the client file at `android/app/google-services.json`. Keep it out of version control. Server credentials belong in Webbuildr.
3. Run the build command above. Without that file, Gradle leaves out the messaging SDK, plugin and receiver.
4. On a phone with Google Play services, pair with your relay, enable **New mail** and grant notification permission. **Devices** shows when Webbuildr push is registered.

The optional receiver in `app/src/fcm` uses Firebase Messaging 25.1.3 with [Firebase Installation ID registration](https://firebase.google.com/docs/cloud-messaging/migrate/tokens-to-fids). Messaging initializes after opt-in. Analytics and automatic initialization stay disabled.

Mailcatcher calls `register()` and receives the Firebase Installation ID (FID) asynchronously in `onRegistered`. The phone saves the FID and pending upload in its encrypted vault. WorkManager retries the upload separately. Repeated callbacks for the same FID share pending work, and the phone periodically refreshes the registration. WorkManager inputs contain only the operation name.

Two identifiers serve different purposes.

- The Mailcatcher installation UUID identifies this phone’s registration with the paired relay. It stays the same when delivery switches between live events and Android push.
- The FID identifies the app instance to Firebase. The relay API carries this opaque value in the existing `token` field alongside `platform: "android"`. Configure Webbuildr with `android.targetField` set to `"fid"`. Only Webbuildr sends the push.

Webbuildr sends a [high-priority data message](https://firebase.google.com/docs/cloud-messaging/android-message-priority) with two strings, `installationId` (the Mailcatcher UUID) and `messageId` (matching `[A-Za-z0-9_-]{1,64}`). Omit the notification payload. The phone checks the active installation and posts a generic local alert immediately. It fetches content from the relay when you tap the alert.

Android push replaces the live feed once registered. If registration fails, the phone uses live updates while open and retries in the background. Turning off **New mail** clears the saved FID and pending alerts and queues removal from both the relay and Firebase messaging. Re-enabling the feature creates a new Mailcatcher UUID. Firebase may reuse the FID.

### Periodic checks

Inbox checks run alongside either delivery mode. The app checks the latest 100 captures roughly every four seconds while open with alerts enabled, or every eight seconds otherwise. WorkManager also checks about every 15 minutes when connected. Android can delay delivery and periodic checks. Busy inboxes may push an email out of the polling window between checks. Run warnings use inbox checks. Shared encrypted history prevents duplicate alerts across delivery modes. Notification text omits subjects, addresses, message bodies, links and run names.

## Local history

The phone encrypts the token, preferences, inbox summaries and opened messages with an Android Keystore key. It stores up to 32 MiB of opened messages. The app drops expired entries on refresh or when reloading the cache. You can read mail uploaded before a workstation went offline while the relay is reachable. When the phone itself is offline, it can reopen only messages still in its cache.

**Disconnect this phone** removes the local account, cache, mappings and notification preferences. Revoke a lost phone separately on the server. Any files you exported through Android’s document picker remain where you saved them.

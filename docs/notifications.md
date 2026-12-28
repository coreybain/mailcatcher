# New mail notifications

On Mac, turn on **Settings → General → Notify me about new mail**. On a phone, turn on **Devices → New mail**. Allow notifications when prompted. Each device starts with alerts off. You can watch a test run without enabling an alert for every email.

Click or tap a notification to open the email that triggered it, even when another project is selected or a newer email has arrived. Mailcatcher looks up the capture by ID using the original pairing. It never follows links in the email on its own. Expired captures and revoked connections can't open a different email.

## Delivery

Mailcatcher sends every remote alert through Webbuildr's notification API. One Webbuildr application and integration key cover the fleet. Phones register with their paired relay. Webbuildr holds the provider keys and selects the delivery method for each installation.

| Device | With Webbuildr | When delivery is unavailable |
| --- | --- | --- |
| Mac | A live event wakes the running app's inbox refresh. Local SMTP mail stays local unless you enable uploads. | Checks the local listener and synced mail about every four seconds while running. |
| iPhone | Webbuildr sends through Apple Push Notification service (APNs), including while the app is in the background. | Checks while the app is active. Simulator builds use this mode. |
| Android | Webbuildr sends through Firebase Cloud Messaging (FCM) to Google Play phones with the optional receiver. A tap opens the capture. | The app listens for live events while open. WorkManager schedules background checks roughly every 15 minutes. Android can delay them. |

Check **Devices** for the Android delivery mode. Webbuildr asks Google for [high priority delivery](https://firebase.google.com/docs/cloud-messaging/android-message-priority) so a sleeping phone can show a new-mail alert. The receiver displays the alert locally without waiting for a mail download. Network and operating system limits can still delay delivery. The Android client needs no companion app or permanent service.

The relay sends Webbuildr the installation UUID, capture ID (which includes its timestamp), expiry and delivery type. Push also needs a device destination, plus the signing environment for Apple. Google receives the Android destination, package name, delivery options and the two IDs. No sender, recipient, subject, message body, test code or link travels in the push. The relay keeps the encrypted mail history, pairing grants and Webbuildr bearer key.

## Connect a relay

Use a dedicated Webbuildr application in native mode. Deploy the native notification routes and their database migration in Webbuildr first. Use the application or environment origin, not a builder admin address or a version preview. Upgrade the [relay and listeners](service.md) with the matching Mailcatcher binaries.

### 1. Generate the relay credential

Run this on the relay host with the application's immutable project ID. For the macOS service use `/private/var/db/mcatch-relay`. For Linux use `/var/lib/mcatch-relay`. For a foreground relay, omit `sudo` and use its private `--data-dir`.

```sh
sudo ./mcatch notifications init \
  --data-dir /private/var/db/mcatch-relay \
  --url https://mailcatcher.example.test \
  --project-id YOUR_PROJECT_ID
```

The command creates a private `webbuildr.json` in the existing relay directory. It prints a JSON object containing only `projectId`, `environment` and `keySha256`. Rerunning it for the same project returns the same values. It refuses to overwrite a different configuration. For a nonproduction environment, use the matching origin and add `--environment staging`, substituting its actual key. Use a distinct relay key per environment.

### 2. Enable the project in Webbuildr

Add the printed object to the JSON array in the Webbuildr deployment secret `VE_NATIVE_NOTIFY`. Preserve every other project's entry. The object alone enables live events. Add either or both provider sections to that same object. Another app gets its own Webbuildr project, key, package name and credentials. Its backend can call the same API with its own event IDs.

#### iPhone

For iPhone background alerts, add the following `apns` property to that entry. Use an [APNs signing key](https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns) for your app and environment. Store the PEM with JSON-escaped newlines in the secret manager. Keep signing keys out of source control, chat, the relay and client builds.

```json
{
  "apns": {
    "topic": "com.spiritdevs.Mailcatcher",
    "alert": { "title": "Mailcatcher", "body": "New test email. Tap to open." },
    "production": {
      "teamId": "TEAMID1234",
      "keyId": "KEYID12345",
      "privateKey": "<APNs signing key in PEM format>"
    }
  }
}
```

Use `production` for TestFlight or a distribution build. For Debug on a development device use `sandbox` with its own credentials. Both may be present. Enable Push Notifications on the app's Apple App ID and use a [signed iPhone build](../apple/README.md#iphone-delivery) provisioned for push.

#### Android

Register `app.mailcatcher.android` in the Firebase project Webbuildr will use for this app. Enable the [Cloud Messaging HTTP v1 API](https://firebase.google.com/docs/cloud-messaging/send/v1-api) and give a dedicated service account permission to send to that project. Keep its private key in Webbuildr's deployment secret. The nested `android.projectId` is Google's project ID. The outer `projectId` remains Webbuildr's.

```json
{
  "android": {
    "projectId": "your-firebase-project",
    "packageName": "app.mailcatcher.android",
    "targetField": "fid",
    "clientEmail": "webbuildr-push@your-firebase-project.iam.gserviceaccount.com",
    "privateKey": "<service account private_key in PEM format>"
  }
}
```

Build the [optional Android receiver](../android/README.md#optional-android-push-receiver) with that project's Android client configuration. Keep the service account file out of the APK and off the relay. Mailcatcher uses [Firebase Installation IDs](https://firebase.google.com/docs/cloud-messaging/migrate/tokens-to-fids) for delivery. Its own installation UUID changes on opt-out or disconnect. A notification for the old pairing cannot open mail under a new one.

### 3. Check delivery

Apply the deployment secret in Webbuildr. Check the project's advertised capabilities from the relay host. This command reads the file on disk and sends no notification.

```sh
sudo ./mcatch notifications check --data-dir /private/var/db/mcatch-relay
```

Expect `"live":true`. Check `"android":true` for Android push and `"production":true` inside `apns` for TestFlight. These flags report which providers Webbuildr has configured. A real delivery test still needs a device. Restart the relay after changing its file. For the macOS service use `sudo launchctl kickstart -k system/dev.mcatch.relay`. For Linux use `sudo systemctl restart mcatch-relay.service`.

Open the updated app and enable **New mail**. After the first inbox refresh, select a different project and lock the phone. Send a fresh test message to the workstation, then tap the alert. Check that the correct message opens. If registration fails, check the project origin, deployment secret, Android package or Apple signing environment, and OS notification settings.

## Privacy and reliability

The relay queues the first upload of a fresh capture. It skips pairing history, duplicate uploads, tag edits, captures predating registration and mail older than five minutes. Keep workstation clocks in sync. The queue is bounded and lives in memory. When Webbuildr returns HTTP 429 or 503 with a positive `Retry-After` in seconds, the relay waits at least that long and makes up to two more attempts. Expiry, opt-out, replacement and revocation cancel pending retries.

Webbuildr's live feed retains up to 100 recent IDs per installation for at most five minutes. It keeps separate hashed receipts for 24 hours to suppress duplicate sends. Each project environment allows 240 publish attempts and 120 waits per minute across all installations. OS delivery rules, offline devices, overload and restarts can delay or drop alerts. Check the inbox for missed messages.

Turning alerts off requests removal of the installation. A device offline when disconnected may leave a registration behind. [Revoke the reader](fleet.md#stop-or-revoke) if needed. This cancels active waits and pending deliveries. The OS may still show an alert already handed to it.

# Mailcatcher verification

## 0.2.0 release rehearsal

On a temporary Apple silicon installation, opening **Update ready** left the selected message in place. The popover and Settings showed the highlights from the signed manifest. The full notes link targeted the verified version. The test rejected a mismatched bundle, then replaced a valid 0.1.0 installation and relaunched 0.2.0. The helper cleared the cached download after launch.

## 0.1.0 development build

Tested on 26 December 2026 with fictional booking messages. The initial tests used temporary data directories and a private relay. The later deployment used system services.

## GitHub Releases updater

- I packaged a local 0.1.1 test release with a temporary signing key and an example repository. The Apple silicon app and four service executables passed checksum verification. The signed manifest and ZIP passed the 0.1.0 helper's offline readiness check. I tested the Mac bundle replacement in a temporary directory. A simulated launch failure restored 0.1.0. No release was published.
- The update tests reject changed files, invalid signatures, incorrect repositories, unstable versions and downgrades. The Swift tests cover automatic checks, manual checks, duplicate requests, opt-out and the restart handoff.
- Service tests used temporary files, simulated service managers and a loopback HTTP server. They covered deferral for an active private run, a restart failure, a wrong version, rollback, schedule removal and preservation of service data. No installed service was changed. This test used a local download and simulated restarts under systemd and launchd.

## Webbuildr notifications

These checks cover local builds after iOS build 2. The live fleet and TestFlight build were unchanged.

- A temporary Webbuildr project named Postbox, a Mailcatcher relay and a workstation exchanged real SMTP captures. Two readers received live events. One switched to Android push while the other stayed live. Webbuildr's simulated Google endpoint accepted the Firebase Installation ID. Both readers could fetch the corresponding messages after the workstation stopped. The feed skipped pairing history and rejected cross-reader requests. Run `make notifications-test WEBBUILDR_DIR=/path/to/webbuildr` with Webbuildr dependencies installed to repeat the check.
- On an Android 14 Pixel Fold emulator, a separate debug install paired with the test relay. Devices reported live delivery. With Harbour selected, a new Design capture produced one generic system alert. Tapping it opened the correct Design email. The test install and temporary services were removed.
- A separate Pixel Fold test build simulated Google registration and transport. The test forwarded Webbuildr's outgoing data to the Android receiver twice while the app was in the background. The notification shade showed one **New email captured** alert without the subject. With Harbour selected, tapping it opened the Orbit booking after the workstation stopped. An earlier run also checked that turning off **New mail** left subsequent mail in the inbox without sending a push. The test installs and servers were removed.
- Both Android builds passed 33 tests and APK signature checks. Lint reported six dependency update suggestions and no errors. The packaged debug build has no Firebase SDK or foreground service. The receiver build used synthetic configuration. A real [Google Play phone test](notifications.md#3-check-delivery) still needs a configured project and matching client build.
- All 26 Swift tests passed with the local listener and relay. They covered notification routing on launch, a sleeping workstation, unavailable Webbuildr configuration, duplicate alerts, expiry and cancellation during registration and long polling. The Mac ZIP passed signature and embedded helper checks. Both the iOS Simulator and unsigned iPhone Release builds compiled.
- The Go race suite, vet and SMTP, CLI and MCP smoke tests passed. Ten concurrent uploads of one capture produced one queued alert. Tests covered registration, token replacement, bounded retries, expiry, saturation, revocation and invalid cursors. The relay integration test uses real Webbuildr HTTP routes and temporary PGlite storage.

There was no iOS simulator available in the local device panel. Apple system banners, signed provisioning and live APNs delivery still need [configuration](notifications.md) and physical device testing.

## iOS build 2

Apple finished processing version 0.1.0 (2) for internal TestFlight testing on 26 December 2026. I verified the archive signature, matching debug symbols and uploaded build number.

On an iPhone 17 simulator running iOS 27.2, the reader tests checked the toolbar position, scrolling short and long HTML messages, and returning to the large subject in Preview, Text and Source. The animated return ran in a temporary app host. Swift Package Manager tests cover manual scrolling. I did not test this build on a physical iPhone.

## Fleet test

A Mac running on Apple silicon and an x86-64 Ubuntu workstation sent mail under the same project. Each had its own listener and private runs. Both uploaded to the relay. After both listeners stopped, the iPhone Simulator client retrieved eight captures, identified each workstation, verified the inline image in the HTML, and checked both versions of the booking email. It updated labels without changing the original source.

On an Android 14 Pixel Fold emulator, I paired a reader, opened synced messages while the listeners were down, compared variants and approved an uploader. Version A passed two of four checks. Version B passed all four. In a separate live run, adding the tag `reviewed` on Android released a waiting `mcatch wait` command on Ubuntu. The command used only that run’s credential.

## Initial build checks

| Target | Result |
| --- | --- |
| Go listener, relay and CLI | `make test smoke` passed, including the race detector, vet, SMTP, CLI checks and all eight MCP tools. Tests cover concurrent runs, upload retries, expiry, device revocation, interrupted pairing and conflicting tag edits. |
| Packaged executables | The smoke test passed with the helper from the extracted Mac ZIP and with the standalone binaries on Apple silicon and x86-64 Ubuntu. The Intel Mac and arm64 Linux binaries were cross-compiled only. |
| Mac app | The release app and embedded helper passed signature verification after extraction. I checked a live six-message inbox, HTML preview and listener shutdown. All eight Swift tests passed, including the listener and relay integration test. |
| iPhone | Seven Swift tests passed in the simulator on a second Mac, including a temporary two-workstation integration test. No interactive iPhone UI or physical phone test ran. The local Mac exposed no iOS simulator through the device panel. |
| TestFlight | Xcode archived version 0.1.0, build 1 for arm64 iOS and uploaded it to App Store Connect for internal testing. I checked the Apple Distribution signature, provisioning profile, TestFlight entitlement, privacy manifest, export setting and matching debug symbols. |
| Android | The debug APK passed signature verification. All 13 JVM tests passed. Lint reported zero errors and five dependency version suggestions. I rechecked scrolling on the emulator after fixing the inbox list. |
| Boot services | I installed the listener on two Apple silicon Macs and one x86-64 Ubuntu host. I confirmed that launchd and systemd enabled the services. All three listeners reconnected after restarting the services, relay and HTTPS tunnel. I did not reboot the machines. |

## Live relay

After the service restarts, the Apple client read a separate SMTP capture from each machine and both variants from a private Ubuntu test run over HTTPS. It verified the inline JPEG, both warnings in A and all four passing checks in B. I revoked the temporary test reader. The relay then confirmed that the iPhone collected its own approval. Each listener reported zero outstanding uploads.

## Review

| Reviewer | First pass | Second pass | Third pass |
| --- | --- | --- | --- |
| Claude Opus 5.6 | Requested fixes for re-pairing, retries, bursts, sync reporting, TLS administration and Mac access to a boot listener. | Verified those fixes and requested retirement of disconnected workstation grants. | Approved the retirement and tag changes. Flagged a race when a grant arrives during cancellation. |

I fixed the remaining cancellation race, added a regression test and reran the Go race suite and vet. A disconnected listener now queues retirement even if approval completes during cancellation. Pending retirements survive a listener restart.

## Limits of this build

- The Mac package is ad hoc signed. Android uses a debug certificate. The [internal TestFlight build](../apple/README.md#internal-testflight-builds) requires an invitation and iOS 17 or later.
- A [trusted relay](fleet.md#storage-and-trust) can read synced mail. Use HTTPS for remote access. The encrypted store retains mail for 24 hours by default. A workstation must complete its upload before it goes offline for another device to see that capture.
- The Apple apps load up to 500 recent captures per service. Android loads 100. Treat analytics as a view of the available history. [Local inspection](inspection.md#what-local-capture-cannot-prove) cannot predict production inbox placement.
- The published iOS build 2 predates [new mail notifications](notifications.md). Both phone platforms need a configured Webbuildr project and a push-enabled build for remote push. The default Android APK schedules periodic background checks that the OS can defer.
- Opening a localhost link remotely requires a reachable HTTPS route you configure for that development server. Mailcatcher keeps the original URL intact.

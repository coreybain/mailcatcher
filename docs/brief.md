# Mailcatcher

Point a development server at a local mail listener. Inspect what it sent on the MacBook or either phone. Let an agent check the same mail while its test runs.

## Inbox

Open one inbox across the fleet. Filter by project, even when the same project runs on several workstations. Keep the source workstation visible on each message so two identical sends are easy to distinguish. Mailcatcher is a working name. [MailCatcher](https://mailcatcher.me/) already names another local SMTP tool.

## Where it runs

| Place | Job |
| --- | --- |
| M1 MacBook | Catch local mail and inspect mail from the whole fleet in a native desktop app. |
| Remote Macs and Linux servers | Start the listener automatically at boot and upload mail over HTTPS to an always-on relay that encrypts it at rest. |
| iPhone and Android | Read captured mail remotely, including recent messages that synced before a workstation went offline. |

Start with one person's fleet. After initial setup, approve each new device on a trusted Mac or phone. A remote workstation needs permission to submit its own mail. It has no reason to read other workstations' mail.

Install and approve the listener once as a system service. It starts on every boot without a user login, an SSH session or a terminal command. It keeps running after logout. If the relay is unreachable at startup, capture mail locally and retry syncing in the background.

To verify startup, reboot a remote workstation and have a development server send a test message before anyone signs in. Confirm the message appears on a paired phone without starting Mailcatcher manually.

## From a message to a test

Open the rendered message first. Let the developer copy test values, open an explicitly mapped development link, compare layouts, and inspect source, headers and attachments. Show the run that produced the message. Offer notifications for tests that need attention.

Agents can use a command line or MCP to start a private run, wait for matching mail and check the result. Register the run before the action that sends mail. A message that arrives before the agent starts waiting still counts. Mail without a run belongs in the project inbox.

## Inspect a message

Show a warning count next to the run result. On the Mac, open the inspector beside the preview. On either phone, open it from the message. Keep reading available even if inspection fails. Each finding should explain the effect, point to the evidence and suggest a fix.

The [inspector mockup](mockups/inspector.html) shows why a booking test can pass with two warnings. Compare the original with simulated fixes and check when the plain-text version disappeared in Analytics. The [inspection guide](inspection.md) covers the checks and how to use them in agent tests.

The first mockups use a light three-column Mac window and platform-specific phone controls. The amber sun on the envelope marks Mailcatcher. The mountain artwork belongs to the sample booking email.

## Tag and compare mail

Tag messages at capture or in the [project inbox](mockups/inspector.html#tags). Choose several tags to find messages that match all of them. Keep the original email unchanged. A tag never gives an agent access to another run.

In [Compare A/B](mockups/inspector.html#compare), show two captured versions from the same experiment and test run. Compare the content, size and warnings, then apply the same assertions to each version. See the [tagging guide](tags.md) for CLI and MCP behaviour.

## A test for the design

A checkout test sends two identical receipts, one on the MacBook and one on a remote Linux box. The phone is in flight mode. The Linux box syncs its receipt and then goes to sleep.

When the phone reconnects, both receipts should appear under the same project. The developer should be able to tell which came from Linux, open it and see when that machine last synced. If the box slept before it uploaded the receipt, the inbox should make it clear that mail may be missing.

Run the test again with two agents and the same recipient. Only the designated agent should see each run's receipt. If a message has no reliable run identifier, leave it in the developer's inbox without giving either agent a match.

See the [glossary](../GLOSSARY.md) and [remote access notes](remote-access.md).

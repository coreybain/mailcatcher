# Run Mailcatcher at boot

Install once as an administrator on macOS or Linux with systemd. Preview the exact service definition without changing the host, then install it and check the manager's status.

```sh
./mcatch service install --name 'Linux 01' --dry-run
sudo ./mcatch service install --name 'Linux 01'
./mcatch service status
```

The installer copies the current binary into a system directory, enables automatic startup and starts the listener. The operating system must finish booting, including any disk unlock. The listener needs no user session or relay connection. Point the local development server at SMTP `127.0.0.1:1025`. The local API uses `http://127.0.0.1:1080`.

## Pair a listener

Use the data directory printed by `service status`. These Linux commands start pairing and check the listener's sync state.

```sh
sudo ./mcatch pair --data-dir /var/lib/mcatch-listener --url https://relay.example.test
sudo ./mcatch status --data-dir /var/lib/mcatch-listener
```

Compare the code and approve the uploader on a trusted device. Pairing is optional. To check boot capture, have a development server send a test message before anyone signs in after a reboot. Check the paired inbox once the workstation can reach the relay.

## Run a relay

```sh
sudo ./mcatch service install --mode relay --name 'Fleet relay'
./mcatch service status --mode relay
```

The relay listens on `127.0.0.1:1081` and has no SMTP port. To reach it remotely, put an HTTPS reverse proxy on the same host. Check its local API with `sudo ./mcatch status --relay --data-dir DIR`. Keep the relay's `owner.token` private. See [pairing with a relay](api.md#pairing-with-a-relay).

## Update a service

Automatic updates start **off**. The installed executable determines the GitHub Releases repository, verification key, architecture and current version. A different copy of `mcatch` on your shell path delegates checks and updates to that installed executable. A development build without a pinned repository and key can still run at boot. To start receiving signed updates, install a release-enabled build once with the same service name and mode.

Check manually, preview the update procedure or apply the latest signed release to the listener.

```sh
./mcatch service check
./mcatch service update --dry-run
sudo ./mcatch service update
```

The check reads signed release metadata without installing anything. A dry run only prints the plan. A real update verifies the downloaded executable and its version before replacing the installed copy. An equal or older release leaves the service running uninterrupted.

Add `--auto-update` when installing, or turn scheduling on and off later. Manage a relay independently by adding `--mode relay` to each command.

```sh
sudo ./mcatch service install --name 'Linux 01' --auto-update
sudo ./mcatch service enable-updates --mode relay
./mcatch service status --mode relay
sudo ./mcatch service disable-updates --mode relay
```

| Platform | Update job | Schedule |
| --- | --- | --- |
| Linux | `mcatch-listener-update.timer` or `mcatch-relay-update.timer` | Five minutes after boot and every six hours, with up to ten minutes of random delay |
| macOS | `dev.mcatch.listener.update` or `dev.mcatch.relay.update` | When launchd loads the job, including at boot, and every six hours |

The update job runs as root. The listener and relay keep their existing service accounts, startup settings, mail and pairing state. Disabling updates removes only the schedule. If GitHub is unreachable or verification fails, the job leaves the executable in place and tries again at the next scheduled check.

Immediately before replacement, the updater checks the running service's mode and version through its authenticated loopback API. A listener also reports its active private runs. **An active run defers the update.** Retry manually when the run ends, or wait for the next scheduled check. If the updater cannot verify the service or its run count, it leaves the executable in place.

An upgrade briefly restarts the selected service. The idle check is a snapshot. A run starting after the check or an ordinary SMTP connection can still be interrupted. The updater checks the new process's mode and version twice. If the restart fails or the service does not become healthy within 25 seconds, the updater restores the previous executable, restarts it and checks it again. Rollback covers the executable only. If recovery fails, the command reports the error and preserves the previous executable for manual recovery.

## Manage a listener from another device

Management starts **off**. Turn it on to let every reader paired with your relay update this listener, run diagnostics and change how long it keeps mail.

```sh
./mcatch service enable-management --dry-run
sudo ./mcatch service enable-management
./mcatch service status
sudo ./mcatch service disable-management
```

The listener itself has no administrator rights. It can only leave a small request in its data directory. A separate root job, `dev.mcatch.listener.manage` on macOS or `mcatch-listener-manage.path` on Linux, reads that request and runs the same signed update as `mcatch service update`. A request cannot name a version, address or file. The job installs only a newer release, signed with the key built into the installed listener.

Before the restart, the job waits for active private runs, as a manual update does. If the new version does not answer, it restores the previous one. Its progress goes into a status file beside the executable.

A shorter time takes effect at once and survives a restart. It can be from 1 hour up to the listener's configured time. The listener refuses if that would delete mail the relay doesn't have yet. When there is enough to gain, it also shrinks its database file. New mail waits while that runs.

Installing or updating the service keeps your choice. Uninstalling removes the job. Management needs a paired listener and is not available on a relay.

## Files and removal

| Platform | Service | Private data directory |
| --- | --- | --- |
| Linux | `mcatch-listener.service` | `/var/lib/mcatch-listener` |
| Linux | `mcatch-relay.service` | `/var/lib/mcatch-relay` |
| macOS | `dev.mcatch.listener` | `/private/var/db/mcatch-listener` |
| macOS | `dev.mcatch.relay` | `/private/var/db/mcatch-relay` |

Linux uses [systemd dynamic users and state directories](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html#DynamicUser=). The units live in `/etc/systemd/system` and the binaries in `/opt/mcatch`. macOS uses [system launch daemons](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html) in `/Library/LaunchDaemons` and binaries in `/Library/PrivilegedHelperTools`. The installer creates a hidden, non-login account and group for each installed mode, `_mcatchlistener` or `_mcatchrelay`. Both platforms use mode `0700` for the data directory and a `0077` file creation mask.

Run `sudo ./mcatch service uninstall` for the listener or add `--mode relay` for the relay. This removes the update schedule and the management job, stops the selected service and removes its definition and executable. Mail, keys, pairing state and macOS service accounts remain for a later reinstall. All service commands accept `--dry-run`.

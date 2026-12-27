# Updates from GitHub Releases

A single stable release can update the Apple silicon Mac app and the Mac and Linux services. iPhone and Android keep their existing distribution channels. No build command in this repository creates a tag, uploads files or publishes a release.

## What users see

- On Mac, Mailcatcher checks at launch and about every six hours. Once the download passes verification, click **Update ready** in the sidebar to see the version and highlights. **Full notes** opens the GitHub release for that version. Close the popover to keep reading or choose **Restart & Update**. **Mailcatcher → What’s New in Mailcatcher…** opens the highlights for your installed version. **Settings → Updates** shows both the installed and pending versions, with a separate **Full notes** link for each. You can also check manually or turn off automatic downloads. Turning off the switch leaves a previously verified update available.
- A listener or relay checks on a schedule only after an administrator opts it in. It restarts if the signed release is newer and the current service passes its checks. A listener defers if it sees an active private run. A restart can still interrupt ordinary SMTP connections or a run started just after the check. See [service commands and timing](service.md#update-a-service).
- A development build without a release source never contacts GitHub. To enroll an existing installation, install one build that contains the repository and verification key. No changes to pairing or inbox storage are required.

## Build a Mac app that follows the public releases

The [GitHub downloads](https://github.com/coreybain/mailcatcher/releases/latest) already include the repository and verification key. A local build can follow the same releases using only the [public key](release.pub). From a checkout of the release tag, run the following commands.

```sh
make mac-updating
mkdir -p ~/Applications
ditto -x -k dist/Mailcatcher-macOS-arm64.zip ~/Applications/
```

Use an empty destination for the first install. Keep the name `Mailcatcher.app`. The `mac-updating` target uses the public Mailcatcher repository and the checked-in verification key. For a development copy with update checks disabled, run `make mac` without update settings.

## Write release notes

Before packaging, write the GitHub release body in `docs/releases/vX.Y.Z.md`. The packager reads only the file matching the tag. The [v0.2.0 release notes](releases/v0.2.0.md) show the format.

```markdown
## Highlights

- **Mail alerts** Open the right email from a notification. <!-- bell -->

## Details

Longer explanations and links go here.
```

Use one to three single-line bullets under `## Highlights`. Give each a unique bold title of up to 40 characters and a plain-text description of up to 110. The optional comment names an SF Symbol. Mailcatcher uses a sparkle if the symbol is missing or unavailable. Start another heading before the rest of the notes.

The packager signs the highlights with the download metadata. After a restart, Mailcatcher keeps the signed notes for the installed version and removes the ZIP. A manual install gets the same notes when it checks GitHub while that version is the latest. If the cache is empty, **Full notes** still opens the matching tag. If the file is absent, the popover still shows the version, GitHub link and restart button. A malformed highlights section stops packaging so you can fix the draft.

## Package a release

Use an Apple silicon Mac with Xcode, Go and the normal [Mac build dependencies](../apple/README.md#build). Choose a GitHub repository with publicly readable release assets. It can be a separate downloads repository if the source is private. The client uses anonymous HTTPS requests and carries no GitHub token.

Generate a signing key once on the release machine. Use a private path outside the project. Keep a protected backup and never upload the key.

```sh
export RELEASE_KEY="$HOME/.config/mailcatcher/release.pem"
make release-key
```

The command creates an Ed25519 key in PKCS#8 PEM format with mode `0600`. It prints the public verification key and refuses to replace an existing file. Use the same signing key for subsequent releases. Changing the repository or verification key requires a new trusted installation.

From a checkout at a stable tag such as `v0.2.0`, set the repository and build the files locally.

```sh
export RELEASE_REPO="OWNER/REPOSITORY"
make release
```

For a local build without a tag, use `make release RELEASE_TAG=v0.2.0`. The version must be three decimal numbers with a leading `v` and no prerelease suffix. The packager refuses to overwrite an existing output directory. It produces seven files in `dist/releases/v0.2.0/` for this example.

| File | Purpose |
| --- | --- |
| `Mailcatcher-macOS-arm64.zip` | Mac app and embedded listener |
| `mcatch-darwin-arm64`, `mcatch-darwin-amd64` | Apple silicon and Intel Mac services |
| `mcatch-linux-arm64`, `mcatch-linux-amd64` | ARM64 and x86-64 Linux services |
| `mailcatcher-update.json` | Signed repository, version, optional highlights, asset names, sizes and SHA-256 digests |
| `SHA256SUMS` | Checksums for manual inspection |

The release key authenticates updates. Use `make release` for local rehearsals. Its ad hoc Mac signature is unsuitable for public downloads. For distribution, use the notarized workflow below instead of creating a local rehearsal with the same tag.

## Notarize the Mac download

First build the release tag with the correct repository and public verification key. The signing Mac can be a different machine. Transfer only the ZIP and signing script to it. The Developer ID private key stays in that Mac's keychain.

```sh
make mac UPDATE_REPO="$RELEASE_REPO" UPDATE_PUBLIC_KEY="$(cat docs/release.pub)"
```

Configure a [notarytool keychain profile](https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool) on the signing Mac. Set `DEVELOPER_ID` to the full Developer ID Application certificate name and `NOTARY_PROFILE` to the saved profile name. The next command signs the helper and app, submits the ZIP to Apple, waits for acceptance and attaches the ticket.

```sh
apple/notarize.sh dist/Mailcatcher-macOS-arm64.zip Mailcatcher-notarized.zip
```

Return the completed ZIP to the release machine. Set `DEVELOPER_TEAM` to the ten-character team ID. With `RELEASE_REPO` and `RELEASE_KEY` set, run the following command at the same tag.

```sh
make release-notarized NOTARIZED_MAC_ZIP="$PWD/Mailcatcher-notarized.zip"
```

This also works with a ZIP of a Developer ID app exported after notarization in Xcode. The packager checks the archive layout, app identity, team, helper signature, version, stapled ticket and Gatekeeper assessment before signing the manifest. Keep the ZIP unchanged after packaging. The standalone Mac service binaries are separate from the notarized app.

## Publish a release

When ready to distribute, copy the Markdown file into the GitHub release description and attach all seven files unchanged. Publish the complete release as **Latest**. Editing the description later changes what **Full notes** opens. The signed highlights stay with the original download. A Git tag alone does not start an update. Avoid reusing a version for changed files.

The updater reads `https://github.com/OWNER/REPOSITORY/releases/latest/download/mailcatcher-update.json` using [GitHub's latest-release link](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases). It verifies the signature against the compiled public key, checks the repository and compares numeric versions. It then downloads only its asset from the exact `releases/download/vX.Y.Z/` path and checks its size and hash. A bad signature, incomplete download, wrong repository or older version cannot replace an installation.

Install the first configured Mac app in a writable location owned by your account, such as `~/Applications/Mailcatcher.app`. Keep that name. For a headless machine, use the corresponding signed release binary and the existing service name and mode.

```sh
sudo ./mcatch service install --name 'Linux 01' --auto-update
./mcatch service status
```

For a relay, add `--mode relay` to both commands. On an already configured service, use `sudo ./mcatch service enable-updates` or `sudo ./mcatch service disable-updates`.

## Recovery

The Mac helper rechecks the selected download, bundle identity, version and code signatures, then swaps the bundles on the same filesystem. It keeps the previous copy until the old app quits and Launch Services accepts the request to reopen. It restores the previous copy if the app takes over 30 seconds to quit or the launch request fails. A later app crash falls outside that check.

The service updater keeps the prior executable until two authenticated local checks report the expected version and role. It restores and restarts the previous binary if startup or verification fails. Neither updater rolls back stored data. Keep storage changes compatible with the previous release.

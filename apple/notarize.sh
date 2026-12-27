#!/bin/bash
# Run on the signing Mac. Never modify the original build or the signed release.
set -euo pipefail
: "${DEVELOPER_ID:?Set DEVELOPER_ID to a Developer ID Application certificate name}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile}"
if [[ $# != 2 || ! -f "$1" || -e "$2" ]]; then
    echo 'Usage: apple/notarize.sh input.zip new-output.zip' >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ditto -x -k "$1" "$work/input"
app="$work/input/Mailcatcher.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.spiritdevs.Mailcatcher
codesign --verify --deep --strict "$app"
codesign --force --sign "$DEVELOPER_ID" --options runtime --timestamp \
    --identifier com.spiritdevs.Mailcatcher.mcatch "$app/Contents/Helpers/mcatch"
codesign --force --sign "$DEVELOPER_ID" --options runtime --timestamp "$app"
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent "$app" "$work/submit.zip"
xcrun notarytool submit "$work/submit.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$app"
ditto -c -k --keepParent "$app" "$work/final.zip"
ditto -x -k "$work/final.zip" "$work/check"
verified="$work/check/Mailcatcher.app"
codesign --verify --deep --strict "$verified"
xcrun stapler validate "$verified"
spctl --assess --type execute --verbose=4 "$verified"
mv "$work/final.zip" "$2"

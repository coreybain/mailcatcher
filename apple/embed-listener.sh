#!/bin/sh
set -eu
[ "$PLATFORM_NAME" = macosx ] || exit 0
source="${MCATCH_BINARY:-$SRCROOT/../build/mcatch}"
target="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/mcatch"
if [ ! -x "$source" ]; then
    rm -f "$target"
    if [ "$CONFIGURATION" = Release ]; then
        echo 'error: Build build/mcatch first or set MCATCH_BINARY to the native macOS executable.'
        exit 1
    fi
    echo 'warning: No listener executable in build/mcatch. Start it separately or rebuild after compiling the listener.'
    exit 0
fi
mkdir -p "$(dirname "$target")"
/usr/bin/install -m 755 "$source" "$target"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime --timestamp=none "$target"
fi

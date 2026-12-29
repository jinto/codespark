#!/bin/bash
# Xcode build phase: puts "CodeSpark Sessions.app" inside the app and signs it.
#
# A bundle of its own because macOS asks for permissions in the name of the process
# responsible for a shell, and for a held shell that is the holder (holder.c). It
# carries its own terminfo and shell integration: the copy the app makes has to go
# on working after an update has replaced the app.
set -euo pipefail
cd "$(dirname "$0")"
GHOSTTY=../../../vendor/ghostty
SHARE="$GHOSTTY/zig-out/share"
for needed in "$GHOSTTY/zig-out/lib/libghostty-vt.a" "$SHARE/terminfo/78/xterm-ghostty" "$SHARE/ghostty/shell-integration/zsh"; do
  [ -e "$needed" ] || { echo "error: $needed missing — run scripts/build-ghostty.sh"; exit 1; }
done

APP="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/CodeSpark Sessions.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/ghostty"
xcrun clang -std=c17 -Wall -Wextra -Werror -O2 -arch arm64 -mmacosx-version-min="$MACOSX_DEPLOYMENT_TARGET" \
  -I"$GHOSTTY/include" -o "$APP/Contents/MacOS/codespark-sessions" state.c holder.c remote.c "$GHOSTTY/zig-out/lib/libghostty-vt.a"
cp -R "$SHARE/terminfo" "$APP/Contents/Resources/"
cp -R "$SHARE/ghostty/shell-integration" "$APP/Contents/Resources/ghostty/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>$PRODUCT_BUNDLE_IDENTIFIER.sessions</string>
	<key>CFBundleName</key><string>CodeSpark Sessions</string>
	<key>CFBundleExecutable</key><string>codespark-sessions</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$MARKETING_VERSION</string>
	<key>CFBundleVersion</key><string>$CURRENT_PROJECT_VERSION</string>
	<key>LSMinimumSystemVersion</key><string>$MACOSX_DEPLOYMENT_TARGET</string>
	<key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
# For servers that run Linux; one that is a Mac gets the bundle above.
./linux.sh
LINUX="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/linux"
rm -rf "$LINUX"
mkdir -p "$LINUX"
cp "$GHOSTTY"/zig-out-linux/codespark-sessions-{x86_64,aarch64}.tar.gz "$LINUX/"

# Inside out: the app is signed after its build phases and seals this in.
# shellcheck disable=SC2086
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" ${OTHER_CODE_SIGN_FLAGS:-} "$APP"

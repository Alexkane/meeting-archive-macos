#!/bin/bash
# Build "Meeting Archive.app" into build/.
#
#   scripts/build-app.sh                         ad-hoc signed, for this Mac
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh
#
# The bundle is assembled by hand because the project is a SwiftPM package
# (see Package.swift). Layout, per MACOS_APP.md §4 and §6.3:
#
#   Contents/MacOS/MeetingArchive            the menu-bar app
#   Contents/Helpers/meeting-archive-mcp     the MCP server Claude launches
#
# Distribution (MACOS_APP.md §9) needs a Developer ID signature and
# notarization; this script signs with whatever identity it is given and does
# not notarize. An ad-hoc build runs fine locally but macOS treats every
# rebuild as a different app, so it asks again for Keychain access.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
IDENTITY="${SIGN_IDENTITY:--}"
APP="build/Meeting Archive.app"

swift build -c "$CONFIG" --product MeetingArchive
swift build -c "$CONFIG" --product meeting-archive-mcp
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN/MeetingArchive" "$APP/Contents/MacOS/"
cp "$BIN/meeting-archive-mcp" "$APP/Contents/Helpers/"

# One source for the version: AppInfo.version, which the helper also reports.
VERSION="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/ArchiveCore/AppEnvironment.swift)"
[ -n "$VERSION" ] || { echo "couldn't read AppInfo.version" >&2; exit 1; }
sed "s/__VERSION__/$VERSION/g" Resources/Info.plist > "$APP/Contents/Info.plist"

if [ ! -f build/AppIcon.icns ] || [ scripts/make-icon.swift -nt build/AppIcon.icns ]; then
    swift scripts/make-icon.swift build/AppIcon.iconset
    iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/"

# Inside out: the helper first, then the bundle that contains it. Hardened
# runtime on both, which notarization requires.
codesign --force --options runtime --sign "$IDENTITY" "$APP/Contents/Helpers/meeting-archive-mcp"
codesign --force --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

echo "built $APP ($VERSION, signed: $([ "$IDENTITY" = "-" ] && echo ad-hoc || echo "$IDENTITY"))"

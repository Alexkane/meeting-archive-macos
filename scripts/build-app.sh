#!/bin/bash
# Build "Meeting Archive.app" into build/.
#
#   scripts/build-app.sh                         ad-hoc signed, for this Mac
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh
#   ARCHS="arm64 x86_64" scripts/build-app.sh    universal (Apple silicon and Intel)
#   DISTRIBUTION=1 scripts/build-app.sh          as shipped: no test-only allowances
#   STORE=1 scripts/build-app.sh                 the Mac App Store build: sandboxed
#                                                (Resources/AppStore/), with
#                                                PROFILE=<.provisionprofile> embedded
#
# scripts/release.sh sets all three and goes on to notarize and package.
#
# The bundle is assembled by hand because the project is a SwiftPM package
# (see Package.swift). Layout, per MACOS_APP.md §4 and §6.3:
#
#   Contents/MacOS/MeetingArchive            the menu-bar app
#   Contents/Helpers/meeting-archive-mcp     the MCP server Claude launches
#
# Distribution (MACOS_APP.md §9) needs a Developer ID signature and
# notarization; this script signs with whatever identity it is given and does
# not notarize (scripts/release.sh does). An ad-hoc build runs fine locally but macOS treats every
# rebuild as a different app, so it asks again for Keychain access.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
IDENTITY="${SIGN_IDENTITY:--}"
APP="build/Meeting Archive.app"

# Empty means "this Mac's architecture". The odd expansion below is for the
# bash 3.2 that macOS ships, where an empty array under `set -u` is an error.
ARCH_FLAGS=()
for arch in ${ARCHS:-}; do ARCH_FLAGS+=(--arch "$arch"); done

swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product MeetingArchive
swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product meeting-archive-mcp
BIN="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN/MeetingArchive" "$APP/Contents/MacOS/"
cp "$BIN/meeting-archive-mcp" "$APP/Contents/Helpers/"

# One source for the version: AppInfo.version, which the helper also reports.
VERSION="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/ArchiveCore/AppEnvironment.swift)"
[ -n "$VERSION" ] || { echo "couldn't read AppInfo.version" >&2; exit 1; }
# BUILD is the build number, which the App Store requires to grow with every
# upload of the same version. The commit count grows with every commit.
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
sed -e "s/<string>__VERSION__<\/string>\(.*\)$/<string>$VERSION<\/string>\1/" Resources/Info.plist > "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
# The plist lets the app speak plain HTTP to this Mac, for the stand-in Granola
# that tests use. A shipped build has no use for that, and an app that promises
# to talk only to Granola over HTTPS shouldn't carry an exception saying otherwise.
if [ "${DISTRIBUTION:-0}" = 1 ]; then
    /usr/libexec/PlistBuddy -c "Delete :NSAppTransportSecurity" "$APP/Contents/Info.plist"
fi

if [ ! -f build/AppIcon.icns ] || [ scripts/make-icon.swift -nt build/AppIcon.icns ]; then
    swift scripts/make-icon.swift build/AppIcon.iconset
    iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/"

# Inside out: the helper first, then the bundle that contains it. Hardened
# runtime on both, which notarization requires.
# A secure timestamp with a real identity: notarization refuses a signature
# without one. Not with ad-hoc, where there is nothing for Apple to vouch for
# (and the build would need the network).
TIMESTAMP=()
[ "$IDENTITY" = "-" ] || TIMESTAMP=(--timestamp)
HELPER_FLAGS=() APP_FLAGS=()
if [ "${STORE:-0}" = 1 ]; then
    # The sandbox needs a real signature: macOS ties the shared App Group
    # folder to the team in it, and an ad-hoc build has no team.
    [ "$IDENTITY" != "-" ] || { echo "STORE=1 needs SIGN_IDENTITY (an Apple Distribution or Apple Development certificate)" >&2; exit 1; }
    # The helper's own identifier names its sandbox container. Without it the
    # container would be called after the file, meeting-archive-mcp.
    HELPER_FLAGS=(--identifier "com.kanetechgroup.MeetingArchive.mcp" --entitlements Resources/AppStore/Helper.entitlements)
    APP_FLAGS=(--entitlements Resources/AppStore/MeetingArchive.entitlements)
    if [ -n "${PROFILE:-}" ]; then
        # The App Store's provisioning profile says which team and app this is.
        # Its entitlements must then be in the signature too, or upload refuses
        # the app: the application identifier and the team.
        # -X: without extended attributes. A profile downloaded with a browser
        # carries com.apple.quarantine (see the xattr line before signing).
        cp -X "$PROFILE" "$APP/Contents/embedded.provisionprofile"
        ENT="build/MeetingArchive.store.entitlements"
        cp Resources/AppStore/MeetingArchive.entitlements "$ENT"
        /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string 5H57QN2QSF.com.kanetechgroup.MeetingArchive" "$ENT"
        /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string 5H57QN2QSF" "$ENT"
        # iCloud, for backups in the app's own iCloud Drive folder with no
        # Open panel (ArchiveCore/BackupPlaces.swift). Only with the profile:
        # these entitlements are ones only a provisioning profile can grant,
        # so a development build without one leaves them out and simply
        # finds no iCloud folder.
        ICLOUD="iCloud.com.kanetechgroup.MeetingArchive"
        /usr/libexec/PlistBuddy -c "Add :com.apple.developer.icloud-container-identifiers array" \
            -c "Add :com.apple.developer.icloud-container-identifiers:0 string $ICLOUD" \
            -c "Add :com.apple.developer.ubiquity-container-identifiers array" \
            -c "Add :com.apple.developer.ubiquity-container-identifiers:0 string $ICLOUD" \
            -c "Add :com.apple.developer.icloud-services array" \
            -c "Add :com.apple.developer.icloud-services:0 string CloudDocuments" \
            -c "Add :com.apple.developer.icloud-container-environment string Production" "$ENT"
        # Shows the container's Documents folder in iCloud Drive, as "Meeting Archive".
        /usr/libexec/PlistBuddy -c "Add :NSUbiquitousContainers dict" \
            -c "Add :NSUbiquitousContainers:$ICLOUD dict" \
            -c "Add :NSUbiquitousContainers:$ICLOUD:NSUbiquitousContainerIsDocumentScopePublic bool true" \
            -c "Add :NSUbiquitousContainers:$ICLOUD:NSUbiquitousContainerName string Meeting Archive" \
            -c "Add :NSUbiquitousContainers:$ICLOUD:NSUbiquitousContainerSupportedFolderLevels string Any" \
            "$APP/Contents/Info.plist"
        APP_FLAGS=(--entitlements "$ENT")
    fi
fi
# No extended attributes anywhere in the bundle, cleared here, after the last
# file is copied in and just before signing. A file copied from Downloads (the
# provisioning profile, in practice) carries com.apple.quarantine, and the App
# Store refuses the whole upload over it after accepting it (ITMS-91109, build
# 11). Cleared earlier in this script, as it first was, the profile copied in
# afterwards kept its tag; build 13 got through only because that profile
# had been cleared by hand.
xattr -cr "$APP"
codesign --force --options runtime ${TIMESTAMP[@]+"${TIMESTAMP[@]}"} ${HELPER_FLAGS[@]+"${HELPER_FLAGS[@]}"} --sign "$IDENTITY" "$APP/Contents/Helpers/meeting-archive-mcp"
codesign --force --options runtime ${TIMESTAMP[@]+"${TIMESTAMP[@]}"} ${APP_FLAGS[@]+"${APP_FLAGS[@]}"} --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

echo "built $APP ($VERSION build $BUILD$([ "${STORE:-0}" = 1 ] && echo ", App Store"), signed: $([ "$IDENTITY" = "-" ] && echo ad-hoc || echo "$IDENTITY"))"

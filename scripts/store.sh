#!/bin/bash
# Build the Mac App Store package: build/MeetingArchive-<version>.pkg, holding a
# universal, sandboxed "Meeting Archive.app" signed for the App Store.
#
#   scripts/store.sh               build, sign and check the package
#   UPLOAD=1 scripts/store.sh      ...and upload it to App Store Connect
#   DRY_RUN=1 scripts/store.sh     signed with the Apple Development certificate
#                                  instead, no profile, no package: a sandboxed
#                                  build that runs on this Mac (make store-drill)
#
# What it needs is in docs/APP_STORE.md: an Apple Distribution certificate, a
# Mac Installer Distribution certificate, and the app's Mac App Store
# provisioning profile at build/MeetingArchive_AppStore.provisionprofile (or
# PROFILE=...). Uploading uses the App Store Connect API key notarization
# already uses: ASC_KEY_ID and ASC_ISSUER_ID name it, and altool finds the
# key file in ~/.appstoreconnect/private_keys by itself. This script never
# reads the key.
#
# Like release.sh it refuses rather than guesses, and each refusal says what
# to do.
set -euo pipefail
cd "$(dirname "$0")/.."

DRY_RUN="${DRY_RUN:-0}"
UPLOAD="${UPLOAD:-0}"
APP="build/Meeting Archive.app"
APP_ID="5H57QN2QSF.com.kanetechgroup.MeetingArchive"
PROFILE="${PROFILE:-build/MeetingArchive_AppStore.provisionprofile}"
VERSION="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/ArchiveCore/AppEnvironment.swift)"
PKG="build/MeetingArchive-$VERSION.pkg"

say() { printf '\n== %s\n' "$*"; }
# Tag the commit a shipped build was made from: v<version>+<build>, semantic
# versioning's notation for build metadata (v1.0.0+13). Every build that
# reaches Apple gets one, refused or not, so any build in App Store Connect
# or a customer's hands can be traced to its source. Annotated, with what
# happened to it; pushed, so the tag outlives this Mac.
tag_build() {
    local tag="v$VERSION+$1" what="$2"
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
        echo "tag $tag already exists"
        return 0
    fi
    git tag -a "$tag" -m "Meeting Archive $VERSION build $1: $what" \
        && git push -q origin "refs/tags/$tag" \
        && echo "tagged $(git rev-parse --short HEAD) as $tag" \
        || echo "store.sh: couldn't tag or push $tag; tag it by hand: git tag -a '$tag' && git push origin '$tag'" >&2
}

refuse() { printf '\nstore.sh: %s\n' "$*" >&2; exit 1; }
# The SHA-1 of the first valid identity whose name starts with $1. By hash,
# not name: during a renewal two certificates share a name, and codesign
# refuses a name that is ambiguous. `|| true` so that "none found" reaches
# the refusal below instead of ending the script under set -e.
identity() { security find-identity -v ${2:-} 2>/dev/null | grep "\"$1" | head -1 | sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) .*/\1/p' || true; }

say "Meeting Archive $VERSION for the Mac App Store$([ "$DRY_RUN" = 1 ] && echo ' (dry run)')"

if [ "$DRY_RUN" = 1 ]; then
    SIGN="$(identity "Apple Development: " "-p codesigning")"
    [ -n "$SIGN" ] || refuse "no Apple Development certificate on this Mac (Xcode → Settings → Accounts → Manage Certificates → +)."
    STORE=1 SIGN_IDENTITY="$SIGN" scripts/build-app.sh | tail -1
    echo "A sandboxed build for this Mac only: not for upload."
    exit 0
fi

[ -z "$(git status --porcelain)" ] || refuse "there are uncommitted changes. An upload is built from a commit, so it can be built again."
SIGN="$(identity "Apple Distribution: " "-p codesigning")"
[ -n "$SIGN" ] || refuse "no Apple Distribution certificate on this Mac. docs/APP_STORE.md, step 1."
# An installer certificate is not a code-signing one, so it isn't in the -p
# codesigning list. Apple has called it both of these.
INSTALLER="$(identity "3rd Party Mac Developer Installer: ")"
[ -n "$INSTALLER" ] || INSTALLER="$(identity "Mac Installer Distribution: ")"
[ -n "$INSTALLER" ] || refuse "no Mac Installer Distribution certificate on this Mac. docs/APP_STORE.md, step 1."
[ -f "$PROFILE" ] || refuse "no provisioning profile at $PROFILE. docs/APP_STORE.md, step 3."

# The profile must be the App Store one for this app, and current. A
# Developer ID or development profile signs fine and is refused on upload.
DECODED="$(mktemp)"
trap 'rm -f "$DECODED"' EXIT
security cms -D -i "$PROFILE" > "$DECODED" 2>/dev/null || refuse "$PROFILE isn't a provisioning profile."
[ "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$DECODED" 2>/dev/null)" = "$APP_ID" ] \
    || refuse "$PROFILE is for another app. It must be for com.kanetechgroup.MeetingArchive."
if /usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$DECODED" >/dev/null 2>&1; then
    refuse "$PROFILE is a development profile (it lists devices). Download the Mac App Store one."
fi
EXPIRES="$(/usr/libexec/PlistBuddy -c 'Print :ExpirationDate' "$DECODED")"
[ "$(date -j -f '%a %b %d %T %Z %Y' "$EXPIRES" +%s 2>/dev/null || echo 0)" -gt "$(date +%s)" ] \
    || refuse "$PROFILE expired ($EXPIRES). Download it again."

if [ "${SKIP_TESTS:-0}" != 1 ]; then
    say "tests"
    swift test 2>&1 | grep -E "✘|error:|Test run with" || true
    swift test >/dev/null 2>&1 || refuse "the tests fail. Fix them first: an upload is reviewed and sold as it is."
fi

say "universal, sandboxed build"
ARCHS="arm64 x86_64" DISTRIBUTION=1 STORE=1 SIGN_IDENTITY="$SIGN" PROFILE="$PROFILE" scripts/build-app.sh | tail -1
codesign --verify --deep --strict "$APP"
for binary in "$APP/Contents/MacOS/MeetingArchive" "$APP/Contents/Helpers/meeting-archive-mcp"; do
    codesign -d --entitlements - "$binary" 2>/dev/null | grep -q "com.apple.security.app-sandbox" \
        || refuse "$binary isn't sandboxed. The App Store refuses any executable that isn't."
    lipo -archs "$binary" | grep -q x86_64 && lipo -archs "$binary" | grep -q arm64 \
        || refuse "$binary isn't universal."
done
/usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity" "$APP/Contents/Info.plist" >/dev/null 2>&1 \
    && refuse "the build still allows plain HTTP; DISTRIBUTION=1 should have removed that."

# The check App Store Connect makes after upload, made before it: error 91109.
if xattr -rl "$APP" 2>/dev/null | grep -q "com.apple.quarantine"; then
    refuse "a file in the app carries the quarantine attribute; build-app.sh should have cleared it."
fi

say "installer package"
rm -f "$PKG"
productbuild --component "$APP" /Applications --sign "$INSTALLER" "$PKG" >/dev/null
pkgutil --check-signature "$PKG" | sed -n '1,3p'

if [ "$UPLOAD" = 1 ]; then
    [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] || refuse "set ASC_KEY_ID and ASC_ISSUER_ID (the key notarization uses; docs/APP_STORE.md, step 5)."
    say "checking with App Store Connect"
    xcrun altool --validate-app -f "$PKG" -t macos --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
    say "uploading"
    xcrun altool --upload-app -f "$PKG" -t macos --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
    tag_build "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" \
        "uploaded to App Store Connect $(date -u +%Y-%m-%dT%H:%MZ)"
    echo "Uploaded. It appears in App Store Connect → TestFlight → macOS once Apple has processed it (usually 10–30 minutes)."
else
    echo "Built $PKG. UPLOAD=1 sends it to App Store Connect."
fi

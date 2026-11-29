#!/bin/bash
# Build the file that goes on the website: a DMG holding a universal,
# Developer ID signed, notarized and stapled "Meeting Archive.app".
#
#   scripts/release.sh             the real thing (docs/RELEASE.md lists what it needs)
#   DRY_RUN=1 scripts/release.sh   everything Apple isn't needed for: universal build,
#                                  ad-hoc signature, DMG. Proves the script, ships nothing.
#
# It refuses to make a real release from anything it shouldn't: uncommitted
# code, failing tests, the development licence key, or a Mac with no Developer
# ID certificate. Each refusal says what to do about it.
set -euo pipefail
cd "$(dirname "$0")/.."

DRY_RUN="${DRY_RUN:-0}"
NOTARY_PROFILE="${NOTARY_PROFILE:-meeting-archive-key}"
# The licence key every checkout started with. Its private half has sat in a
# working folder, so nothing sold may be signed against it.
DEVELOPMENT_KEY="PRnJ62MjIPditg3RModiN6JXpbmvrIrg9w5ZdUZYeKA="
APP="build/Meeting Archive.app"
VERSION="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/ArchiveCore/AppEnvironment.swift)"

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
        || echo "release.sh: couldn't tag or push $tag; tag it by hand: git tag -a '$tag' && git push origin '$tag'" >&2
}

refuse() {
    printf '\nrelease.sh: %s\n' "$*" >&2
    [ "$DRY_RUN" = 1 ] && { echo "            (dry run: carrying on)" >&2; return 0; }
    exit 1
}

say "Meeting Archive $VERSION$([ "$DRY_RUN" = 1 ] && echo ' (dry run)')"

# --- what a release must be made from --------------------------------------
[ -z "$(git status --porcelain)" ] || refuse "there are uncommitted changes. A release is built from a commit, so it can be built again."

if grep -q "static let publicKey = \"$DEVELOPMENT_KEY\"" Sources/ArchiveCore/License.swift; then
    refuse "the app still has the development licence key. Run 'swift run license-tool keygen', put the public key it prints into Licensing.publicKey, store the private key somewhere safe, and commit."
fi
grep -q 'static let purchaseURL: URL? = nil' Sources/ArchiveCore/License.swift \
    && echo "note: Licensing.purchaseURL is nil, so the app will say purchasing isn't open yet."

if [ "$DRY_RUN" = 1 ]; then
    IDENTITY="-"
else
    # `|| true`: under `set -e` with pipefail, a failing `security` (an ssh
    # session with no keychain) or a grep that matches nothing would end the
    # script right here, before `refuse` could say why. The certificate is
    # taken by its hash, not its name: during a renewal two valid ones share
    # the name, and codesign refuses a name that is ambiguous.
    FOUND="$(security find-identity -v -p codesigning 2>/dev/null | grep 'Developer ID Application: ' | head -1 || true)"
    IDENTITY="${SIGN_IDENTITY:-$(printf '%s' "$FOUND" | sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) .*/\1/p')}"
    [ -n "$IDENTITY" ] || refuse "no Developer ID Application certificate on this Mac. Create one in Xcode: Settings > Accounts > Manage Certificates > + > Developer ID Application."
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || refuse "no working notarization credentials saved as '$NOTARY_PROFILE'. docs/RELEASE.md, step 2, says how to save them with an App Store Connect API key."
fi

if [ "${SKIP_TESTS:-0}" != 1 ]; then
    say "tests"
    swift test 2>&1 | grep -E "✘|error:|Test run with" || true
    swift test >/dev/null 2>&1 || refuse "the tests fail."
fi

# --- build and sign ---------------------------------------------------------
say "universal build, signed as: $([ "$IDENTITY" = "-" ] && echo "ad-hoc" || echo "$IDENTITY")"
ARCHS="arm64 x86_64" DISTRIBUTION=1 SIGN_IDENTITY="$IDENTITY" scripts/build-app.sh | tail -1

for binary in "$APP/Contents/MacOS/MeetingArchive" "$APP/Contents/Helpers/meeting-archive-mcp"; do
    archs="$(lipo -archs "$binary")"
    case "$archs" in
        *x86_64*arm64*|*arm64*x86_64*) ;;
        *) echo "release.sh: $(basename "$binary") is not universal (has: $archs)" >&2; exit 1 ;;
    esac
done
codesign --verify --deep --strict "$APP"
/usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity" "$APP/Contents/Info.plist" >/dev/null 2>&1 \
    && { echo "release.sh: the shipped Info.plist still allows plain HTTP" >&2; exit 1; }
echo "universal, signature valid, no plain-HTTP exception"

# --- Apple's part -----------------------------------------------------------
# Submits a file and waits. notarytool exits 0 even when Apple rejects the
# upload, so the verdict is read from what it prints, and a rejection prints
# Apple's own log, which names the file and the reason.
notarize() {
    local file="$1" out id
    out="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" || true
    echo "$out" | tail -4
    # A pattern match, not `echo | grep -q`: under pipefail a grep that stops
    # reading at its first match can make the echo fail, which would read as
    # "not accepted" for an upload Apple had in fact accepted.
    case "$out" in
        *"status: Accepted"*) ;;
        *)
            id="$(printf '%s\n' "$out" | sed -n 's/^ *id: //p' | head -1 || true)"
            if [ -n "$id" ]; then xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true; fi
            echo "release.sh: Apple did not accept $(basename "$file")" >&2
            exit 1 ;;
    esac
}

if [ "$DRY_RUN" != 1 ]; then
    say "notarizing the app (usually a few minutes)"
    rm -f build/app.zip
    ditto -c -k --keepParent "$APP" build/app.zip
    notarize build/app.zip
    rm -f build/app.zip
    # Stapled, so the app opens without asking Apple even on a Mac that is offline.
    xcrun stapler staple "$APP"
fi

# --- the disk image ---------------------------------------------------------
# An `if`, not `$( [ … ] && echo … )` inside the assignment: an assignment takes
# the exit status of its command substitution, so in a real run (where the test
# is false) that form made `set -e` end the script here, silently, straight
# after the app had been notarized. The rehearsal never saw it, because in a
# dry run the test is true. (The same form inside an argument to `say` or
# `echo`, as elsewhere in this script, is harmless: there the command's own
# status is what counts.)
SUFFIX=""
if [ "$DRY_RUN" = 1 ]; then SUFFIX=" dry run"; fi
DMG="build/Meeting Archive $VERSION$SUFFIX.dmg"
say "disk image"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# ditto, not cp: it keeps the signature's extended attributes and the staple.
ditto "$APP" "$STAGE/Meeting Archive.app"
ln -s /Applications "$STAGE/Applications"     # drag the app onto this
rm -f "$DMG"
hdiutil create -volname "Meeting Archive" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

if [ "$DRY_RUN" != 1 ]; then
    codesign --sign "$IDENTITY" --timestamp "$DMG"
    say "notarizing the disk image"
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    # The check a customer's Mac makes when the download is opened.
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
    spctl --assess --type execute --verbose=2 "$APP"
    tag_build "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" \
        "notarized disk image, sha256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
fi

say "done"
echo "$DMG"
echo "size:   $(du -h "$DMG" | cut -f1)"
echo "sha256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
if [ "$DRY_RUN" = 1 ]; then
    echo "A dry run: ad-hoc signed and not notarized. Other Macs will refuse it. Do not publish it."
else
    echo "Next: open the DMG on another Mac to see it install, then: gh release create v$VERSION \"$DMG\" --draft --title \"Meeting Archive $VERSION\""
fi

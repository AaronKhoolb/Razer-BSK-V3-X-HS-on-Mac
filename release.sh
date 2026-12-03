#!/usr/bin/env bash
# Produce release artifacts for GitHub:
#   dist/Razer-BSK-V3-X-HS-<ver>.app.zip   — plain zipped .app
#   dist/Razer-BSK-V3-X-HS-<ver>.dmg       — drag-to-Applications installer
#
# build.sh runs first so the shipping .app reflects the current source.
# The .app is then re-signed with the project's fixed self-signed release
# certificate (no personal identity; same signer every release so macOS
# keeps permissions across updates). The DMG itself is unsigned — end users
# can trust whatever's inside based on the .app's signature.
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="BSK V3 X HS"
# Release filename base — matches the GitHub repo name so users can eyeball
# the download and know which project it belongs to. The app bundle name
# itself stays "BSK V3 X HS.app" (what shows up on their Mac).
RELEASE_NAME="Razer-BSK-V3-X-HS"

# Pull the version straight from Info.plist so release.sh and Info.plist
# never drift.
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
echo "→ Version: $VERSION"

# Build the app first (delegates to build.sh so signing / entitlements
# stay in one place).
bash build.sh

# ─── Sign with the release certificate ───────────────────────────
# build.sh already prefers the release cert when it is in the keychain;
# re-signing here guarantees it even on a machine where build.sh fell
# back to another identity (an Apple Development cert would embed the
# developer's email in the public binary).
#
# It has to be the SAME certificate every release: macOS ties the
# Accessibility / Input Monitoring grants to the signing requirement
# (bundle id + certificate). Ad-hoc releases had a different cdhash each
# time, so every update silently dropped both permissions. The in-app
# updater also refuses a download that isn't signed by this cert.
RELEASE_IDENTITY="BSK V3 X HS Release"
RELEASE_CERT_SHA1="a0b1a540dcd011b804f89a8d06cc7b2f2775472d"
if ! /usr/bin/security find-identity -p codesigning | /usr/bin/grep -qi "$RELEASE_CERT_SHA1"; then
    echo "✗ Release certificate '$RELEASE_IDENTITY' ($RELEASE_CERT_SHA1) is not in the keychain." >&2
    echo "  Import the maintainer's release-cert.p12; a new cert would break permissions for every user." >&2
    exit 1
fi
BUILT_APP="build/${APP_NAME}.app"
echo "→ Re-signing release binary with '$RELEASE_IDENTITY'"
# Strip AppleDouble sidecars again before re-signing. build.sh already did
# this before *its* signature, but signing writes new files into the bundle
# and on a non-native volume (exFAT / NTFS / SMB) each one immediately gets
# a fresh `._<name>` twin, and codesign aborts with "Operation not permitted".
strip_sidecars() {
    if command -v dot_clean >/dev/null 2>&1; then
        dot_clean -m "$1" 2>/dev/null || true
    fi
    find "$1" -name '._*' -delete 2>/dev/null || true
}
strip_sidecars "$BUILT_APP"
/usr/bin/codesign --remove-signature "$BUILT_APP" 2>/dev/null || true
strip_sidecars "$BUILT_APP"
/usr/bin/codesign --force --deep --sign "$RELEASE_CERT_SHA1" "$BUILT_APP"
if ! /usr/bin/codesign --verify --deep --strict "$BUILT_APP"; then
    echo "✗ Re-sign failed verification — refusing to package." >&2
    exit 1
fi
# The designated requirement must name the release cert and nothing personal.
DR=$(/usr/bin/codesign -d -r- "$BUILT_APP" 2>&1)
if ! /usr/bin/grep -qi "$RELEASE_CERT_SHA1" <<<"$DR"; then
    echo "✗ Release binary is not signed by the release cert:" >&2
    echo "$DR" >&2
    exit 1
fi
if /usr/bin/codesign -dvv "$BUILT_APP" 2>&1 | /usr/bin/grep '^Authority=' | /usr/bin/grep -vq "^Authority=$RELEASE_IDENTITY\$"; then
    echo "✗ Release binary carries an unexpected certificate chain — not shipping it." >&2
    exit 1
fi
echo "→ Signed with '$RELEASE_IDENTITY', no personal identity embedded"

DIST_DIR="dist"
mkdir -p "$DIST_DIR"

# ─── ZIP the .app ─────────────────────────────────────────────────
ZIP_NAME="${RELEASE_NAME}-${VERSION}.app.zip"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
rm -f "$ZIP_PATH"
echo "→ Zipping .app → $ZIP_PATH"
# Use ditto so extended attributes + resource forks + code-signing
# metadata are preserved. Regular zip strips them and macOS rejects the
# extracted bundle as "damaged".
/usr/bin/ditto -c -k --keepParent "build/${APP_NAME}.app" "$ZIP_PATH"

# ─── Build the .dmg ───────────────────────────────────────────────
DMG_NAME="${RELEASE_NAME}-${VERSION}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
rm -f "$DMG_PATH"

# Stage and build the DMG on a native (APFS) temp volume rather than in
# dist/. When the repo lives on exFAT/NTFS/SMB, macOS writes an AppleDouble
# `._<name>` sidecar beside every file it creates — including one for the
# /Applications symlink — and `hdiutil create -srcfolder` refuses the whole
# folder with "Operation not permitted". Stripping them doesn't help,
# because each new write regenerates them; staging off-volume avoids the
# problem entirely instead of racing it.
STAGE=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/bskv3xhs-dmg.XXXXXX")
TMP_DMG="$STAGE.dmg"
cleanup_stage() { rm -rf "$STAGE" "$TMP_DMG"; }
trap cleanup_stage EXIT

# Layout: .app + Applications symlink (drag-to-install convention).
echo "→ Staging DMG contents"
/usr/bin/ditto "build/${APP_NAME}.app" "$STAGE/${APP_NAME}.app"
/bin/ln -s /Applications "$STAGE/Applications"

echo "→ Creating $DMG_PATH"
# UDZO = compressed read-only, standard for release DMGs.
/usr/bin/hdiutil create \
    -volname "$APP_NAME $VERSION" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$TMP_DMG" >/dev/null

# Move the finished image onto the repo volume. ditto rather than mv so the
# copy survives a cross-filesystem move cleanly.
/usr/bin/ditto "$TMP_DMG" "$DMG_PATH"
cleanup_stage
trap - EXIT

# ─── Report ───────────────────────────────────────────────────────
echo
echo "✓ Release artifacts:"
ls -lh "$DIST_DIR" | /usr/bin/awk 'NR>1 {print "    " $9 "  (" $5 ")"}'
echo
echo "Upload $ZIP_PATH and $DMG_PATH to GitHub Releases."

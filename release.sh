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

# Ship only what is committed, and only if the tests pass.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "✗ Uncommitted changes — commit them before releasing." >&2
    exit 1
fi
echo "→ Running tests"
swift test >/dev/null

# Build the app first (delegates to build.sh so signing / entitlements
# stay in one place).
bash build.sh

# ─── Check the release certificate ───────────────────────────────
# build.sh signs with the release certificate whenever it is in the
# keychain. It has to be the SAME certificate every release: macOS ties the
# Accessibility / Input Monitoring grants to the signing requirement
# (bundle id + certificate), and the in-app updater refuses a download
# that isn't signed by this cert. Same SHA-1 as Updater.releaseCertSHA1.
RELEASE_IDENTITY="BSK V3 X HS Release"
RELEASE_CERT_SHA1="a0b1a540dcd011b804f89a8d06cc7b2f2775472d"
BUILT_APP="build/${APP_NAME}.app"
if ! /usr/bin/security find-identity -p codesigning | /usr/bin/grep -qi "$RELEASE_CERT_SHA1"; then
    echo "✗ Release certificate '$RELEASE_IDENTITY' ($RELEASE_CERT_SHA1) is not in the keychain." >&2
    echo "  Import the maintainer's release-cert.p12; a new cert would break permissions for every user." >&2
    exit 1
fi
if ! /usr/bin/codesign --verify --deep --strict "$BUILT_APP"; then
    echo "✗ Release binary fails signature verification — refusing to package." >&2
    exit 1
fi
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
/usr/bin/ditto -c -k --keepParent "$BUILT_APP" "$ZIP_PATH"

# ─── Build the .dmg ───────────────────────────────────────────────
DMG_NAME="${RELEASE_NAME}-${VERSION}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
rm -f "$DMG_PATH"

# Stage inside build/ so nothing is written outside the project. If the
# repo is on exFAT/NTFS/SMB, macOS adds `._<name>` sidecars and hdiutil
# refuses the folder; set BSK_DMG_STAGE to a directory on an APFS volume
# in that case.
STAGE_ROOT="${BSK_DMG_STAGE:-build}"
STAGE="$STAGE_ROOT/dmg-stage"
TMP_DMG="$STAGE_ROOT/dmg-stage.dmg"
rm -rf "$STAGE" "$TMP_DMG"
mkdir -p "$STAGE"
cleanup_stage() { rm -rf "$STAGE" "$TMP_DMG"; }
trap cleanup_stage EXIT

# Layout: .app + Applications symlink (drag-to-install convention).
echo "→ Staging DMG contents"
/usr/bin/ditto "$BUILT_APP" "$STAGE/${APP_NAME}.app"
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
ls -lh "$ZIP_PATH" "$DMG_PATH" | /usr/bin/awk '{print "    " $9 "  (" $5 ")"}'
echo
echo "Upload $ZIP_PATH and $DMG_PATH to GitHub Releases."

#!/usr/bin/env bash
# Build BSK V3 X HS.app — Swift menu bar app with IOKit HID.
# No Apple Developer account needed; signs with the most stable identity
# available (see the preference order below).
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="BSK V3 X HS"
BIN_NAME="BSKV3XHS"
OUT_DIR="build"
APP_DIR="$OUT_DIR/$APP_NAME.app"

echo "→ Cleaning previous build"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

echo "→ Compiling Swift sources"
# NOTE: the `-not -name '._*'` filter below is load-bearing when the repo
# lives on a non-HFS/APFS volume (exFAT, NTFS, SMB share). macOS stores
# extended attributes for each file in a sidecar AppleDouble file named
# `._<original>`, so `find Sources -name '*.swift'` returns 80 paths for a
# 40-file tree and swiftc tries to compile 40 binary blobs — several hundred
# bogus "cannot find 'T' in scope" errors that bury any real diagnostic.
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
xcrun swiftc \
    -sdk "$SDK_PATH" \
    -target arm64-apple-macosx14.0 \
    -O \
    -whole-module-optimization \
    -parse-as-library \
    -framework AppKit -framework SwiftUI -framework IOKit -framework Combine -framework CoreBluetooth -framework UserNotifications \
    $(find Sources -name '*.swift' -not -name '._*') \
    -o "$APP_DIR/Contents/MacOS/$BIN_NAME"

echo "→ Copying Info.plist and resources"
cp Resources/Info.plist "$APP_DIR/Contents/Info.plist"
# Copy every non-plist resource into Contents/Resources. Directories (like
# .lproj folders holding Localizable.strings) get copied recursively so the
# bundle keeps its localized-resources shape.
for f in Resources/*; do
    name=$(basename "$f")
    if [ "$name" = "Info.plist" ]; then continue; fi
    if [ -d "$f" ]; then
        cp -R "$f" "$APP_DIR/Contents/Resources/$name"
    else
        cp "$f" "$APP_DIR/Contents/Resources/$name"
    fi
done

# Pick a stable code-signing identity so macOS TCC keeps permissions
# (Input Monitoring, Accessibility) across rebuilds. Preference order:
#   0) The project's "BSK V3 X HS Release" cert (maintainer only)
#   1) An Apple Development cert (from Xcode)
#   2) The self-signed "BSK V3 X HS Dev" cert (from setup-cert.sh)
#   3) Ad-hoc (falls back — requires re-granting permissions per rebuild)
# No -v: it lists only trusted identities and hides the self-signed
# certificates from setup-cert.sh.
IDENTITIES=$(/usr/bin/security find-identity -p codesigning)
# awk to pull the first quoted-identity string matching a preferred name,
# avoiding `head` which on this system is aliased to a Perl HTTP helper.
first_match() {
    /usr/bin/awk -v pat="$1" '{
        if (match($0, pat)) {
            print substr($0, RSTART+1, RLENGTH-2); exit
        }
    }' <<<"$IDENTITIES"
}

# The release cert is self-signed and not trusted as a root, so `-v` (valid
# only) hides it; look it up by its fixed SHA-1 instead. codesign accepts it.
# Same value as Updater.releaseCertSHA1 (UpdaterTests checks they match).
RELEASE_CERT_SHA1="A0B1A540DCD011B804F89A8D06CC7B2F2775472D"
if /usr/bin/grep -qi "$RELEASE_CERT_SHA1" <<<"$IDENTITIES"; then
    IDENTITY="$RELEASE_CERT_SHA1"
    # Same signer as the GitHub releases, so a local build and a release
    # share one set of macOS permission grants and the in-app updater
    # accepts either.
    echo "→ Code signing with the project release certificate"
elif IDENTITY=$(first_match '"Apple Development: [^"]+"') && [ -n "$IDENTITY" ]; then
    echo "→ Code signing with Apple Development identity"
elif IDENTITY=$(first_match '"BSK V3 X HS Dev"') && [ -n "$IDENTITY" ]; then
    echo "→ Code signing with self-signed 'BSK V3 X HS Dev'"
else
    IDENTITY="-"
    echo "→ Ad-hoc code signing (run setup-cert.sh once to make permissions stick)"
fi
# Strip AppleDouble sidecars from the bundle before signing. On a non-native
# volume every file we copied in has a `._<name>` twin holding its xattrs;
# codesign walks the bundle, finds `Contents/MacOS/._BSKV3XHS`, and fails the
# whole signature with "Operation not permitted". dot_clean folds those
# sidecars back into the real files and removes them.
if command -v dot_clean >/dev/null 2>&1; then
    dot_clean -m "$APP_DIR" 2>/dev/null || true
fi
find "$APP_DIR" -name '._*' -delete 2>/dev/null || true

# Signature failures must be fatal: an unsigned or wrongly signed app loses
# its Accessibility / Input Monitoring grants, so remapped buttons stop
# working with nothing in the log to explain why.
if ! SIGN_OUT=$(codesign --force --deep --sign "$IDENTITY" "$APP_DIR" 2>&1); then
    echo "$SIGN_OUT" >&2
    echo "✗ Code signing FAILED — not writing a build you can't run." >&2
    exit 1
fi
if ! codesign --verify --deep --strict "$APP_DIR" 2>/dev/null; then
    echo "✗ Signature does not verify — not writing a build you can't run." >&2
    exit 1
fi
# Check it is the identity we picked, not just some valid signature.
if [ "$IDENTITY" = "$RELEASE_CERT_SHA1" ] \
   && ! codesign -d -r- "$APP_DIR" 2>&1 | /usr/bin/grep -qi "$RELEASE_CERT_SHA1"; then
    echo "✗ App is not signed by the release certificate." >&2
    exit 1
fi
echo "→ Signature verified"

echo
echo "✓ Built: $APP_DIR"
echo "Run: open \"$APP_DIR\""

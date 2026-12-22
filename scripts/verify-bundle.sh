#!/bin/bash
# Fails if the app bundle or any helper lost its hardened runtime, sandbox, or gained unexpected entitlements.
# Run by CI so a security regression can't ship silently.
set -euo pipefail

APP="${1:-build/Duhcord.app}"
case "$APP" in /*) ;; *) APP="$PWD/$APP" ;; esac
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

HELPER="$APP/Contents/XPCServices/com.duhcord.app.Updater.xpc"
VOICE="$APP/Contents/XPCServices/com.duhcord.app.Voice.xpc"
MEDIA_DECODER="$APP/Contents/XPCServices/com.duhcord.app.MediaDecoder.xpc"
CRYPTO="$APP/Contents/XPCServices/com.duhcord.app.Crypto.xpc"
[ -d "$HELPER" ] && [ ! -L "$HELPER" ] || { echo "error: installer helper is missing" >&2; exit 1; }
[ -d "$VOICE" ] && [ ! -L "$VOICE" ] || { echo "error: voice helper is missing" >&2; exit 1; }
[ -d "$MEDIA_DECODER" ] && [ ! -L "$MEDIA_DECODER" ] || { echo "error: media decoder helper is missing" >&2; exit 1; }
[ -d "$CRYPTO" ] && [ ! -L "$CRYPTO" ] || { echo "error: crypto helper is missing" >&2; exit 1; }

# Reject any unexpected nested executables, XPC services, frameworks, helpers, or plug-ins.
python3 - "$APP" <<'PY'
import os, sys

app = sys.argv[1]
contents = os.path.join(app, "Contents")
expected_macos = {"Duhcord"}
expected_xpc = {
    "com.duhcord.app.Updater.xpc",
    "com.duhcord.app.Voice.xpc",
    "com.duhcord.app.MediaDecoder.xpc",
    "com.duhcord.app.Crypto.xpc",
}
forbidden_dirs = ("Frameworks", "Helpers", "PlugIns", "SharedSupport", "Library")

macos_entries = set(os.listdir(os.path.join(contents, "MacOS")))
if macos_entries != expected_macos:
    sys.exit(f"error: unexpected Contents/MacOS entries: {sorted(macos_entries)}")

xpc_entries = set(os.listdir(os.path.join(contents, "XPCServices")))
if xpc_entries != expected_xpc:
    sys.exit(f"error: unexpected Contents/XPCServices entries: {sorted(xpc_entries)}")

for name in forbidden_dirs:
    if os.path.lexists(os.path.join(contents, name)):
        sys.exit(f"error: unexpected directory Contents/{name} inside bundle")
PY

codesign --verify --strict --deep "$APP"

# Apple silicon native: every binary must be arm64 and nothing else.
for bin in "$APP/Contents/MacOS/Duhcord" "$HELPER/Contents/MacOS/DuhcordUpdater" \
    "$VOICE/Contents/MacOS/DuhcordVoice" "$MEDIA_DECODER/Contents/MacOS/DuhcordMediaDecoder" \
    "$CRYPTO/Contents/MacOS/DuhcordCrypto"; do
    archs="$(lipo -archs "$bin")"
    if [ "$archs" != "arm64" ]; then
        echo "error: $bin is built for '$archs', expected arm64 only" >&2
        exit 1
    fi
done

for code in "$APP" "$HELPER" "$VOICE" "$MEDIA_DECODER" "$CRYPTO"; do
    info="$(codesign -d --verbose=2 "$code" 2>&1)"
    if ! grep -q "flags=.*runtime" <<<"$info"; then
        echo "error: hardened runtime is not enabled for $code" >&2
        exit 1
    fi
done

# The helper must carry no entitlements at all.
helper_entitlements_file="$WORK/helper-entitlements.plist"
codesign -d --entitlements - --xml "$HELPER" > "$helper_entitlements_file" 2>/dev/null
if [ -s "$helper_entitlements_file" ]; then
    python3 - "$helper_entitlements_file" <<'PY'
import plistlib, sys
ent = plistlib.load(open(sys.argv[1], "rb"))
if ent != {}:
    sys.exit(f"error: the installer helper has entitlements: {ent}")
PY
fi

# The app and the voice helper must carry exactly the entitlements in their files: the app no microphone, the
# voice helper nothing beyond network and microphone.
check_entitlements() {
    local plist="$WORK/entitlements.plist"
    codesign -d --entitlements - --xml "$1" > "$plist" 2>/dev/null
    python3 - "$plist" "$2" <<'PY'
import plistlib, sys
signed, expected = (plistlib.load(open(p, "rb")) for p in sys.argv[1:3])
if signed != expected:
    sys.exit(f"error: signed entitlements {signed} differ from {sys.argv[2]} {expected}")
PY
}
check_entitlements "$APP" Duhcord.entitlements
check_entitlements "$VOICE" DuhcordVoice.entitlements
check_entitlements "$MEDIA_DECODER" DuhcordMediaDecoder.entitlements
check_entitlements "$CRYPTO" DuhcordCrypto.entitlements

# Release builds must be signed by the published certificate, so a build signed by anyone else fails.
if [ "${DUHCORD_REQUIRE_RELEASE_SIGNATURE:-0}" = 1 ]; then
    [ -f signing/certificate.sha256 ] || { echo "error: signing/certificate.sha256 is missing; commit the certificate fingerprint first" >&2; exit 1; }
    expected_fp="$(tr -d '[:space:]' < signing/certificate.sha256)"
    certs="$WORK/certs"
    mkdir -p "$certs"
    for code in "$APP" "$HELPER" "$VOICE" "$MEDIA_DECODER" "$CRYPTO"; do
        rm -f "$certs"/codesign*
        (cd "$certs" && codesign -d --extract-certificates "$code" 2>/dev/null)
        actual_fp="$(shasum -a 256 "$certs/codesign0" | cut -d' ' -f1)"
        if [ "$actual_fp" != "$expected_fp" ]; then
            echo "error: $code is signed by certificate $actual_fp, expected $expected_fp (signing/certificate.sha256)" >&2
            exit 1
        fi
    done
    echo "OK: signed by the published Duhcord Release Signing certificate"
fi

echo "OK: $APP and its helpers use the hardened runtime and have only the expected entitlements"

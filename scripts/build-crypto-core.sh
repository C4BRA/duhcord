#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CORE_DIR="$ROOT_DIR/crypto-core"
OUT_LIB_DIR="$ROOT_DIR/Vendor/duhcord-crypto/lib"
PROFILE="${1:-release}"

export MACOSX_DEPLOYMENT_TARGET=13.0
TARGET="aarch64-apple-darwin"

mkdir -p "$OUT_LIB_DIR"

if [[ "$PROFILE" == "debug" ]]; then
  (cd "$CORE_DIR" && cargo build -p duhcord-crypto-ffi --target "$TARGET" --locked)
  SRC_LIB="$CORE_DIR/target/$TARGET/debug/libduhcord_crypto_ffi.a"
else
  (cd "$CORE_DIR" && cargo build -p duhcord-crypto-ffi --target "$TARGET" --release --locked)
  SRC_LIB="$CORE_DIR/target/$TARGET/release/libduhcord_crypto_ffi.a"
fi

cp -f "$SRC_LIB" "$OUT_LIB_DIR/libduhcord_crypto.a"
ls -lh "$OUT_LIB_DIR/libduhcord_crypto.a"

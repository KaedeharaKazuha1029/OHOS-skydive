#!/usr/bin/env bash
# Copies the prebuilt dsh-Go embedded runtime (native libraries + runtime.zip)
# from a dsh-Go OHOS HAP into this project. The large binaries are not tracked
# in git; run this once before building a HAP that embeds the DSH engine.
#
# Usage: bash scripts/prepare-dsh-runtime.sh <path-to-dsh-go-signed.hap>
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HAP="${1:-}"
if [ -z "$HAP" ] || [ ! -f "$HAP" ]; then
  echo "usage: bash scripts/prepare-dsh-runtime.sh <path-to-dsh-go-signed.hap>" >&2
  exit 1
fi

LIBS="$ROOT/entry/libs/arm64-v8a"
RAW="$ROOT/entry/src/main/resources/rawfile/dsh-runtime"
TMP="$ROOT/.dsh-runtime-import"
rm -rf "$TMP"
mkdir -p "$TMP" "$LIBS" "$RAW"

unzip -o -q "$HAP" \
  "libs/arm64-v8a/libdsh_host.so" \
  "libs/arm64-v8a/libnode.so" \
  "libs/arm64-v8a/libdsh_flock.so" \
  "libs/arm64-v8a/libdsh_require_builtin.so" \
  "libs/arm64-v8a/libdsh_image_codec.so" \
  "libs/arm64-v8a/libsqlite3.so" \
  "resources/rawfile/dsh-runtime/runtime.zip" \
  -d "$TMP"

cp "$TMP/libs/arm64-v8a/"*.so "$LIBS/"
cp "$TMP/resources/rawfile/dsh-runtime/runtime.zip" "$RAW/runtime.zip"
rm -rf "$TMP"
echo "dsh-Go runtime prepared:"
ls -la "$LIBS" "$RAW/runtime.zip"

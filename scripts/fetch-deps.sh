#!/bin/bash
# Downloads the prebuilt ONNX Runtime (CPU, macOS arm64) into Vendor/onnxruntime.
# The ONNX models in Models/ are part of the project; regenerate them with tools/export_models.py.
set -euo pipefail
cd "$(dirname "$0")/.."

ORT_VERSION="1.32.0"
# SHA-256 of onnxruntime-osx-arm64-$ORT_VERSION.tgz (matches the digest GitHub lists for the release asset).
ORT_SHA256="8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043"
DEST="Vendor/onnxruntime"

# SHA-256 of lib/libonnxruntime.$ORT_VERSION.dylib inside that archive. A copy that is already present (a local
# checkout, or a restored CI cache) is checked against it, so the library that gets bundled and signed is always
# the pinned one.
ORT_DYLIB_SHA256="51c5a25a3dfafd74f62f403e6e0dc7881d97c0e627c703a4d9548c5677abc8fd"
DYLIB="$DEST/lib/libonnxruntime.$ORT_VERSION.dylib"

verify_dylib() {
    echo "$ORT_DYLIB_SHA256  $DYLIB" | shasum -a 256 -c - >/dev/null 2>&1
}

if [ -f "$DEST/lib/libonnxruntime.dylib" ]; then
    if verify_dylib; then
        echo "ONNX Runtime $ORT_VERSION already present in $DEST (checksum ok)"
        exit 0
    fi
    echo "ONNX Runtime in $DEST does not match the pinned checksum; downloading it again" >&2
    rm -rf "$DEST"
fi
mkdir -p Vendor
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# Braces matter: bash 3.2 would read the first byte of a following UTF-8 character as part of the name.
echo "Downloading ONNX Runtime ${ORT_VERSION}..."
curl -fL -o "$TMP/ort.tgz" "https://github.com/microsoft/onnxruntime/releases/download/v$ORT_VERSION/onnxruntime-osx-arm64-$ORT_VERSION.tgz"
echo "$ORT_SHA256  $TMP/ort.tgz" | shasum -a 256 -c - >/dev/null \
    || { echo "error: ONNX Runtime download does not match the pinned SHA-256" >&2; exit 1; }
tar xzf "$TMP/ort.tgz" -C "$TMP"
rm -rf "$DEST"
mv "$TMP/onnxruntime-osx-arm64-$ORT_VERSION" "$DEST"
rm -rf "$DEST"/lib/*.dSYM
verify_dylib || { echo "error: the installed ONNX Runtime library does not match the pinned SHA-256" >&2; exit 1; }
echo "Installed $DEST"

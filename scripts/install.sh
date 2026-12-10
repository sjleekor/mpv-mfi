#!/bin/sh
# Builds the plugin and copies it with the mpv script into mpv's config dir.
# Does not touch mpv.conf; see README.md for the options to add.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST=${MFI_INSTALL_DIR:-"$HOME/.config/mpv/vapoursynth"}

cmake -S "$ROOT" -B "$ROOT/build" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$ROOT/build" -j

mkdir -p "$DEST"
cp "$ROOT/build/libmfi.dylib" "$DEST/libmfi.dylib"
cp "$ROOT/mpv/mfi.vpy" "$DEST/mfi.vpy"
echo "installed to $DEST"

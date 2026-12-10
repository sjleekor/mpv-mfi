#!/bin/sh
# Builds the plugin and installs it with the mpv scripts:
#   ~/.config/mpv/vapoursynth/  libmfi.dylib, mfi.vpy
#   ~/.config/mpv/scripts/      mfi.lua (presets, menu, status)
#   ~/.config/mpv/script-opts/  mfi.conf, only if there is none yet
# Does not touch mpv.conf; see README.md for the options to add.
# MFI_MPV_DIR overrides the mpv config dir (e.g. for a test setup).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MPV=${MFI_MPV_DIR:-"$HOME/.config/mpv"}

cmake -S "$ROOT" -B "$ROOT/build" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$ROOT/build" -j

mkdir -p "$MPV/vapoursynth" "$MPV/scripts" "$MPV/script-opts"
cp "$ROOT/build/libmfi.dylib" "$MPV/vapoursynth/libmfi.dylib"
cp "$ROOT/mpv/mfi.vpy" "$MPV/vapoursynth/mfi.vpy"
cp "$ROOT/mpv/mfi.lua" "$MPV/scripts/mfi.lua"
if [ -e "$MPV/script-opts/mfi.conf" ]; then
  echo "kept existing $MPV/script-opts/mfi.conf (example: mpv/mfi.conf)"
else
  cp "$ROOT/mpv/mfi.conf" "$MPV/script-opts/mfi.conf"
fi
echo "installed to $MPV"

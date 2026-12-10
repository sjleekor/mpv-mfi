#!/bin/sh
# Builds "mpv (mfi).app" into ~/Applications: a small AppleScript applet that
# opens videos in Homebrew mpv, so it shows up in Finder's right-click
# "Open With" menu for video files (and can be made the default player).
# Later files go to the window the app started (macos/mfi-open, bundled).
# Source: macos/mpv-mfi.applescript, macos/mfi-open. MFI_APP_DIR overrides
# the folder.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST=${MFI_APP_DIR:-"$HOME/Applications"}
APP="$DEST/mpv (mfi).app"
MPV=$(command -v mpv || true)
[ -n "$MPV" ] || { echo "mpv not found in PATH (brew install mpv)" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
VS=$(brew --prefix vapoursynth 2>/dev/null || echo /opt/homebrew/opt/vapoursynth)
VSGLOB="$VS/libexec/lib/python*/site-packages/vapoursynth/libvsscript.dylib"
ls $VSGLOB >/dev/null 2>&1 || echo "warning: no $VSGLOB; mpv will run without frame interpolation" >&2
osacompile -o "$TMP/mpv (mfi).app" "$ROOT/macos/mpv-mfi.applescript"
B="$TMP/mpv (mfi).app/Contents"
sed -e "s|@MPV@|$MPV|" -e "s|@VSGLOB@|$VSGLOB|" "$ROOT/macos/mfi-open" > "$B/Resources/mfi-open"
chmod 755 "$B/Resources/mfi-open"
PL="$B/Info.plist"

# Identity, and video types only (osacompile declares every file type).
plutil -replace CFBundleIdentifier -string "local.mfi.mpv" "$PL"
plutil -replace CFBundleDisplayName -string "mpv (mfi)" "$PL"
plutil -replace CFBundleShortVersionString -string "1.0" "$PL"
plutil -replace CFBundleDocumentTypes -json '[{
  "CFBundleTypeName": "Video",
  "CFBundleTypeRole": "Viewer",
  "LSHandlerRank": "Alternate",
  "LSItemContentTypes": ["public.movie", "public.mpeg-4", "com.apple.quicktime-movie",
    "com.apple.m4v-video", "org.matroska.mkv", "public.avi", "public.mpeg",
    "org.webmproject.webm", "public.mpeg-2-transport-stream",
    "public.avchd-mpeg-2-transport-stream", "com.adobe.flash.video", "org.xiph.ogv",
    "public.3gpp", "com.microsoft.windows-media-wmv"]
}]' "$PL"

# mpv's own icon, if Homebrew ships it.
ICON=$(brew --prefix mpv 2>/dev/null)/share/icons/hicolor
if [ -f "$ICON/128x128/apps/mpv.png" ]; then
  SET="$TMP/mpv.iconset"
  mkdir -p "$SET"
  cp "$ICON/16x16/apps/mpv.png" "$SET/icon_16x16.png"
  cp "$ICON/32x32/apps/mpv.png" "$SET/icon_16x16@2x.png"
  cp "$ICON/32x32/apps/mpv.png" "$SET/icon_32x32.png"
  cp "$ICON/64x64/apps/mpv.png" "$SET/icon_32x32@2x.png"
  cp "$ICON/128x128/apps/mpv.png" "$SET/icon_128x128.png"
  iconutil -c icns -o "$B/Resources/droplet.icns" "$SET"
  rm -f "$B/Resources/Assets.car"
  plutil -remove CFBundleIconName "$PL"
fi

codesign --force --sign - "$TMP/mpv (mfi).app" 2>/dev/null
mkdir -p "$DEST"
rm -rf "$APP"
mv "$TMP/mpv (mfi).app" "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
echo "installed $APP"

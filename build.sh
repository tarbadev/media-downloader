#!/bin/bash
# Builds "Media Downloader.app" with yt-dlp, ffmpeg (and deno, if available) bundled inside.
#
#   ./build.sh                 # Apple Silicon (M1/M2/M3/M4…) Mac
#   ARCH=x86_64 ./build.sh     # Intel Mac
#   ARCH=universal ./build.sh  # both (bigger app)
#   NO_DENO=1 ./build.sh       # skip bundling deno (yt-dlp still works, with reduced YouTube support)
#
# Other settings (normally set by CI, see .github/workflows/release.yml):
#   VERSION=1.2.3              # app version; the app auto-updates when a newer GitHub release exists
#   UPDATE_REPO=owner/repo     # GitHub repo whose releases the app updates from ("" disables auto-update)
#
# Output: dist/<arch>/Media Downloader.app and dist/Media-Downloader-<arch>.zip
set -euo pipefail
cd "$(dirname "$0")"

ARCH="${ARCH:-arm64}"
VERSION="${VERSION:-0.0.0}"
UPDATE_REPO="${UPDATE_REPO-tarbadev/media-downloader}"
APP_NAME="Media Downloader"
VENDOR="vendor"
BUILD="build"
DIST="dist"
APP="$DIST/$ARCH/$APP_NAME.app"
MIN_MACOS="13.0"

case "$ARCH" in
  arm64) ARCHES=(arm64) ;;
  x86_64) ARCHES=(x86_64) ;;
  universal) ARCHES=(arm64 x86_64) ;;
  *) echo "Unknown ARCH=$ARCH (use arm64, x86_64 or universal)"; exit 1 ;;
esac

ffmpeg_arch() { [ "$1" = arm64 ] && echo arm64 || echo amd64; }
deno_arch() { [ "$1" = arm64 ] && echo aarch64 || echo x86_64; }

fetch() { # url dest
  [ -s "$2" ] && return
  echo "Downloading $1"
  mkdir -p "$(dirname "$2")"
  curl -sSfL --retry 3 -o "$2.tmp" "$1" && mv "$2.tmp" "$2"
}

# --- 1. Third-party binaries --------------------------------------------------
fetch "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos" "$VENDOR/yt-dlp_macos"
chmod +x "$VENDOR/yt-dlp_macos"

for a in "${ARCHES[@]}"; do
  fa=$(ffmpeg_arch "$a")
  if [ ! -x "$VENDOR/ff-$fa/ffmpeg" ]; then
    fetch "https://ffmpeg.martin-riedl.de/redirect/latest/macos/$fa/release/ffmpeg.zip" "$VENDOR/ff-$fa/ffmpeg.zip"
    (cd "$VENDOR/ff-$fa" && unzip -oq ffmpeg.zip)
  fi
  if [ -z "${NO_DENO:-}" ]; then
    da=$(deno_arch "$a")
    if [ ! -x "$VENDOR/deno-$da/deno" ]; then
      fetch "https://github.com/denoland/deno/releases/latest/download/deno-$da-apple-darwin.zip" "$VENDOR/deno-$da/deno.zip"
      (cd "$VENDOR/deno-$da" && unzip -oq deno.zip)
    fi
  fi
done

# --- 2. Compile ---------------------------------------------------------------
rm -rf "$BUILD" "$APP"
mkdir -p "$BUILD" "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"

objs=()
for a in "${ARCHES[@]}"; do
  echo "Compiling for $a"
  swift build --quiet -c release --triple "$a-apple-macosx$MIN_MACOS" --product MediaDownloader
  objs+=("$(swift build -c release --triple "$a-apple-macosx$MIN_MACOS" --show-bin-path)/MediaDownloader")
done
lipo -create "${objs[@]}" -output "$APP/Contents/MacOS/MediaDownloader"

# --- 3. Bundle ----------------------------------------------------------------
lipo_or_copy() { # dest src...
  local dest="$1"; shift
  if [ $# -gt 1 ]; then lipo -create "$@" -output "$dest"; else cp "$1" "$dest"; fi
  chmod +x "$dest"
}

BIN="$APP/Contents/Resources/bin"
cp "$VENDOR/yt-dlp_macos" "$BIN/yt-dlp"
"$VENDOR/yt-dlp_macos" --version > "$BIN/yt-dlp.version"

ff=(); dn=()
for a in "${ARCHES[@]}"; do
  ff+=("$VENDOR/ff-$(ffmpeg_arch "$a")/ffmpeg")
  [ -z "${NO_DENO:-}" ] && dn+=("$VENDOR/deno-$(deno_arch "$a")/deno")
done
lipo_or_copy "$BIN/ffmpeg" "${ff[@]}"
[ ${#dn[@]} -gt 0 ] && lipo_or_copy "$BIN/deno" "${dn[@]}"

swift scripts/make-icon.swift "$BUILD/AppIcon.iconset"
iconutil -c icns "$BUILD/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>local.mediadownloader</string>
  <key>CFBundleExecutable</key><string>MediaDownloader</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>UpdateRepo</key><string>$UPDATE_REPO</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d)</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
EOF

# --- 4. Sign (ad-hoc) and zip --------------------------------------------------
codesign --force --sign - "$APP"
ZIP="$DIST/Media-Downloader-$ARCH.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo
echo "Built: $APP v$VERSION ($(du -sh "$APP" | cut -f1)), deno: $([ -x "$BIN/deno" ] && echo yes || echo no)"
echo "Zip:   $ZIP"

#!/bin/zsh
# Builds a self-contained ClipGrade.app (Command Line Tools are enough, no Xcode needed).
#   ./build.sh            build into .build/app/ClipGrade.app
#   ./build.sh install [folder]    …and install it in /Applications (or another folder)
# ffmpeg (brew install ffmpeg) is needed to build, not to run: it is copied into the app.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
if [[ ! -f Resources/AppIcon.icns ]]; then
  tmp=$(mktemp -d)
  swift Tools/make_icon.swift "$tmp/icon.png"
  mkdir "$tmp/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$tmp/icon.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$tmp/icon.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$tmp/AppIcon.iconset" -o Resources/AppIcon.icns
  rm -rf "$tmp"
fi

APP=.build/app/ClipGrade.app
FFMPEG=${FFMPEG:-$(command -v ffmpeg || true)}
[[ -n $FFMPEG ]] || { echo "ffmpeg not found; run: brew install ffmpeg" >&2; exit 1; }
# The relocated ffmpeg is kept between builds, one folder per ffmpeg version.
FF=.build/ffmpeg/$(echo "${FFMPEG:A}" | tr '/' '_')
if [[ ! -f $FF/ok || Tools/bundle_ffmpeg.sh -nt $FF/ok ]]; then
  Tools/bundle_ffmpeg.sh "$FFMPEG" "$FF/Contents"
  touch "$FF/ok"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
ditto "$FF/Contents/Helpers" "$APP/Contents/Helpers"
ditto "$FF/Contents/Frameworks" "$APP/Contents/Frameworks"
ditto .build/release/ClipGrade "$APP/Contents/MacOS/ClipGrade"
ditto Resources/Info.plist "$APP/Contents/Info.plist"
# The app needs at least the macOS version its bundled libraries were built for.
MIN=$( { for f in "$APP"/Contents/Helpers/ffmpeg "$APP"/Contents/Frameworks/*.dylib; do otool -l "$f" | awk '/minos/{print $2}'; done
         plutil -extract LSMinimumSystemVersion raw Resources/Info.plist; } | sort -V | tail -1)
plutil -replace LSMinimumSystemVersion -string "$MIN" "$APP/Contents/Info.plist"
ditto Resources/LUTs "$APP/Contents/Resources/LUTs"
ditto Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP/Contents/MacOS/ClipGrade" 2>/dev/null
codesign --force --sign - "$APP" 2>/dev/null
codesign --verify --deep --strict "$APP"
echo "Built $PWD/$APP ($(du -sh "$APP" | cut -f1 | tr -d ' '))"

if [[ ${1:-} == install ]]; then
  DIR=${2:-/Applications}
  mkdir -p "$DIR"
  [[ -w $DIR ]] || { echo "No permission to write to $DIR; try: ./build.sh install ~/Applications" >&2; exit 1; }
  DEST=$DIR/ClipGrade.app
  if pgrep -qf "^$DEST/Contents/MacOS/ClipGrade"; then
    echo "ClipGrade is running from $DIR. Quit it first, then run this again." >&2; exit 1
  fi
  # Copy next to the target first, so a failed copy never leaves a half-installed app.
  NEW=$DIR/.ClipGrade-new.app
  ditto "$APP" "$NEW"
  if [[ -d $DEST ]]; then
    [[ $(defaults read "$DEST/Contents/Info" CFBundleIdentifier) == local.clipgrade.ClipGrade ]] \
      || { echo "$DEST is a different app; not replacing it" >&2; exit 1; }
    rm -rf "$DEST"
  fi
  mv "$NEW" "$DEST"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
  echo "Installed $DEST"
fi

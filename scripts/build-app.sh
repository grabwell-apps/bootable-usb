#!/bin/zsh
# Builds the app (APP_NAME in app.env) and wraps it in a .app in ./build/app.noindex. Its name, identifiers and
# version come from app.env (or the file named by APP_SETTINGS_FILE).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${1:-release}
source "${APP_SETTINGS_FILE:-./app.env}"

# At most BUILD_JOBS compilers at once (default 2), at low priority, so the build doesn't take over the Mac.
JOBS="${BUILD_JOBS:-2}"
nice -n 15 swift build -c "$CONFIG" -j "$JOBS"
BIN_DIR="$(swift build -c "$CONFIG" -j "$JOBS" --show-bin-path)"

# Built in a folder whose name ends in .noindex, so Spotlight and LaunchServices don't register the build here.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
OUT_DIR="build/app.noindex"
APP="$OUT_DIR/$APP_NAME.app"
[ -d "$APP" ] && "$LSREGISTER" -u "$APP" 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/MacApp" "$APP/Contents/MacOS/$EXECUTABLE_NAME"
# The writer tool that runs with administrator rights for one job (from M2 on).
[ -f "$BIN_DIR/Writer" ] && cp "$BIN_DIR/Writer" "$APP/Contents/MacOS/$WRITER_NAME"
# Drop debug symbols and local symbol names: they carry the build machine's folder paths, which must not ship.
for x in "$APP"/Contents/MacOS/*; do strip -S -x "$x"; done

if [ ! -f Packaging/AppIcon.icns ]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o Packaging/AppIcon.icns
  rm -rf build/AppIcon.iconset
fi
cp Packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp THIRD-PARTY-NOTICES.md "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"
[ -d Packaging/Resources ] && cp -R Packaging/Resources/. "$APP/Contents/Resources/"

xml() { print -r -- "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleDisplayName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID")</string>
  <key>CFBundleExecutable</key><string>$(xml "$EXECUTABLE_NAME")</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>$(xml "$VERSION")</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>$(xml "${COPYRIGHT:-}")</string>
  <key>NSAppleEventsUsageDescription</key><string>$(xml "$APP_NAME") asks macOS for an administrator password only to write the drive you chose.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>$(xml "$APP_NAME") copies installer files onto the USB drive you chose.</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Disk image</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>CFBundleTypeExtensions</key><array>
      <string>iso</string><string>img</string><string>raw</string><string>bin</string><string>dmg</string><string>wic</string>
      <string>gz</string><string>xz</string><string>bz2</string><string>zst</string><string>zip</string><string>dsk</string><string>cdr</string>
    </array>
  </dict></array>
  <key>AppName</key><string>$(xml "$APP_NAME")</string>
  <key>AppWriterName</key><string>$(xml "$WRITER_NAME")</string>
  <key>AppHomePage</key><string>$(xml "${HOME_URL:-}")</string>
  <key>AppRepository</key><string>$(xml "${SOURCE_URL:-}")</string>
  <key>UpdateFeedURL</key><string>$(xml "${UPDATE_FEED_URL:-}")</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Signing: our self-signed "Grabwell Utilities" certificate when this Mac has it (permissions survive updates),
# otherwise ad hoc. Setup and backup of the certificate: ~/.grabwell-signing/README.txt.
SIGN_DIR="${GRABWELL_SIGNING_DIR:-$HOME/.grabwell-signing}"
SIGN_KC="$HOME/Library/Keychains/grabwell-signing.keychain-db"
if [ -f "$SIGN_DIR/keychain-password.txt" ] && [ -f "$SIGN_KC" ]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password.txt")" "$SIGN_KC"
  SIGN_ARGS=(--keychain "$SIGN_KC" --sign "Grabwell Utilities")
else
  SIGN_ARGS=(--sign -)
fi
for x in "$APP"/Contents/MacOS/*; do
  [ "$(basename "$x")" = "$EXECUTABLE_NAME" ] || codesign --force "${SIGN_ARGS[@]}" "$x" >/dev/null
done
codesign --force "${SIGN_ARGS[@]}" "$APP" >/dev/null
"$LSREGISTER" -u "$APP" 2>/dev/null || true
echo "Built $APP"

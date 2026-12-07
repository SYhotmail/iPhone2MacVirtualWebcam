#!/bin/zsh
# Builds two macOS installer packages in build/mac-installer:
#   Cam2Mac-<version>(<build>).pkg installs
#     - Cam2Mac.app into /Applications (open it to activate the "Cam2Mac Camera" extension)
#     - the Cam2Mac Microphone driver into /Library/Audio/Plug-Ins/HAL, then restarts Core Audio
#   Cam2Mac-Uninstaller-<version>(<build>).pkg removes both again (runs scripts/uninstall_cam2mac.sh). Click
#     "Uninstall Virtual Camera" in the app first: only the app can remove the camera extension.
#
# The packages are unsigned unless PKG_SIGN_IDENTITY names a "Developer ID Installer" identity. An unsigned package
# opens from Finder with Control-click > Open, or install it with: sudo installer -pkg <pkg> -target /

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/build/mac-installer"
DERIVED_DATA="$OUT_DIR/DerivedData"
PAYLOAD="$OUT_DIR/payload"
SCRIPTS="$OUT_DIR/scripts"
COMPONENTS="$OUT_DIR/components.plist"
APP_NAME="Cam2Mac"

mkdir -p "$OUT_DIR"
echo "Building $APP_NAME (Release)..."
xcodebuild \
  -project "$ROOT_DIR/FrontCameraContinuation/FrontCameraContinuation.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  build >"$OUT_DIR/build.log" 2>&1 || { echo "Build failed; see $OUT_DIR/build.log"; exit 1; }
APP="$DERIVED_DATA/Build/Products/Release/$APP_NAME.app"

echo "Building the Cam2Mac Microphone driver..."
"$ROOT_DIR/AudioDriver/build.sh" >/dev/null 2>&1
DRIVER="$ROOT_DIR/AudioDriver/build/Cam2MacAudio.driver"

INFO="$APP/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO")"
PKG="$OUT_DIR/$APP_NAME-$VERSION($BUILD).pkg"
UNINSTALLER_PKG="$OUT_DIR/$APP_NAME-Uninstaller-$VERSION($BUILD).pkg"
UNINSTALLER="$OUT_DIR/uninstaller"

rm -rf "$PAYLOAD" "$SCRIPTS" "$COMPONENTS" "$PKG" "$UNINSTALLER" "$UNINSTALLER_PKG"
mkdir -p "$PAYLOAD/Applications" "$PAYLOAD/Library/Audio/Plug-Ins/HAL" "$SCRIPTS"
ditto --norsrc --noextattr --noqtn "$APP" "$PAYLOAD/Applications/$APP_NAME.app"
ditto --norsrc --noextattr --noqtn "$DRIVER" "$PAYLOAD/Library/Audio/Plug-Ins/HAL/Cam2MacAudio.driver"

# Always write these exact paths: Installer would otherwise "relocate" the app (update another copy it finds, such
# as one in DerivedData, instead of /Applications) and skip a bundle whose installed version isn't older.
pkgbuild --analyze --root "$PAYLOAD" "$COMPONENTS" >/dev/null
for (( i = 0; ; i++ )); do
  plutil -extract "$i" raw "$COMPONENTS" >/dev/null 2>&1 || break
  plutil -replace "$i.BundleIsRelocatable" -bool NO "$COMPONENTS"
  plutil -replace "$i.BundleIsVersionChecked" -bool NO "$COMPONENTS"
done

cat >"$SCRIPTS/preinstall" <<'EOF'
#!/bin/sh
# Quit a running Cam2Mac so its bundle can be replaced.
pkill -x Cam2Mac || true
exit 0
EOF
cat >"$SCRIPTS/postinstall" <<'EOF'
#!/bin/sh
# Core Audio loads the microphone driver when it restarts (audio drops for a moment).
killall -9 coreaudiod || true
exit 0
EOF
chmod +x "$SCRIPTS/preinstall" "$SCRIPTS/postinstall"

sign_args=()
if [[ -n "${PKG_SIGN_IDENTITY:-}" ]]; then
  sign_args=(--sign "$PKG_SIGN_IDENTITY")
fi

pkgbuild \
  --root "$PAYLOAD" \
  --component-plist "$COMPONENTS" \
  --scripts "$SCRIPTS" \
  --identifier by.sy.Cam2Mac.installer \
  --version "$VERSION.$BUILD" \
  --install-location / \
  "${sign_args[@]}" \
  "$PKG" >/dev/null

echo "Built $PKG"

# The uninstaller has no payload, so it leaves no receipt. Installer only reports "failed" when its script stops
# (the camera extension is still installed), so the welcome page says what to do first.
mkdir -p "$UNINSTALLER/scripts" "$UNINSTALLER/resources"
cp "$ROOT_DIR/scripts/uninstall_cam2mac.sh" "$UNINSTALLER/scripts/postinstall"
chmod +x "$UNINSTALLER/scripts/postinstall"
pkgbuild --nopayload --scripts "$UNINSTALLER/scripts" --identifier by.sy.Cam2Mac.uninstaller \
  --version "$VERSION.$BUILD" "$UNINSTALLER/uninstall.pkg" >/dev/null
cat >"$UNINSTALLER/resources/welcome.html" <<'HTML'
<html><body style="font-family: -apple-system; font-size: 13px">
<p>This removes Cam2Mac from <b>/Applications</b> and the <b>Cam2Mac Microphone</b> driver, then restarts Core Audio
(audio drops for a moment).</p>
<p><b>Before you continue:</b> open Cam2Mac and click <b>Uninstall Virtual Camera</b>. Only the app can remove the
Cam2Mac Camera. If it's still installed, this uninstaller stops without removing anything.</p>
<p>Your pairing with your phones is kept, so you don't need to pair again if you reinstall.</p>
</body></html>
HTML
cat >"$UNINSTALLER/distribution.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Uninstall Cam2Mac</title>
    <welcome file="welcome.html" mime-type="text/html"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <choices-outline><line choice="uninstall"/></choices-outline>
    <choice id="uninstall" visible="false"><pkg-ref id="by.sy.Cam2Mac.uninstaller"/></choice>
    <pkg-ref id="by.sy.Cam2Mac.uninstaller">uninstall.pkg</pkg-ref>
</installer-gui-script>
XML
productbuild --distribution "$UNINSTALLER/distribution.xml" --resources "$UNINSTALLER/resources" \
  --package-path "$UNINSTALLER" "${sign_args[@]}" "$UNINSTALLER_PKG" >/dev/null
echo "Built $UNINSTALLER_PKG"

[[ -n "${PKG_SIGN_IDENTITY:-}" ]] || echo "Unsigned: open them with Control-click > Open, or: sudo installer -pkg <package> -target /"

#!/bin/sh
# Removes what the Cam2Mac installer package installed: Cam2Mac.app from /Applications and the Cam2Mac Microphone
# driver (then restarts Core Audio). Asks for an administrator password. Also runs as the uninstaller package's
# postinstall script (see build_mac_installer.sh).
#
# Only the app can remove the "Cam2Mac Camera" system extension, so this stops while the extension is still
# installed: open Cam2Mac, click "Uninstall Virtual Camera", then run this again.
# Pairing data (the Mac's identity in the Keychain, the app's settings) is kept for a later reinstall.
set -eu

if [ "$(id -u)" -ne 0 ]; then
  exec sudo "$0" "$@"
fi

if systemextensionsctl list 2>/dev/null | grep 'by.sy.TCPServer.Cam2Mac' | grep -q '\[activated'; then
  echo "The Cam2Mac Camera is still installed. Open Cam2Mac, click \"Uninstall Virtual Camera\", then run this again." >&2
  exit 1
fi

pkill -x Cam2Mac || true
rm -rf /Applications/Cam2Mac.app
rm -rf /Library/Audio/Plug-Ins/HAL/Cam2MacAudio.driver
pkgutil --forget by.sy.Cam2Mac.installer >/dev/null 2>&1 || true
killall -9 coreaudiod || true
echo "Removed Cam2Mac and the Cam2Mac Microphone driver."

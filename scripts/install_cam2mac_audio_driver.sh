#!/bin/sh
# Builds and installs the Cam2Mac Microphone driver (AudioDriver/), then restarts Core Audio (audio drops for a
# moment). Asks for an administrator password.
set -eu
cd "$(dirname "$0")/../AudioDriver"
./build.sh
sudo rm -rf /Library/Audio/Plug-Ins/HAL/Cam2MacAudio.driver
sudo cp -R build/Cam2MacAudio.driver /Library/Audio/Plug-Ins/HAL/
sudo killall -9 coreaudiod
echo "Installed. \"Cam2Mac Microphone\" should now appear in Sound settings."

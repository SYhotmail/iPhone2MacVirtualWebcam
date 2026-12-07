#!/bin/sh
# Removes the Cam2Mac Microphone driver and restarts Core Audio. Asks for an administrator password.
set -eu
sudo rm -rf /Library/Audio/Plug-Ins/HAL/Cam2MacAudio.driver
sudo killall -9 coreaudiod
echo "Removed the Cam2Mac Microphone driver."

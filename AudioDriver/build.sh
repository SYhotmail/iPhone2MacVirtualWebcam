#!/bin/sh
# Builds Cam2MacAudio.driver (universal, ad-hoc signed) into AudioDriver/build.
set -eu
cd "$(dirname "$0")"
BUNDLE=build/Cam2MacAudio.driver
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
cp Info.plist "$BUNDLE/Contents/Info.plist"
clang -bundle -O2 -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=14.0 \
    -arch arm64 -arch x86_64 \
    -framework CoreFoundation -framework CoreAudio \
    -o "$BUNDLE/Contents/MacOS/Cam2MacAudio" Cam2MacAudio.c
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$BUNDLE"
echo "Built $(pwd)/$BUNDLE"

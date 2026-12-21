# Cam2Mac

Use an iPhone or Android phone camera as a virtual webcam on a Mac over your local network.

The project contains:

- `Cam2Mac`: the iPhone app that captures the front camera, shows a live preview, and streams it to your Mac over WebRTC, paired and signaled over QUIC with a pinned server certificate
- `Cam2Mac`: the macOS app that receives and previews the stream, terminates the TLS session, installs the virtual camera system extension, and pushes decoded frames into the virtual camera sink stream
- `android/`: the Android sender app (Kotlin, Jetpack Compose) that does the same as the iPhone app over the same protocol; see [Android Sender](#android-sender)
- `VirtualCameraExtension`: the macOS system extension that exposes the virtual camera to apps like Zoom and bridges the sink stream to the source stream apps actually read from

## How It Works

1. Run `Cam2Mac` on your Mac.
2. Install and activate the virtual camera from the Mac app.
3. Run `Cam2Mac` on your iPhone, or the Android sender app on your Android phone.
4. Pair the phone with the Mac by scanning the QR code shown in the Mac app (first time only).
5. Start streaming from the phone.
6. Select the virtual camera ("Cam2Mac Camera") in Zoom, Meet, QuickTime, or another camera app on macOS.

### Virtual Camera Architecture

The virtual camera uses two CoreMediaIO streams:

- a `sink stream`, written by `Cam2Mac`, which delivers decoded frames from the phone feed into the virtual camera device
- a `source stream`, exposed by `VirtualCameraExtension`, which is the camera stream Zoom and other macOS apps consume

In other words:

1. The iPhone or Android phone captures and sends H.264 video over WebRTC on the LAN, set up through a certificate-secured QUIC session
2. `Cam2Mac` receives and decodes the frames
3. `Cam2Mac` writes those frames into the virtual camera sink stream
4. `VirtualCameraExtension` forwards them to the source stream
5. Zoom reads the source stream as a normal camera device

## Screenshots

![iPhone and Mac apps](docs/images/iphone-mac-preview.jpeg)

## Requirements

- Xcode 17 or newer
- A physical iPhone for the iOS sender app, or an Android 10+ phone for the Android sender app (built with JDK 17 and the Android SDK)
- A Mac that can run a Camera Extension / System Extension
- Phone and Mac connected to the same local network (an iPhone can also use AWDL, see below)
- An Apple development signing setup that can build the macOS system extension (and the iOS app, if you use an iPhone)

## Project Structure

```text
FrontCameraContinuation/
  FrontCameraContinuation/   iPhone sender app (`Cam2Mac` display name)
  TCPServer/                 macOS receiver + virtual camera installer (`Cam2Mac` display name)
  VirtualCameraExtension/    CoreMediaIO camera extension
android/                     Android sender app
Transport/                   shared QUIC control channel and pairing (Swift package)
Media/                       shared WebRTC sender/receiver (Swift package)
Recording/                   Mac recording, HLS and FFmpeg streaming (Swift package)
AudioDriver/                 Cam2Mac Microphone virtual audio device
scripts/
  install_cam2mac_app.sh
  install_and_launch_cam2mac.sh
  build_mac_installer.sh
  uninstall_cam2mac.sh
  install_cam2mac_audio_driver.sh
  uninstall_cam2mac_audio_driver.sh
```

## Build and Install

### 1. Open the Project

Open:

```text
FrontCameraContinuation/FrontCameraContinuation.xcodeproj
```

You will see separate internal schemes for the iPhone and Mac targets:

- `FrontCameraContinuation`
- `Cam2Mac`

Both build apps displayed as `Cam2Mac`.

### 2. Build and Run the Mac App

Build the `Cam2Mac` scheme in Xcode, or from Terminal. The built app is named `Cam2Mac`:

```bash
xcodebuild \
  -project FrontCameraContinuation/FrontCameraContinuation.xcodeproj \
  -scheme Cam2Mac \
  -configuration Debug \
  build
```

To copy the built Mac app into `/Applications`:

```bash
sudo /bin/zsh scripts/install_cam2mac_app.sh Cam2Mac
```

Or build, install, and launch it in one step:

```bash
sudo /bin/zsh scripts/install_and_launch_cam2mac.sh Cam2Mac
```

To build a Mac installer package instead (for another Mac, or to install both pieces at once):

```bash
/bin/zsh scripts/build_mac_installer.sh
```

It writes `build/mac-installer/Cam2Mac-<version>(<build>).pkg`, which installs the Mac app into `/Applications` and the Cam2Mac Microphone driver into `/Library/Audio/Plug-Ins/HAL`, then restarts Core Audio. The package is unsigned unless `PKG_SIGN_IDENTITY` names a "Developer ID Installer" identity. Open an unsigned package with Control-click > Open, or install it with `sudo installer -pkg <package> -target /`. After installing, open the app and install the virtual camera (step 3).

The same script also writes `Cam2Mac-Uninstaller-<version>(<build>).pkg`, which removes the app and the driver again. You can also remove them from Terminal with `scripts/uninstall_cam2mac.sh`. First open the app and click `Uninstall Virtual Camera`: only the app can remove the camera extension, so the uninstaller stops while the camera is still installed. Pairing data is kept.

Why `/Applications` matters:

- macOS system extensions are much more reliable when the host app lives in `/Applications`
- the `Cam2Mac` UI also reminds you to move the app there before installation

### 3. Install the Virtual Camera on macOS

After launching `Cam2Mac.app`:

1. Click `Install Virtual Camera`
2. Approve the system extension if macOS asks
3. If macOS requires a reboot or a retry, follow that prompt
4. When installed successfully, the virtual camera becomes available to camera-aware Mac apps

You can also use `Uninstall Virtual Camera` from the same Mac app later if needed.

### 4. Build and Run the iPhone App

To use an Android phone instead, see [Android Sender](#android-sender).

Build the `FrontCameraContinuation` scheme in Xcode, then run it on a physical iPhone. The installed iPhone app is named `Cam2Mac`.

Terminal build example:

```bash
xcodebuild \
  -project FrontCameraContinuation/FrontCameraContinuation.xcodeproj \
  -scheme FrontCameraContinuation \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  build
```

To build the `Release` iPhone app for a connected physical iPhone, install it on that same device, and launch it:

```bash
/bin/zsh scripts/deploy_ios_release_to_iphone.sh
```

If more than one iPhone is connected or discoverable, pass a device name or UDID explicitly:

```bash
/bin/zsh scripts/deploy_ios_release_to_iphone.sh 'My iPhone'
```

Useful environment overrides:

- `LAUNCH_AFTER_INSTALL=0` to skip auto-launch after install
- `ALLOW_PROVISIONING_UPDATES=1` if Xcode needs to refresh automatic signing assets
- `DERIVED_DATA_PATH=/custom/path` to change where the Release build output is stored

When first launched on iPhone, allow camera access.

## How to Use

### On the Mac

1. Open `Cam2Mac.app`
2. Click `Start` to start listening for the phone stream
3. If not already installed, click `Install Virtual Camera`
4. Keep `Cam2Mac.app` running

The Mac app shows:

- the live decoded preview
- the Mac LAN IP address and port to use from the phone app
- listener status
- connection status
- virtual camera installation status
- the sink-stream feed path that ultimately drives the virtual camera

### On the iPhone

1. Open `Cam2Mac`
2. First time only: click `Pair iPhone…` in `Cam2Mac.app`, tap `Pair with Mac` in the iPhone app, scan the QR code, and confirm
3. Choose the video resolution
4. Tap `Start Stream`

The iPhone app includes a local preview so you can frame the shot before or during streaming.

### Recording and Streaming

The `Recording & Streaming` section of `Cam2Mac.app` has three checkboxes. They apply from the next phone connection, and you can turn on any combination: the video is encoded once (H.264 + AAC, with the background effect) and shared by all of them.

- **Save to file**: an MP4 per phone connection in `~/Movies/Cam2Mac` (`Show in Finder` opens it). The file stays playable even if the app quits mid-recording.
- **Local network stream (HLS)**: plays in Safari, QuickTime, VLC or any HLS player on your network at `http://<your-mac>.local:8080/live.m3u8` (the app shows the address, with a copy button). About 2–4 seconds behind live (players buffer a few segments). No password: anyone on the network can watch while it's on.
- **Stream with FFmpeg**: forwards the stream without re-encoding to a URL:
  - `rtmp://` / `rtmps://` (YouTube, Twitch, OBS, nginx-rtmp…), e.g. `rtmp://a.rtmp.youtube.com/live2/<stream key>`
  - `rtp://host:port` (MPEG-TS over RTP, e.g. `rtp://192.168.1.20:5004`, play with `vlc rtp://@:5004`)
  - `srt://host:port`
  - `udp://host:port` (MPEG-TS)

  FFmpeg isn't bundled. Install it, for example with Homebrew:

  ```bash
  brew install ffmpeg
  ```

  Cam2Mac finds it in `/opt/homebrew/bin` (or `/usr/local/bin` on Intel Macs); after installing, click the refresh button next to the FFmpeg line. The app stays sandboxed, with read-only access to those two Homebrew folders so it can run Homebrew's ffmpeg and its libraries. It shows the FFmpeg version, or what's missing. The URL is kept in your Keychain. If FFmpeg stops (wrong key, server unreachable), the app shows FFmpeg's last error, and the file and HLS outputs carry on.

### On an Android Phone

The Android app works the same way: pair once by scanning the Mac's QR code, choose the camera and resolution, and start streaming. See [Android Sender](#android-sender).

## Pairing and Discovery

You don't type an IP address. The Mac advertises itself over Bonjour (`_cam2mac._udp`) on the local network, and the paired phone finds it by name. The Mac's IP can change freely.

- Pairing is done once per phone. The QR code holds the Mac's certificate fingerprint and a one-time token that expires after 5 minutes. You can also scan it with the system Camera app, which opens Cam2Mac through the `cam2mac://` link.
- The phone and Mac connect over the same Wi-Fi network. An iPhone can also connect directly over Apple peer-to-peer Wi-Fi (AWDL, the AirDrop link) when they're nearby with Wi-Fi turned on but not on a shared network. Wi-Fi Aware isn't used because macOS doesn't support it.
- Paired phones are listed in the Mac app, where you can remove them. A removed phone is refused until it pairs again.
- If Bonjour is blocked on your network, open `Manual Address` in the phone app and enter the Mac's LAN IP (shown in the Mac app). Pairing is still required.

## Default Port

The current default port used by the project is:

```text
9999
```

The Mac app listens on that port by default, and the iPhone and Android apps also default to `9999`.

## Transport Security

The stream transport is configured as:

- `QUIC` using `Network.framework`
- certificate-based TLS with a per-Mac self-signed P-256 identity, created on first launch and kept in the Mac's Keychain
- client-side pinning of that certificate's SHA-256 fingerprint, learned from the pairing QR code
- a private ALPN: `camera-lan-stream`
- a `PairingHello` handshake as the first packet; the Mac talks only to paired phones
- video over WebRTC (H.264, DTLS-SRTP), signaled over the paired QUIC stream, so the WebRTC session is tied to the pinned Mac; LAN only, with no STUN or TURN servers

The Android sender speaks the same protocol (QUIC through the Kwik library, video through WebRTC), so the Mac has a single listener for both phones. One phone streams at a time.

The current defaults live in:

- `FrontCameraContinuation/Shared/TLSConfiguration.swift`
- `Transport/Sources/Transport/TransportTLSParameters.swift`
- `Transport/Sources/Transport/Pairing.swift`
- `FrontCameraContinuation/TCPServer/Model/MacIdentityStore.swift` and `PairingAuthority.swift`

If you change Transport networking code, rebuild both the phone apps and the Mac app, and keep the Android implementation in sync (`ProtocolFixtures/` holds the shared golden cases).

## Android Sender

`android/` holds a native Android sender (Kotlin, Jetpack Compose, Android 10+). It speaks the iPhone protocol: the QUIC control stream through [Kwik](https://github.com/ptrd/kwik), a pure-Java QUIC library, and video through WebRTC (`io.github.webrtc-sdk:android`).

- Pairing uses the same QR code and `PairingHello`. Kwik has no custom trust manager hook, so the app checks the Mac certificate's SHA-256 pin right after the QUIC handshake and sends nothing secret before it matches.
- It finds the Mac through Bonjour `_cam2mac._udp` by the QR code's service name, so the phone and the Mac must share a Wi-Fi network (no AWDL).
- Video is H.264 over WebRTC (720x960 portrait by default, the camera's full 4:3 view).
- The screen mirrors the iPhone app: camera (front/back), preview toggle, resolution (480x640, 720x960, 1080x1440), pairing card with a manual address, and "Start streaming on app launch".
- Streaming continues when you leave the app: the preview shrinks to a picture-in-picture window, and a notification shows while it runs. Stop it from the app.

Build and test with JDK 17 and the Android SDK (API 36):

```bash
cd android && ./gradlew :app:testDebugUnitTest :app:assembleDebug
```

## Using the Virtual Camera in Zoom

After `Cam2Mac` is running, the virtual camera is installed, and the phone stream is active:

1. Open Zoom
2. Go to `Settings` -> `Video`
3. Choose the virtual camera from the `Camera` dropdown

The same idea works in other macOS apps that use standard camera devices.

## Typical Run Order

Use this order for the smoothest setup:

1. Launch `Cam2Mac.app` on the Mac
2. Click `Start`
3. Install the virtual camera if needed
4. Launch the iPhone or Android app
5. Pair the phone by scanning the QR code from `Cam2Mac.app` (first time only)
6. Tap `Start Stream`
7. Select the virtual camera in Zoom or another app

## Troubleshooting

### No video on the Mac

- Make sure `Cam2Mac.app` is running
- Make sure the Mac listener is started
- Confirm the phone is paired, or, with a manual address, that it uses the correct LAN IP address
- Confirm both devices are on the same network (an iPhone may also be nearby with Wi-Fi turned on)
- Confirm the port matches on both sides

### No video in Zoom

- Make sure the virtual camera is installed and activated
- Keep `Cam2Mac.app` running while Zoom is open
- Start the phone stream before or while Zoom is selecting the camera
- Make sure the Mac app is actively feeding the sink stream, not just sitting idle
- Re-select the virtual camera in Zoom settings if needed

### Virtual camera installation fails

- Install the Mac app into `/Applications`
- Re-open the app from `/Applications`
- Retry `Install Virtual Camera`
- Approve any macOS system extension prompt
- Reboot if macOS says the extension change is pending

## Notes

- This project is meant for development and local use
- It currently uses a direct local-network connection from the phone (iPhone or Android) to the Mac
- The preview in the Mac app is useful for checking that frames are arriving even before opening Zoom

## Acknowledgements

The sink/source stream virtual camera approach used here was inspired by Laurent Denoue's sample camera extension project:

- [ldenoue/cameraextension](https://github.com/ldenoue/cameraextension)

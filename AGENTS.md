# AGENTS.md

This file gives coding agents a fast, practical orientation for this repository.

## What This Project Is

`MobileCameraAsWebcam` turns an iPhone or Android phone camera feed into a virtual webcam on macOS. There are two senders: the iPhone app and the Android app.

Main pieces:

- `FrontCameraContinuation/FrontCameraContinuation`: iPhone sender app
- `android/`: Android sender app (Kotlin, Jetpack Compose); control over QUIC via Kwik, video over WebRTC
- `FrontCameraContinuation/TCPServer`: macOS receiver app
- `FrontCameraContinuation/VirtualCameraExtension`: CoreMediaIO virtual camera extension
- `Transport`: shared networking/transport package (pairing and the QUIC control channel)
- `AudioDriver`: the "Cam2Mac Microphone" virtual microphone (a Core Audio AudioServerPlugIn in C, built and installed with its shell scripts)
- `Media`: shared WebRTC package (`MediaSender` on the iPhone, `MediaReceiver` on the Mac), built on LiveKit's `webrtc-xcframework`
- `Recording`: Mac-side recording and streaming package (fMP4 encoder, file and HLS writers, HLS server, FFmpeg forwarder)

## Current Transport Design

Two layers:

- **Control channel:** `QUIC` over `Network.framework`, certificate-based TLS, private ALPN `camera-lan-stream`. One QUIC connection ("tunnel") per session, modeled as an `NWConnectionGroup` with `NWMultiplexGroup`, with one bidirectional stream carrying the pairing hello/reply and then JSON `ControlMessage`s (`FramePacket` framing).
- **Media:** WebRTC (libwebrtc M150: LiveKit `webrtc-xcframework` on Apple, `io.github.webrtc-sdk:android` on Android). The phone offers a send-only H.264 video track and a send-only Opus microphone track; the Mac answers. Offer, answer and ICE candidates travel as `ControlMessage`s over the paired control stream, so the DTLS fingerprints in the SDP are only ever exchanged with the pinned Mac.

Important implications:

- Do not switch ALPN to `h2` or `h3` unless the app actually implements HTTP/2 or HTTP/3.
- The sender/receiver protocol is custom, not HTTP-based.
- LAN only: `iceServers` is empty (no STUN/TURN), so ICE uses host candidates. Networks with client isolation block media.
- H.264, not H.265: H.265 decodes unreliably in this WebRTC build (see `Spikes/WebRTCLoopback/README.md`).
- The video sender uses `degradationPreference = maintainResolution` and a 2–6 Mbps bitrate range, set after the answer is applied; without the floor WebRTC starts at 480×270.
- On the Mac the audio device module runs in manual rendering mode, so nothing plays on its speakers. `MediaReceiver`'s `onAudio` gets the phone's decoded PCM (48 kHz mono Int16, 10 ms buffers); the receiver UI shows its level.
- Microphone audio is optional: without microphone permission the phone offers video only. Mute keeps the audio track and sends silence (`isMicrophoneMuted` on iOS, `setMicrophoneMuted` on Android).
- On iOS the `.audioEngine` audio device module doesn't manage `AVAudioSession`: `SenderAudioEngine` (Media) sets `.playAndRecord`/`.videoChat` and activates the session when the engine starts recording, and deactivates it when the engine stops. Nothing else in the app should activate or deactivate the session. Tests replace the microphone with a 440 Hz tone (`MediaSender(testTone:)`), so `swift test` needs no microphone access.
- The virtual microphone (`AudioDriver/Cam2MacAudio.c`) publishes two devices sharing one ring buffer: the visible input "Cam2Mac Microphone" and a hidden output "Cam2Mac Microphone Feed". The Mac app plays the phone's audio into the feed (`TCPServer/Model/MicrophoneFeed.swift`, 30–150 ms FIFO), so there is no IPC and the sandboxed app needs no entitlement. Both devices run on one 48 kHz clock anchored at driver load; each ring slot stores its sample time, so the microphone reads silence when nothing was written for that time. Install with `scripts/install_cam2mac_audio_driver.sh` (admin password, restarts coreaudiod), remove with `scripts/uninstall_cam2mac_audio_driver.sh`, check with `swift AudioDriver/loopback-test.swift` (or `--record` while a phone streams). macOS may make the new input the default when it first appears.
- On Android `StreamingService` claims the `microphone` foreground-service type only when `RECORD_AUDIO` is granted (claiming it without the permission throws).
- Keep receiver `LKRTCVideoTrack` objects alive: the ObjC wrapper removes its renderers when deallocated.
- The sender pings every 1 s (`ControlMessage.ping`); the server closes an authenticated connection that is silent for 5 s (`FrameStreamServer.authenticatedInactivityTimeout`).
- Each authenticated control connection starts a new WebRTC session (new offer). When WebRTC fails or doesn't connect within 10 s, the phone drops the control connection and reconnects.
- Remote ICE candidates are held until the remote description is set (`PeerSession`); control messages can arrive out of order.
- In `Media`, `MediaSender`, `MediaReceiver` and `PeerSession` are actors on one serial-queue executor per side. Their public `start`/`stop`/`handle`/mute calls stay synchronous: they go into a command stream that the actor works through one at a time, in call order. WebRTC's delegate callbacks reach the session through `PeerConnectionObserver`'s `AsyncStream`; WebRTC keeps that delegate weakly, so the session holds it. The only `@unchecked Sendable` is `SendableSampleBuffer` (`CMSampleBuffer` isn't `Sendable`).
- The client's multiplex group opens an implicit stream that never carries data, so the Mac takes the first stream that becomes ready as the control stream (`QUICTunnelAcceptor`).
- A client multiplex group briefly reports `waiting` before `ready`; `QUICClientConnection` only reports waits longer than 2 s.
- On iOS 18, `NWConnectionGroup(with: NWMultiplexGroup(to: .service(...)))` traps (EXC_BREAKPOINT). `QUICClientConnection` resolves the Bonjour name with a UDP `NWConnection` first and opens the group to the resolved address. Check transport changes on an iOS 18 simulator, not only macOS 26.
- The TCP transport (tests) carries the same control stream.
- Transport's connection and listener adapters are checked `Sendable`: mutable state sits in a `Mutex`, and Network.framework objects are `Sendable` themselves. The only `@unchecked Sendable` is `FrameStreamServerState` (Combine subjects aren't marked `Sendable`).
- The Android sender uses the same protocol: Kwik (pure Java) for the QUIC control stream with the same ALPN and Bonjour `_cam2mac._udp`, and WebRTC for video. Kwik has no custom trust manager, so Android checks the pinned fingerprint right after the handshake, before sending any secret. Android can't use AWDL. Its camera frames go through `GlFrameRenderer` (rotation, mirroring, crop) into a WebRTC `SurfaceTextureHelper` surface.
- `PairingHello.currentVersion` is 4 (2: frames moved to datagrams; 3: HEVC; 4: video moved to WebRTC); mismatched apps are rejected with a version error.

## TLS Notes

Shared TLS setup lives in:

- `FrontCameraContinuation/Shared/TLSConfiguration.swift`
- `Transport/Sources/Transport/TransportTLSParameters.swift`

Identity and pairing:

- Each Mac creates its own P-256 key and self-signed certificate (`SelfSignedCertificate` in Transport, stored by `TCPServer/Model/MacIdentityStore.swift` in the Keychain). There are no bundled certificates.
- The iPhone pins the Mac certificate's SHA-256 fingerprint, learned from the pairing QR code (`PairingInvitation`, `cam2mac://pair?...`).
- The first packet on every connection is a JSON `PairingHello` (`pair` with a one-time token, or `hello` with the registered secret). The server replies with a `PairingReply` on the same bidirectional QUIC stream and accepts control messages only after `ok`. `TCPServer/Model/PairingAuthority.swift` decides.
- The Mac advertises Bonjour `_cam2mac._udp`. The iPhone connects to the service name, so Mac IP changes don't matter.
- `includePeerToPeer` is on for both sides (set in `TransportTLSParameters`), so discovery and the control channel also work over AWDL without a shared Wi-Fi network. Whether WebRTC media uses AWDL is not verified yet.
- Rebuild both iPhone and Mac apps after changing Transport or TLS code.

## Networking Behavior

The stream framing (pairing and control messages) is length-prefixed:

- 4-byte header
- payload bytes

Do not assume a single `receive` call returns a full header or full frame.

The server intentionally accumulates bytes until the expected byte count is reached.

## One-Client Rule

The macOS receiver allows one actively streaming iPhone client at a time.

Behavior:

- If an existing connection has already started streaming video, a second client is rejected.
- If an existing connection is stale and never reached real streaming, a new connection may replace it.
- A connection only counts as streaming after it authenticated and the Mac decoded its first WebRTC frame (`ServerManager` calls `FrameStreamServer.markStreaming()`).

This logic lives in:

- `Transport/Sources/Transport/FrameStreamServer.swift`

## Recording and Streaming

The Mac can save, serve and forward what it receives; three checkboxes in Cam2Mac, applied from the next phone stream:

- **Encode once.** `SegmentEncoder` (`Recording`) runs `AVAssetWriter` in HLS segment mode: H.264 + AAC, 0.5 s fragmented-MP4 segments (each starts on a keyframe), so outputs lag live by about half a second plus encoder and player buffering. The init segment plus the media segments back to back are a playable MP4, so every output takes the same bytes.
- **Source.** The effect-processed frames the virtual camera gets (`ServerManager` → `RecordingController.videoFrame`, 1280×720 BGRA, host-clock PTS) and the phone's decoded audio. A 10 ms loop writes audio from `AudioPump`, padding with silence, so the audio track is continuous even when the phone sends none.
- **Outputs** are `SegmentConsumer`s, each fed through its own `AsyncStream`, so a slow one delays only itself:
  - `FileSegmentWriter`: `~/Movies/Cam2Mac/Cam2Mac-<date>.mp4` (the `assets.movies.read-write` entitlement).
  - `HLSPlaylistWriter` + `HLSServer`: `live.m3u8` (fMP4, 12-segment ≈ 6 s window) served over plain HTTP on port 8080, `http://<mac>.local:8080/live.m3u8`.
  - `FFmpegForwarder`: pipes the fMP4 into `ffmpeg -f mp4 -i pipe:0 -map 0 -c copy -f <fmt> <url>`. Format by scheme: rtmp/rtmps → flv, rtp → rtp_mpegts, srt/udp → mpegts; udp gets `pkt_size=1316` so datagrams hold whole TS packets. FFmpeg exiting early stops only this output.
- **FFmpeg is Homebrew's**, found at `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg` (`RecordingController.installedFFmpeg()`). The app has a read-only `temporary-exception.files.absolute-path.read-only` entitlement for `/opt/homebrew/` and `/usr/local/` (fine outside the Mac App Store). Don't replace it with an open-panel pick: the sandbox lets the app read a user-selected file or folder but never exec from it (posix_spawn → EPERM, even with `files.user-selected.executable`), and a grant for the ffmpeg file alone also leaves its dylibs blocked. All checked with sandbox-signed probes. The app stays sandboxed: Docker can't be used, because the sandbox denies connecting to Docker's socket even with file exceptions. The stream URL (often carrying a stream key) is in the Keychain (`StreamURLStore`, service `by.sy.TCPServer.ffmpeg-url`) and is redacted in the UI and logs.
- `FFmpegProbe` checks the binary (mov demuxer, the muxer and output protocol for the URL) before each session; results are cached per app run.
- New code in `Recording` uses Swift 6 concurrency: actors on their own serial queues for blocking I/O, `Mutex`/unfair lock for synchronous state, no `@unchecked Sendable`.
- `cd Recording && swift test` runs the FFmpeg tests with an installed ffmpeg and, if Docker Desktop is running, with `jrottenberg/ffmpeg:9.1-alpine` through a wrapper script; without either they're skipped.

## Protocol Fixtures

`ProtocolFixtures/` holds golden wire-protocol cases (pairing hello/reply JSON, QR invitation URLs, stream framing, control messages). The Swift tests (`Transport/Tests/TransportTests/ProtocolFixtureTests.swift`) and the Android tests (`ProtocolFixtureTest.kt`) both read them. When changing the protocol, update the fixture and both implementations together.

## Build and Test

Useful package-level test command:

```bash
cd Transport && swift test
cd Media && swift test        # WebRTC loopback and end-to-end signaling over the control stream
cd Recording && swift test    # encoder, file/HLS writers, HLS server, FFmpeg forwarding
cd android && ./gradlew test assembleDebug
```

Useful app builds:

```bash
xcodebuild -project FrontCameraContinuation/FrontCameraContinuation.xcodeproj -scheme Cam2Mac -configuration Debug build
xcodebuild -project FrontCameraContinuation/FrontCameraContinuation.xcodeproj -scheme FrontCameraContinuation -configuration Debug -destination 'generic/platform=iOS' build
```

Mac installer package (app into `/Applications`, microphone driver into `/Library/Audio/Plug-Ins/HAL`):

```bash
scripts/build_mac_installer.sh   # writes build/mac-installer/Cam2Mac-<version>(<build>).pkg and Cam2Mac-Uninstaller-….pkg
scripts/uninstall_cam2mac.sh     # what the uninstaller runs; needs the camera extension removed from the app first
```

Notes:

- macOS system extension behavior is more reliable when the built Mac app lives in `/Applications`.
- Some full Xcode builds may fail locally if required developer components like the Metal toolchain are missing.

## Where To Look First

If you are changing transport or streaming behavior, start here:

- `Transport/Sources/Transport/NetworkPrimitives.swift`
- `Transport/Sources/Transport/FrameStreamClient.swift`
- `Transport/Sources/Transport/FrameStreamServer.swift`
- `Transport/Sources/Transport/QUICTunnel.swift`
- `Transport/Sources/Transport/ControlMessage.swift`
- `Media/Sources/Media`
- `Transport/Sources/Transport/TransportTLSParameters.swift`
- `FrontCameraContinuation/Shared/TLSConfiguration.swift`

If you are changing video flow, also inspect:

- `FrontCameraContinuation/FrontCameraContinuation/Model/CameraStreamer.swift`
- `FrontCameraContinuation/TCPServer/Model/ServerManager.swift`
- `Media/Sources/Media`
- `android/app/src/main/java/com/cam2mac/sender/media/MediaSender.kt`

## Agent Guidance

- Prefer small, verifiable changes.
- Keep client and server transport changes in sync.
- When changing TLS or bundled resources, explicitly note that both apps must be rebuilt.
- When changing stream parsing, preserve partial-read safety.
- When debugging connection failures, differentiate:
  - TLS handshake problems
  - connection resets
  - framing/read-loop bugs
  - stale server connection-slot issues

## Why This File Exists

`AGENTS.md` helps coding agents avoid rediscovering project-specific constraints every session.

In this repo, the most important ones are:

- QUIC is intentionally custom-protocol, not HTTP/3
- TLS is certificate-based and pinned
- the control stream uses length-prefixed framing over QUIC, and carries WebRTC signaling
- video is WebRTC (H.264, LAN only, host ICE candidates)
- partial reads must be handled correctly
- both apps must be rebuilt after Transport/TLS resource changes

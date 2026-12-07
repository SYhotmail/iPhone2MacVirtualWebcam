# Phase 0 spike: WebRTC loopback (throwaway)

This spike checks, before any product code changes, that the chosen WebRTC build can do what the plan needs. It is not shipped and nothing links it.

- **`WebRTCLoopback`** (macOS executable): two peer connections run in one process with no camera or microphone.
  - The sender pushes synthetic 1280×720 NV12 frames and a 440 Hz tone (injected into the audio device module input).
  - The receiver prints what it gets.
- **`IOSSenderProbe`** (library, compile-only): the iOS sender's audio-session, factory and capture-bridge calls, built for the iOS simulator and device.

```bash
cd Spikes/WebRTCLoopback && swift build
```

```bash
D=.build/out/Products/Debug; DYLD_FRAMEWORK_PATH=$D $D/WebRTCLoopback H264 8 --maintain-resolution
```

Other arguments: `H265`, `--no-retain` (the control run for finding 4), and the `FIELD_TRIALS="..."` environment variable.

```bash
xcodebuild -scheme IOSSenderProbe -destination 'generic/platform=iOS Simulator' build
```

## Library choice

**Apple: LiveKit `webrtc-xcframework` 150.7871.10 (libwebrtc M150).** Swift classes carry the prefix `LKRTC`, constants `kLKRTC`, functions `LKRTC…`.

Why not `stasel/WebRTC` 158: its headers have no remote-audio renderer, no audio-device-module control and no H.265 classes. LiveKit's build has all three, and both are about 28–29 MB on macOS.

**Android: `io.github.webrtc-sdk:android` 150.7871.x.** It is the same fork and milestone as the Apple build (LiveKit's Android SDK depends on it) and was updated in Nov 2026. `io.getstream:stream-webrtc-android` was last released in Sep 2025, so it is no longer the recommendation.

## Findings (macOS loopback, measured)

| Question | Result |
|---|---|
| Decoded video as `CVPixelBuffer` | Yes. Frames arrive as `LKRTCCVPixelBuffer`, 1280×720 `420f` (NV12 full range), backed by an IOSurface. These can be wrapped into a `CMSampleBuffer` for `ServerManager.processSampleBuffer`. |
| H.264 | Works. Encoder and decoder are both `VideoToolbox`. With `--maintain-resolution`: 720p from the first frame, 238 of 239 frames decoded, 30 fps, 0 packets lost. |
| H.265 | Negotiates and decodes in hardware (`VideoToolbox`) once custom factories add `LKRTCVideoEncoderH265`/`LKRTCVideoDecoderH265`. The default factories don't list it. **But only 72–88 of about 237 frames decode**, with or without the `WebRTC-Video-H26xPacketBuffer` field trial. Not reliable. **Use H.264.** |
| Resolution ramp | By default bandwidth estimation starts small: H.264 begins at 480×270 and takes about 15 s to reach 960×540. **Set `degradationPreference = maintainResolution` and a bitrate floor (2–6 Mbps) on the video sender.** With that, 720p is there from the first frame. |
| Remote PCM, nothing played | Yes. With `audioDeviceModule.setManualRenderingMode(true)` the receiver's engine renders offline (no output device). An `LKRTCAudioRenderer` on the remote track gets `AVAudioPCMBuffer`s: 48 kHz, mono, Int16, 10 ms each. The tone came back at 439 Hz with peak 0.30, matching what was sent. This feeds the Phase 3 virtual-mic ring buffer directly. |
| Injecting audio without a mic | Yes. In manual rendering mode the ADM delegate's `configureInputFromSource` gets `source = nil`, and an `AVAudioSourceNode` connected to `destination` becomes the sent audio. Useful for tests. |
| Track lifetime **(gotcha)** | The ObjC track wrapper removes its sinks when it is deallocated. Adding a renderer to `transceiver.receiver.track` without keeping the track gives **0 frames and 0 audio buffers** (`--no-retain` run). The receiver must hold the `LKRTCVideoTrack`/`LKRTCAudioTrack`. |
| Host-only ICE | With `iceServers = []`, only `host` UDP candidates are gathered (Wi-Fi `en1`, 192.168.x). The pair was nominated and connected in under 20 ms. No mDNS obfuscation in the native SDK. |
| DTLS fingerprint | The answer carries `a=fingerprint:sha-256 …` as expected. It only needs to travel over the pinned QUIC stream. |

## iOS (compile-checked only)

`IOSSenderProbe` builds for the iOS simulator and device (exit 0). It uses these APIs:

- `LKRTCAudioSession.sharedInstance()` with lock, `setCategory(.playAndRecord, mode: .videoChat, options: [.mixWithOthers, .defaultToSpeaker])` and `setActive`. This is the same configuration `CameraPIPManager.updateAudioSession` sets today, so one owner can apply it through WebRTC's session wrapper.
- An `.audioEngine` ADM with voice processing on, for echo cancellation, noise suppression and gain control.
- A `CaptureSessionManager` frame → `LKRTCVideoSource` bridge.

The iOS slice also ships `RTCCameraVideoCapturer`, but we keep our own capture.

## Not verified here (needs devices)

- **PiP and background with WebRTC audio running** on a real iPhone, including that the WebRTC session setup doesn't kill PiP's keep-alive. This is the first thing to check at the start of Phase 1/2.
- **AWDL:** `awdl0` exists on this Mac but had no address during the run (AWDL was idle), so no candidate could be gathered there. Whether libwebrtc uses AWDL's link-local IPv6 needs an iPhone↔Mac test with no shared Wi-Fi.
- **Android:** not run. Only the library choice is settled.
- **Real camera content:** synthetic frames compress far better than real video, so the bitrate numbers here are not representative.

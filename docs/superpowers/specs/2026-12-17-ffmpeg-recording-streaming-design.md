# Recording & streaming through an installed FFmpeg — design

## Intent

Let the Mac app (Cam2Mac) save the phone's video and microphone to a file and/or stream it, chosen with
checkboxes. The work is done by an `ffmpeg` the user installed themselves (e.g. `brew install ffmpeg`),
so the app ships no FFmpeg code and carries no LGPL obligations.

## Goals

- **Save to file:** MP4 (H.264 + AAC) in `~/Movies/Cam2Mac/`, one file per streaming session.
- **Stream, one destination at a time:**
  - **Local network (HLS):** the app serves `http://<mac>.local:8080/live.m3u8` to devices on the LAN.
  - **Streaming service (RTMP/RTMPS):** server URL + stream key (YouTube, Twitch, Facebook, custom).
- File and stream can be on together; one `ffmpeg` process feeds all enabled outputs.
- Starts on the phone's first frame, stops when the phone's stream ends. No separate record button.
- Records only the phone side (what Cam2Mac receives): the raw decoded frame, without the background
  effect. (My call: the effect is a meeting-camera feature; revisit if the user wants it recorded.)

## Non-goals

- Recording the meeting app's call (other participants) — that is screen capture, a different feature.
- Recording on the phones.
- Bundling FFmpeg, GStreamer support, several RTMP destinations at once, Low-Latency HLS.

## Anti-goals

- A broken or missing `ffmpeg` must never affect the virtual camera or virtual microphone.
- An RTMP failure must not stop the file recording.
- The stream key must not be stored in `UserDefaults` or logged.

## Constraints

- The Mac app is sandboxed (`ENABLE_APP_SANDBOX = YES`, macOS 26). Keep it sandboxed if possible: the user
  picks the `ffmpeg` binary once in an Open panel and the app keeps a security-scoped bookmark. Whether a
  sandboxed app can run a Homebrew `ffmpeg` (which loads dylibs from `/opt/homebrew/Cellar`) is **unverified**;
  the first task proves it. If it fails, stop and ask the user (fallback: turn the sandbox off, the app ships
  outside the App Store).
- Input from `MediaReceiver`: NV12 (`420f`, full range) IOSurface pixel buffers with row padding; audio
  48 kHz mono Int16 in 10 ms buffers, and none at all when the phone has no microphone permission.
- WebRTC may change frame size mid-stream (rare with `maintainResolution`).
- Required `ffmpeg` features: `h264_videotoolbox` encoder, `aac` encoder, `tee`, `hls`, `mp4`, `flv` muxers,
  `rtmp` (and `rtmps` for RTMPS URLs) protocol.

## Approaches considered

1. **Installed `ffmpeg` for all outputs (chosen by the user: "ffmpeg usage").** No bundled code, one pipeline,
   RTMP included. Costs: depends on the user's install; sandbox risk; ~90 MB/s raw video over a pipe at 1080p30.
2. Hybrid: file + HLS with `AVAssetWriter`, `ffmpeg` only for RTMP. Core features work without `ffmpeg`,
   but two encoders and two code paths.
3. HaishinKit (Swift RTMP library) + `AVAssetWriter`. No external install; a third-party dependency.

## Decided how

- Video to `ffmpeg` stdin as raw NV12 with wall-clock timestamps; audio to a named pipe as continuous
  48 kHz s16le mono, padded with silence when the phone sends none, so `ffmpeg` never stalls on audio.
- Encode in `ffmpeg` with `h264_videotoolbox` (hardware) + `aac`; outputs through the `tee` muxer,
  with `onfail=ignore` on the RTMP leg.
- MP4 written fragmented so a crash leaves a playable file.
- HLS segments go to a temporary folder in the app's container; a small HTTP server in the app serves them.
- Frame size change → finish the current session and start a new one (new file).
- Testable logic in a new local Swift package `Recording` (macOS), like `Media` and `Transport`.

## Left to the builder

Bitrates (start at 6 Mbps video, 128 kbps audio), HLS segment length (2 s, 6 in the list), UI wording,
exact error messages.

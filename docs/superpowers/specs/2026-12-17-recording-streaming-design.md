# Recording & streaming in Cam2Mac — design

## Intent

Let the Mac app (Cam2Mac) save and stream what the phone sends, chosen with checkboxes:

- **Save to file** — native (AVFoundation): the video **with the background effect**, plus the phone's audio.
- **Local network stream (HLS)** — native: the Mac serves `http://<mac>.local:8080/live.m3u8` to the LAN.
- **Stream with FFmpeg** — to any URL FFmpeg can push to: RTMP/RTMPS (YouTube, Twitch), RTP, SRT, UDP. FFmpeg
  runs one of two ways, the user's choice:
  - **Installed FFmpeg:** a binary the user installed (e.g. `brew install ffmpeg`).
  - **Docker:** an FFmpeg image run through Docker Desktop (default `jrottenberg/ffmpeg:9.1-alpine`, arm64 +
    amd64, 141 MB unpacked). Works because FFmpeg only copies already-encoded segments (`-c copy`), so the Linux
    build needs no Apple encoder.

Any combination can be on. The app ships no FFmpeg code.

## Goals

- One native H.264/AAC encode per phone stream feeds every enabled output ("encode once").
- Starts on the phone's first frame, stops when the phone's stream ends; no record button.
- File: `~/Movies/Cam2Mac/Cam2Mac-yyyy-MM-dd-HHmmss.mp4`, one per phone stream.
- Audio when the phone sends it; when it doesn't (no microphone permission), a silent track, so the file and
  streams stay continuous.

## Non-goals

- Recording the meeting app's call (other participants); recording on the phones.
- Bundling FFmpeg; GStreamer; several FFmpeg destinations at once; Low-Latency HLS; sub-second stream latency.
- Automatic reconnect of a failed FFmpeg stream within one phone stream (it retries on the next phone stream).

## Anti-goals

- A missing/broken `ffmpeg`, Docker Desktop not running, or a failing destination must never affect the virtual camera, the virtual
  microphone, the file or HLS.
- The FFmpeg URL often contains a stream key: keep it in the Keychain, never in `UserDefaults`, never logged.
- Never block WebRTC's decode/audio threads or the effect pipeline.

## Constraints

- Source video: `ServerManager`'s `processedFramePublisher` — the effect-processed frames the virtual camera
  gets: always 1280×720 `32BGRA` (`VirtualCameraConfiguration`), PTS on the host clock. Size never changes.
- Source audio: `MediaReceiver.onAudio` — 48 kHz mono Int16, 10 ms buffers, possibly none at all.
- The Mac app is sandboxed (macOS 26). Native outputs need only the Movies-folder entitlement. Running the
  user's `ffmpeg` from the sandbox (user picks the binary; app keeps a security-scoped bookmark) is
  **unverified** — a spike proves it before any FFmpeg code; if it fails, stop and ask the user whether to turn
  the sandbox off. The Docker way is even less likely to work sandboxed: the `docker` CLI talks to
  `~/.docker/run/docker.sock`, outside the app's container. The same spike checks it.
- Docker: Docker Desktop must be running (start takes seconds); the first run downloads the image; inside the
  container `127.0.0.1` is the container, so destinations on the Mac itself need `host.docker.internal`.
  Docker Desktop licensing (free for personal use and small companies) is the user's concern.
- Verified on 2026-12-17 on this Mac (Docker 28.5.1, arm64): a fragmented MP4 piped into
  `docker run --rm -i jrottenberg/ffmpeg:9.1-alpine -f mp4 -i pipe:0 -map 0 -c copy` reached the host as
  MPEG-TS over UDP (`0x47` sync bytes) and over RTP (`0x80`, payload type 33). Not yet verified from the
  sandboxed app.
- Stream latency is about 1–2 s (1 s segments) — accepted by the user.

## Approaches considered

1. **Encode once (chosen).** `AVAssetWriter` in fragmented-MP4 / HLS mode (`outputFileTypeProfile =
   .mpeg4AppleHLS`, 1 s segments) hands out an init segment and media segments. The same bytes are appended to
   the `.mp4` (init + segments is a valid fragmented MP4), written as HLS, and piped to `ffmpeg -c copy`.
   One hardware encoder; `ffmpeg` needs no encoders and little CPU. Cost: ~1–2 s stream latency.
2. FFmpeg encodes its own copy from raw frames: sub-second latency, but two encoders, ~110 MB/s raw pipe,
   A/V sync twice. Rejected by the user.
3. Everything through FFmpeg (earlier plan): file and HLS would depend on an install. Rejected by the user.

## Decided how

- Segment consumers: file appender, HLS playlist writer (+ small HTTP server in the app), FFmpeg forwarder.
- FFmpeg container chosen from the URL scheme: `rtmp`/`rtmps` → `flv`; `rtp` → `rtp_mpegts` (audio and video on
  one port); `srt`/`udp` → `mpegts`. Other schemes are rejected in the UI.
- FFmpeg command: `ffmpeg -hide_banner -loglevel warning -f mp4 -i pipe:0 -map 0 -c copy -f <format> <url>`.
  With Docker the same arguments follow `docker run --rm -i --name cam2mac-ffmpeg <image>` (the image's entrypoint
  is `ffmpeg`); before each run the app removes a leftover `cam2mac-ffmpeg` container (`docker rm -f`).
- Audio: a pump writes continuous 48 kHz audio on a 10 ms timer, using the phone's samples when queued and
  silence otherwise; its timestamps continue from the first video frame.
- Testable logic lives in a new local Swift package `Recording` (macOS), like `Media` and `Transport`.

## Left to the builder

Bitrates (start at 6 Mbps video, 128 kbps audio), HLS window (6 segments), UI wording, error messages.

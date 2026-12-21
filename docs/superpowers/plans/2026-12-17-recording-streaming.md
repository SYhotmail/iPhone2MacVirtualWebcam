# Recording & Streaming in Cam2Mac — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Checkboxes in Cam2Mac to save the phone's stream (with effects, with audio) to an MP4, serve it as local HLS, and push it through FFmpeg (installed binary or Docker image) to RTMP/RTMPS/RTP/SRT/UDP — all from one native encode.

**Architecture:** A new local Swift package `Recording` holds a `SegmentEncoder` (`AVAssetWriter` in fragmented-MP4/HLS mode, 1 s segments) fed with the effect-processed BGRA frames and silence-padded phone audio. Its init + media segments go to up to three `SegmentConsumer`s: `FileSegmentWriter`, `HLSPlaylistWriter` (+ `HLSServer`), `FFmpegForwarder` (`ffmpeg -f mp4 -i pipe:0 -c copy`, run directly or via `docker run -i`). The Mac app's `RecordingController` owns one session per phone stream; `ServerManager` feeds it; `ConnectView` gets a settings section.

**Tech Stack:** Swift 6, Swift Testing, AVFoundation (`AVAssetWriter`, `AVAssetWriterDelegate`), CoreMedia, Network.framework, Foundation `Process`, Security (Keychain), SwiftUI.

**Spec:** `docs/superpowers/specs/2026-12-17-recording-streaming-design.md`

## Global Constraints

- One encode per phone stream: H.264 1280×720, 6 Mbps, keyframe at least every 1 s; AAC 48 kHz mono 128 kbps; segment interval 1 s.
- Video source: effect-processed frames from `ServerManager.processedFramePublisher` (1280×720 `32BGRA`, host-clock PTS). Audio source: `MediaReceiver.onAudio`.
- File: `~/Movies/Cam2Mac/Cam2Mac-yyyy-MM-dd-HHmmss.mp4`. HLS: `http://<host>.local:8080/live.m3u8`, 6-segment window, old segments deleted.
- FFmpeg formats by scheme: `rtmp`/`rtmps` → `flv`; `rtp` → `rtp_mpegts`; `srt`/`udp` → `mpegts`; anything else is invalid.
- FFmpeg URL only in the Keychain (it may contain a stream key); never in `UserDefaults`, never logged unredacted.
- No output may block WebRTC threads or the effect pipeline; a failing output never stops the others or the virtual camera/microphone.
- FFmpeg runs as the user's installed binary or via Docker: `docker run --rm -i --name cam2mac-ffmpeg <image> <ffmpeg arguments>`, default image `jrottenberg/ffmpeg:9.1-alpine`. Destinations on the Mac itself need `host.docker.internal` under Docker (say so in the UI hint).
- Mac app stays sandboxed unless Task 7 fails — then stop and ask the user.
- `Recording` package: `swift-tools-version: 6.0`, `.macOS(.v15)`, no dependencies, Swift Testing.

## Review Focus

1. Phone without microphone permission (no audio at all) → file and streams still have a continuous silent AAC track. *(Task 3 `encodesSilenceWhenNoAudio`.)*
2. Phone vanishes mid-stream or the app quits → the MP4 written so far plays. *(Task 4 `truncatedFileStillPlays`; Task 6 calls `finish` on `stop()`.)*
3. `ffmpeg` missing/renamed/replaced by `brew upgrade`, or Docker Desktop not running / image not pulled → FFmpeg status says what to fix ("choose it again", "start Docker Desktop"); file and HLS keep working. *(Task 8 `probeOfMissingExecutableThrowsNotFound`, `dockerNotRunningIsReported`; Task 9 manual check.)*
4. Destination unreachable or `ffmpeg` exits early → forwarder stops writing (no `SIGPIPE` crash), status shows the last `ffmpeg` error with the key redacted. *(Task 8 `deadFFmpegDoesNotCrashAndReportsError`.)*
5. Consumer slower than segments (disk or pipe stalls) → the encoder never waits; the slow consumer's writes queue on its own queue. *(Task 4 `slowConsumerDoesNotBlockEncoder`.)*

---

### Task 1: `Recording` package, settings and stream targets

**Files:**
- Create: `Recording/Package.swift`, `Recording/Sources/Recording/RecordingSettings.swift`, `Recording/Sources/Recording/StreamTarget.swift`
- Test: `Recording/Tests/RecordingTests/StreamTargetTests.swift`, `Recording/Tests/RecordingTests/RecordingSettingsTests.swift`

**Interfaces:**
- Produces:
  - `public struct RecordingSettings: Codable, Equatable, Sendable { public var saveToFile: Bool; public var serveHLS: Bool; public var streamWithFFmpeg: Bool; public var isEnabled: Bool { get } }` — all off by default.
  - `public struct StreamTarget: Equatable, Sendable { public let url: URL; public let format: String; public init?(_ string: String); public var redacted: String }` — `format` per Global Constraints; `redacted` replaces the last path component of `rtmp`/`rtmps` URLs and any query with `****`.

- [ ] **Step 1: Failing tests:** `rtmpUsesFLV`, `rtmpsUsesFLV`, `rtpUsesRTPMPEGTS` (`rtp://192.168.1.5:5004`), `srtAndUDPUseMPEGTS`, `httpIsRejected` (→ `nil`), `garbageIsRejected`, `redactedHidesKey` (`rtmp://a.rtmp.youtube.com/live2/abcd-1234` → `rtmp://a.rtmp.youtube.com/live2/****`); `isEnabledWhenAnyOutputOn`, `codableRoundTrip`.
- [ ] **Step 2:** `cd Recording && swift test` → FAIL.
- [ ] **Step 3:** Create the package (library `Recording`, test target `RecordingTests`) and implement.
- [ ] **Step 4:** `swift test` → PASS.
- [ ] **Step 5:** `git add Recording && git commit -m "Add Recording package with settings and stream targets"`

---

### Task 2: Audio pump

**Files:** Create `Recording/Sources/Recording/AudioPump.swift`; Test `Recording/Tests/RecordingTests/AudioPumpTests.swift`

**Interfaces:**
- Produces: `public final class AudioPump: Sendable { public init(maximumFrames: Int = 24_000); public func enqueue(_ buffer: AVAudioPCMBuffer); public func take(frameCount: Int, presentationTime: CMTime) -> CMSampleBuffer? }` — returns a 48 kHz mono s16le LPCM sample buffer of exactly `frameCount` frames at `presentationTime`: queued samples first, then zeros. `enqueue` takes Int16 or Float32 at 48 kHz, ignores other rates (like `MicrophoneFeed`), drops oldest past `maximumFrames` (500 ms).

- [ ] **Step 1: Failing tests:** `takePadsWithSilence` (empty → 480 zero samples, PTS as given), `takeReturnsQueuedSamplesFirst` (`[1,2,3]` then `take(4)` → `[1,2,3,0]`), `convertsFloat` (`0.5` → `16383`…`16384`), `dropsOldestPastMaximum` (`maximumFrames: 4`, enqueue `1…6` → `[3,4,5,6]`), `ignoresOtherSampleRates`.
- [ ] **Step 2–4:** FAIL → implement (`OSAllocatedUnfairLock`, `CMBlockBuffer` + `CMAudioFormatDescription`) → PASS.
- [ ] **Step 5:** Commit `"Add silence-padding audio pump"`.

---

### Task 3: Segment encoder

**Files:** Create `Recording/Sources/Recording/SegmentEncoder.swift`, `Recording/Sources/Recording/MediaSegment.swift`; Test `Recording/Tests/RecordingTests/SegmentEncoderTests.swift`, `Recording/Tests/RecordingTests/TestMedia.swift`

**Interfaces:**
- Consumes: `AudioPump`.
- Produces:
  - `public struct MediaSegment: Sendable { public enum Kind: Sendable { case initialization, media }; public let kind: Kind; public let data: Data; public let duration: Double? /* seconds, media only */ }`
  - `public protocol SegmentConsumer: AnyObject, Sendable { func receive(_ segment: MediaSegment); func finish() async }`
  - `public final class SegmentEncoder: NSObject, @unchecked Sendable { public init(consumers: [SegmentConsumer]); public func appendVideo(_ sampleBuffer: CMSampleBuffer); public func appendAudio(_ buffer: AVAudioPCMBuffer); public func finish() async }`
- Behaviour: `AVAssetWriter(contentType: .mpeg4Movie)`, `outputFileTypeProfile = .mpeg4AppleHLS`, `preferredOutputSegmentInterval = 1 s`, `initialSegmentStartTime` = first video PTS, delegate `assetWriter(_:didOutputSegmentData:segmentType:segmentReport:)` → `MediaSegment` to every consumer. Inputs `expectsMediaDataInRealTime = true`; video settings per Global Constraints (`AVVideoMaxKeyFrameIntervalDurationKey: 1`). Session starts at the first video frame; a 10 ms `DispatchSourceTimer` then appends `AudioPump.take(480, pts)` with PTS counting from the first video PTS. A frame is dropped (not waited for) when `isReadyForMoreMediaData` is false. `finish` stops the timer, `markAsFinished`, `finishWriting`, then awaits each consumer's `finish`.
- `TestMedia`: `static func bgraFrame(pts: CMTime) -> CMSampleBuffer` (1280×720, solid colour), `static func tone(frames: Int) -> AVAudioPCMBuffer` (48 kHz Int16), and `final class CollectingConsumer: SegmentConsumer` storing segments.

- [ ] **Step 1: Failing tests** (`.timeLimit(.minutes(1))`; feed 3 s of frames at 30 fps with `pts` = host time, in real time):
  - `firstSegmentIsInitializationThenMedia`: first kind `.initialization`, then ≥ 2 `.media`, each `duration` ≤ 1.1.
  - `concatenatedSegmentsAreAPlayableMovie`: write init + media to a temp `.mp4`; `AVURLAsset` loads 1 video track (`avc1`, 1280×720) and 1 audio track (`aac`), duration 2.5–3.5 s.
  - `encodesSilenceWhenNoAudio`: no `appendAudio` → still 1 audio track with duration within 0.2 s of video.
- [ ] **Step 2–4:** FAIL → implement → PASS.
- [ ] **Step 5:** Commit `"Encode once into fragmented MP4 segments"`.

---

### Task 4: File and HLS segment writers

**Files:** Create `Recording/Sources/Recording/FileSegmentWriter.swift`, `Recording/Sources/Recording/HLSPlaylistWriter.swift`; Test `Recording/Tests/RecordingTests/SegmentWriterTests.swift`

**Interfaces:**
- Consumes: `MediaSegment`, `SegmentConsumer`, `SegmentEncoder`, `TestMedia`.
- Produces:
  - `public final class FileSegmentWriter: SegmentConsumer { public init(fileURL: URL) throws; public var onError: (@Sendable (Error) -> Void)? }` — appends every segment in order on its own serial queue; creates the parent folder.
  - `public final class HLSPlaylistWriter: SegmentConsumer { public init(directory: URL, windowSize: Int = 6) throws }` — writes `init.mp4`, `segment-<n>.m4s`, and atomically rewrites `live.m3u8`: `#EXTM3U`, `#EXT-X-VERSION:7`, `#EXT-X-TARGETDURATION:<ceil max duration>`, `#EXT-X-MEDIA-SEQUENCE:<first n in window>`, `#EXT-X-MAP:URI="init.mp4"`, `#EXTINF:<duration>,` + name per segment; deletes segments leaving the window; `finish` appends `#EXT-X-ENDLIST`.

- [ ] **Step 1: Failing tests:** `fileWriterAppendsInOrder` (3 fake segments → file bytes = concatenation); `truncatedFileStillPlays` (real encoder 3 s, copy the file *before* `finish`, `AVURLAsset` loads ≥ 1 s duration); `playlistSlidesWindow` (8 fake media segments, window 6 → media sequence 2, 6 `#EXTINF`, `segment-0.m4s` and `segment-1.m4s` deleted); `playlistEndsOnFinish`; `slowConsumerDoesNotBlockEncoder` (a consumer whose `receive` sleeps 2 s; encoder `appendVideo` calls for 3 s of frames return in < 3.5 s total).
- [ ] **Step 2–4:** FAIL → implement → PASS.
- [ ] **Step 5:** Commit `"Write segments to an MP4 file and an HLS playlist"`.

---

### Task 5: HLS HTTP server

**Files:** Create `Recording/Sources/Recording/HLSServer.swift`; Test `Recording/Tests/RecordingTests/HLSServerTests.swift`

**Interfaces:**
- Produces: `public final class HLSServer: @unchecked Sendable { public init(directory: URL, port: UInt16 = 8080); public func start() throws; public func stop() }` — HTTP/1.1 on `NWListener` (TCP), `GET /<name>` only, `Connection: close`, `Cache-Control: no-cache`. Types: `.m3u8` → `application/vnd.apple.mpegurl`, `.m4s` → `video/iso.segment`, `.mp4` → `video/mp4`. Names with `/` or `..`, a missing file → 404; other methods → 405. Request parsing accumulates until `\r\n\r\n` (partial reads safe).

- [ ] **Step 1: Failing tests** (random port 41000…48999, `URLSession`): `servesPlaylistWithType`, `servesSegmentWithType`, `missingFileIs404`, `pathTraversalIs404` (`/..%2Fsecret`), `postIs405`, `startOnBusyPortThrows`.
- [ ] **Step 2–4:** FAIL → implement → PASS.
- [ ] **Step 5:** Commit `"Serve HLS over HTTP"`.

---

### Task 6: Native recording and HLS in the Mac app

**Files:**
- Create: `FrontCameraContinuation/TCPServer/Model/RecordingController.swift`
- Modify: `FrontCameraContinuation/TCPServer/Model/ServerManager.swift`, `FrontCameraContinuation/TCPServer/ViewModel/ConnectViewModel.swift`, `FrontCameraContinuation/TCPServer/View/MainView/ConnectView.swift`, `FrontCameraContinuation/TCPServer/TCPServer.entitlements` (`com.apple.security.assets.movies.read-write` = true), `FrontCameraContinuation/FrontCameraContinuation.xcodeproj/project.pbxproj` (add `../Recording` local package and its product to the Cam2Mac target, like `../Media`)

**Interfaces:**
- Consumes: Tasks 1–5.
- Produces:
  - `final class RecordingController: @unchecked Sendable` — `var settings: RecordingSettings` (JSON in `UserDefaults` key `macRecordingSettings`), `func videoFrame(_ sampleBuffer: CMSampleBuffer)`, `func audio(_ buffer: AVAudioPCMBuffer)`, `func streamEnded() async`, `var statusPublisher: AnyPublisher<RecordingStatus, Never>`, `var hlsURL: String?` (`http://<Host.current().localizedName-based .local name>:8080/live.m3u8`).
  - `struct RecordingStatus: Equatable { var fileURL: URL?; var isServingHLS: Bool; var ffmpeg: FFmpegStatus? ; var error: String? }` with `enum FFmpegStatus: Equatable { case streaming(String /* redacted URL */); case unavailable(String); case failed(String) }` (FFmpeg cases used from Task 9).
- Behaviour: first frame with `settings.isEnabled` → build consumers for enabled native outputs (HLS folder `temporaryDirectory/hls`, start `HLSServer`) and a `SegmentEncoder`. Settings changes apply from the next phone stream. `streamEnded` → `finish`, stop `HLSServer`, delete the HLS folder. Errors become `status.error`; nothing throws into `ServerManager`.
- `ServerManager`: owns a `RecordingController`; feeds `videoFrame` from `drainLatestDecodedFrames()` right after `processedFramePublisher.send`, `audio` from `onAudio`, and calls `streamEnded()` in `handleStreamUnavailable()` and `stop()`.
- UI (new section after "Background Effect", same style; FFmpeg row added in Task 9):

```
Recording & Streaming
 [x] Save to file (with effects)                       [Show in Finder]
 [x] Local network stream (HLS)  http://my-mac.local:8080/live.m3u8  [Copy]
 ● Recording — Cam2Mac-2026-12-17-101500.mp4 · HLS on
 Changes apply from the next phone connection.
```

- [ ] **Step 1:** Add the package reference and entitlement; implement `RecordingController` and the `ServerManager` calls.
- [ ] **Step 2:** View model properties `saveToFile`, `serveHLS`, `recordingStatus`, `hlsURL`, `revealRecordings()`, `copyHLSURL()`; the section in `ConnectView`.
- [ ] **Step 3:** `xcodebuild -project FrontCameraContinuation/FrontCameraContinuation.xcodeproj -scheme Cam2Mac -configuration Debug build` → `BUILD SUCCEEDED`; `cd Recording && swift test` → PASS.
- [ ] **Step 4: Manual check with the user** (needs a phone): both boxes on, blur effect on, stream 15 s → MP4 in `~/Movies/Cam2Mac` plays in QuickTime with blur and sound; HLS URL plays in Safari on another device; disconnect the phone mid-stream → file still plays.
- [ ] **Step 5:** Commit `"Save to file and serve HLS from Cam2Mac"`.

---

### Task 7: Sandbox spike for FFmpeg (throwaway)

**Files:** Modify `FrontCameraContinuation/TCPServer/TCPServer.entitlements` (keep: `com.apple.security.files.bookmarks.app-scope` = true); temporary debug button in `ConnectView.swift` + code in `ConnectViewModel.swift` (revert).

- [ ] **Step 1:** If `which ffmpeg` finds nothing, ask the user to run `brew install ffmpeg` (don't install it yourself). Docker Desktop and `jrottenberg/ffmpeg:9.1-alpine` are already on this Mac (pulled 2026-12-17).
- [ ] **Step 2:** Temporary button: `NSOpenPanel` at `/opt/homebrew/bin` → save an app-scoped security bookmark → resolve → `startAccessingSecurityScopedResource()` → run with `Process`: (a) `ffmpeg -hide_banner -version`; (b) pipe the MP4 written by Task 6's check into `ffmpeg -hide_banner -f mp4 -i pipe:0 -map 0 -c copy -f rtp_mpegts rtp://127.0.0.1:5004` while `ffplay rtp://127.0.0.1:5004` or VLC listens. Then repeat (a) and (b) as `docker run --rm -i jrottenberg/ffmpeg:9.1-alpine …` with `/usr/local/bin/docker` chosen the same way and `rtp://host.docker.internal:5004`. Log exit status and stderr of all four.
- [ ] **Step 3:** Build, ask the user to run the app and press the button (or launch it yourself if possible); read the log. Expected: all exit 0 and the RTP stream plays both times.
- [ ] **Step 4:** If a sandbox denial shows for either way (for Docker, typically `Cannot connect to the Docker daemon` or `permission denied` on `docker.sock`) (`Operation not permitted`, `dyld: Library not loaded`, `deny(1)` in Console) — **stop, report the log to the user and ask whether to turn the app sandbox off.** Don't continue without an answer.
- [ ] **Step 5:** Revert the temporary code, keep the entitlement, add the finding to the spec's Constraints, commit both by path: `"Allow app-scoped bookmarks for the FFmpeg binary"`.

---

### Task 8: FFmpeg probe and forwarder

**Files:** Create `Recording/Sources/Recording/FFmpegProbe.swift`, `Recording/Sources/Recording/FFmpegForwarder.swift`; Test `Recording/Tests/RecordingTests/FFmpegProbeTests.swift`, `Recording/Tests/RecordingTests/FFmpegForwarderTests.swift`

**Interfaces:**
- Consumes: `StreamTarget`, `SegmentConsumer`, `MediaSegment`, `SegmentEncoder`, `TestMedia`.
- Produces:
  - `public struct FFmpegCapabilities: Equatable, Sendable { public let version: String; public let demuxers: Set<String>; public let muxers: Set<String>; public let protocols: Set<String>; public func missing(for target: StreamTarget) -> [String] }` — needs demuxer `mov,mp4,m4a,3gp,3g2,mj2` (match the `mov` entry), muxer `target.format`, protocols `pipe` and `target.url.scheme`.
  - `public enum FFmpegRunner: Codable, Equatable, Sendable { case executable(URL); case docker(dockerURL: URL, image: String); public static let defaultDockerImage = "jrottenberg/ffmpeg:9.1-alpine"; public func launch(_ ffmpegArguments: [String], interactive: Bool) -> (executableURL: URL, arguments: [String]) }` — `.executable` → the binary with the arguments; `.docker` → `docker run --rm [-i] [--name cam2mac-ffmpeg] <image> <arguments>` (`-i` and `--name` only when `interactive`, i.e. for the forwarder, not for probes); `public func removeLeftoverContainer() async` runs `docker rm -f cam2mac-ffmpeg` for `.docker`, nothing otherwise.
  - `public enum FFmpegProbe { public static func parse(version: String, demuxers: String, muxers: String, protocols: String) -> FFmpegCapabilities; public static func probe(_ runner: FFmpegRunner) async throws(FFmpegProbeError) -> FFmpegCapabilities }` — runs `-hide_banner -version`, `-demuxers`, `-muxers`, `-protocols` through `runner.launch(_, interactive: false)`.
  - `public enum FFmpegProbeError: Error, Equatable { case notFound; case dockerNotRunning; case imageUnavailable(String); case notRunnable(String) }` — Docker's `Cannot connect to the Docker daemon` → `.dockerNotRunning`; `Unable to find image`/`pull access denied` → `.imageUnavailable`. The first probe may pull the image (allow 2 minutes).
  - `public final class FFmpegForwarder: SegmentConsumer { public init(runner: FFmpegRunner, target: StreamTarget, onExit: @escaping @Sendable (FFmpegExit) -> Void) async throws }` — calls `removeLeftoverContainer()`, then launches `-hide_banner -loglevel warning -f mp4 -i pipe:0 -map 0 -c copy -f <format> <url>` via `runner.launch(_, interactive: true)`; no `-re` (the input is live); writes segments to stdin on its own queue; stops writing after a write error; `finish` closes stdin, waits ≤ 5 s, then terminates (and for Docker runs `removeLeftoverContainer()`).
  - `public struct FFmpegExit: Equatable, Sendable { public let status: Int32; public let lastErrorLines: [String] /* ≤ 20, URL redacted */; public let wasRequested: Bool }`
- `FFmpegTestSupport.runners: [FFmpegRunner]` — `.executable` for the first existing of `/opt/homebrew/bin/ffmpeg`, `/usr/local/bin/ffmpeg`, plus `.docker(/usr/local/bin/docker, defaultDockerImage)` when `docker info` succeeds. FFmpeg tests are parameterized over `runners` (`@Test(arguments:)`) and skipped when it is empty. Under Docker, UDP/RTP test destinations use `host.docker.internal`.
- Ignore `SIGPIPE` process-wide once (`signal(SIGPIPE, SIG_IGN)`) so a dead `ffmpeg` can't kill the app.

- [ ] **Step 1: Failing tests:** `parseFindsEverything` / `parseReportsMissingRTPMuxer` (fixture strings in the real `ffmpeg -muxers` line format, e.g. `  E  rtp_mpegts`, and `-demuxers` ` D   mov,mp4,m4a,3gp,3g2,mj2`); `dockerLaunchArguments` (`.docker(/d, "img").launch(["-version"], interactive: true)` → `/d` with `["run","--rm","-i","--name","cam2mac-ffmpeg","img","-version"]`; non-interactive → `["run","--rm","img","-version"]`); `probeOfMissingExecutableThrowsNotFound`; `probeOfNonFFmpegThrowsNotRunnable` (temp script `exit 3`); `dockerNotRunningIsReported` (temp script standing in for `docker` that prints `Cannot connect to the Docker daemon at unix:///x/docker.sock` to stderr and exits 1 → `.dockerNotRunning`); for each runner: `forwardsMPEGTSOverUDP` (encoder 3 s → forwarder to `udp://127.0.0.1:<port>`; an `NWListener` UDP receives datagrams starting with `0x47`), `forwardsRTP` (`rtp://127.0.0.1:<port>` → datagrams with first byte `0x80` and payload type 33), `deadFFmpegDoesNotCrashAndReportsError` (target `rtmp://127.0.0.1:1/live/SECRET` → `onExit` with `status != 0`, `lastErrorLines` non-empty and free of `SECRET`; later `receive` calls don't crash).
- [ ] **Step 2:** Run → FAIL. Report which runners the FFmpeg tests ran with; with no runner they are skipped — report them as skipped, not passed.
- [ ] **Step 3:** Implement. **Step 4:** Run → PASS.
- [ ] **Step 5:** Commit `"Forward encoded segments through FFmpeg, installed or in Docker"`.

---

### Task 9: FFmpeg streaming in the Mac app

**Files:**
- Create: `FrontCameraContinuation/TCPServer/Model/FFmpegLocationStore.swift`, `FrontCameraContinuation/TCPServer/Model/StreamURLStore.swift`
- Modify: `RecordingController.swift`, `ConnectViewModel.swift`, `ConnectView.swift`

**Interfaces:**
- Consumes: Tasks 1, 6, 8.
- Produces:
  - `enum FFmpegLocationStore { static func save(_ url: URL, key: String) throws; static func resolve(key: String) -> URL? }` — app-scoped bookmarks in `UserDefaults` keys `macFFmpegBookmark` (the ffmpeg binary) and `macDockerBookmark` (the `docker` CLI, default suggestion `/usr/local/bin/docker`); `resolve` starts security-scoped access and refreshes stale bookmarks. The runner kind and Docker image are stored in `RecordingSettings` (add `ffmpegRunnerKind: .installed | .docker`, `dockerImage: String` defaulting to `FFmpegRunner.defaultDockerImage`).
  - `enum StreamURLStore { static func load() -> String?; static func save(_ url: String?) }` — Keychain generic password, service `by.sy.TCPServer.ffmpeg-url`.
  - View model: `streamWithFFmpeg`, `ffmpegRunnerKind`, `dockerImage`, `ffmpegDescription` (version, "Not chosen", or the probe error such as "Docker Desktop isn't running"), `ffmpegMissing: [String]`, `streamURL` (validated with `StreamTarget`), `chooseFFmpeg()`, `chooseDocker()`, `checkFFmpeg()` (re-probe, e.g. after starting Docker).
- Behaviour: on session start with `streamWithFFmpeg`, resolve + probe (cached per app run and per binary); missing features or invalid URL → `.unavailable(...)`, other outputs continue; else add an `FFmpegForwarder` consumer; `onExit` while not requested → `.failed(lastErrorLines.last)`.
- UI row added to the section:

```
 [x] Stream with FFmpeg
       Run with: (•) Installed FFmpeg  [Choose…]   ( ) Docker  image [jrottenberg/ffmpeg:9.1-alpine]
       FFmpeg: ffmpeg version 9.1                    [Check again]
       URL: [rtmp://a.rtmp.youtube.com/live2/••••]  rtmp · rtmps · rtp · srt · udp
 ● Recording — … · HLS on · FFmpeg → rtmp://a.rtmp.youtube.com/live2/****
```
The FFmpeg checkbox is disabled until the chosen runner probes usable; under Docker the URL hint adds "use host.docker.internal for this Mac"; the URL field is a `SecureField`-style field with a reveal toggle.

- [ ] **Step 1:** Implement the stores, controller changes and UI.
- [ ] **Step 2:** Build → `BUILD SUCCEEDED`; `cd Recording && swift test` → PASS.
- [ ] **Step 3: Manual check with the user:** with each runner, RTP to `rtp://<other device>:5004` plays in VLC; quit Docker Desktop → status "Docker Desktop isn't running", file and HLS keep recording; RTMP with a wrong key → status shows the error, the file still records; rename the ffmpeg binary → "choose it again", camera, file and HLS keep working.
- [ ] **Step 4:** Commit `"Stream through FFmpeg, installed or in Docker, from Cam2Mac"`.

---

### Task 10: Docs

**Files:** Modify `AGENTS.md` (Main pieces: `Recording`; a short "Recording" section: encode once with `AVAssetWriter` fMP4 segments, consumers, effect frames as source, silence-padded audio, FFmpeg `-c copy` by scheme, installed binary or Docker image, bookmarks + Keychain, `cd Recording && swift test` runs FFmpeg tests with every available runner and skips them when none is), `README.md` (user-facing: the three checkboxes, where files go, the HLS URL, installing FFmpeg or using Docker Desktop with the default image, `host.docker.internal`, and supported URL schemes).

- [ ] **Step 1:** Edit both. **Step 2:** Commit `"Document recording and streaming"`.

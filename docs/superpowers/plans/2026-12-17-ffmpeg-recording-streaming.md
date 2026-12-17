# Recording & Streaming through an installed FFmpeg — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Cam2Mac on the Mac can save the phone's video + microphone to an MP4 and/or stream it (local HLS or RTMP/RTMPS), chosen with checkboxes, using an `ffmpeg` the user installed.

**Architecture:** A new local Swift package `Recording` holds everything testable: settings, `ffmpeg` argument building, capability probing, NV12 packing, a silence-padding audio pump, the `ffmpeg` process session and a tiny HLS HTTP server. The Mac app adds a `RecordingController` that `ServerManager` feeds from `MediaReceiver`'s `onFrame`/`onAudio`, plus a settings section in `ConnectView`. One `ffmpeg` process per phone stream: raw NV12 on stdin, s16le audio on a named pipe, `h264_videotoolbox` + `aac`, `tee` muxer to all enabled outputs.

**Tech Stack:** Swift 6, Swift Testing, Foundation `Process`, Network.framework (`NWListener`), CoreVideo, AVFAudio, Security (Keychain), SwiftUI.

**Spec:** `docs/superpowers/specs/2026-12-17-ffmpeg-recording-streaming-design.md`

## Global Constraints

- The app ships no FFmpeg code; it runs the binary the user picked.
- Mac app stays sandboxed unless Task 1 fails — then stop and ask the user.
- Output folder: `~/Movies/Cam2Mac/`, file name `Cam2Mac-yyyy-MM-dd-HHmmss.mp4`.
- HLS: `http://<host>.local:8080/live.m3u8`, segments 2 s, 6 in the playlist, old segments deleted.
- Encoding: `h264_videotoolbox`, 6 Mbps, GOP 60, `-realtime 1`; `aac` 128 kbps, 48 kHz mono.
- Input audio: 48 kHz mono s16le, continuous (silence-padded).
- Stream key only in the Keychain; never in `UserDefaults`, never logged, redacted in any argument logging.
- A missing/broken `ffmpeg` or failed RTMP must never affect the virtual camera or microphone; RTMP failure must not stop the file.
- Never block WebRTC's decode or audio threads.
- `Recording` package: `swift-tools-version: 6.0`, `.macOS(.v15)`, Swift Testing.

## Review Focus

1. `ffmpeg` missing, moved, or replaced by `brew upgrade` (bookmark stale) → status says "FFmpeg not available — choose it again", streaming to the virtual camera continues. *(Task 5 test `probeOfMissingExecutableThrowsNotFound`, Task 8 manual check.)*
2. RTMP server unreachable or wrong key → MP4 still finishes and plays; status shows the stream error. *(Task 2 test `rtmpLegIgnoresFailure`, Task 6 test `fileSurvivesUnreachableRTMP`.)*
3. Phone without microphone permission (no audio buffers at all) → recording runs, file has a silent audio track, `ffmpeg` never stalls. *(Task 4 `takePadsWithSilence`, Task 6 `recordsWithoutAnyAudio`.)*
4. Phone vanishes mid-stream or app quits → MP4 is playable (fragmented). *(Task 2 `mp4LegIsFragmented`, Task 6 `finishProducesPlayableFile`, Task 8 calls `finish` on stop.)*
5. `ffmpeg` slower than incoming frames (pipe full) → frames dropped, caller never blocks. *(Task 6 `appendVideoNeverBlocks`.)*

---

### Task 1: Sandbox feasibility spike (throwaway)

Proves the whole design. Nothing from it is kept except the entitlement keys and the finding.

**Files:**
- Modify: `FrontCameraContinuation/TCPServer/TCPServer.entitlements` (keep)
- Temporary: a debug button in `FrontCameraContinuation/TCPServer/View/MainView/ConnectView.swift` + code in `ConnectViewModel.swift` (revert)

- [ ] **Step 1:** If `which ffmpeg` finds nothing, ask the user to run `brew install ffmpeg` (don't install it yourself).
- [ ] **Step 2:** Add to `TCPServer.entitlements`: `com.apple.security.files.bookmarks.app-scope` = true, `com.apple.security.assets.movies.read-write` = true.
- [ ] **Step 3:** Temporary button "FFmpeg spike": `NSOpenPanel` (directory `/opt/homebrew/bin`, `canChooseFiles`, `treatsFilePackagesAsDirectories`), save an app-scoped security bookmark, resolve it, `startAccessingSecurityScopedResource()`, then run with `Process`:
  1. `ffmpeg -hide_banner -version`
  2. `mkfifo` at `FileManager.default.temporaryDirectory/spike.pcm`; write 2 s of zero s16le from the app on a background thread while running `ffmpeg -y -f lavfi -i testsrc=size=1280x720:rate=30 -f s16le -ar 48000 -ac 1 -i <fifo> -t 2 -c:v h264_videotoolbox -c:a aac ~/Movies/Cam2Mac/spike.mp4`
  Print exit status and stderr.
- [ ] **Step 4:** Build (`xcodebuild -project FrontCameraContinuation/FrontCameraContinuation.xcodeproj -scheme Cam2Mac -configuration Debug build`), ask the user to run the app and press the button (or run it yourself if you can launch it), read the log.
  Expected: exit status 0 for both, `spike.mp4` plays in QuickTime.
- [ ] **Step 5:** If either fails with a sandbox denial (`Operation not permitted`, `dyld: Library not loaded`, `deny(1)` in Console), **stop and report to the user**, with the log, and ask whether to turn the app sandbox off. Do not continue without an answer.
- [ ] **Step 6:** Revert the temporary code (`git checkout -- FrontCameraContinuation/TCPServer/View FrontCameraContinuation/TCPServer/ViewModel`), keep the entitlements, delete `spike.mp4`, append the result (works / what failed) to the spec under "Constraints".
- [ ] **Step 7:** Commit entitlements + spec: `git commit -m "Allow bookmarks and the Movies folder for FFmpeg recording" -- FrontCameraContinuation/TCPServer/TCPServer.entitlements docs/superpowers/specs/2026-12-17-ffmpeg-recording-streaming-design.md`

---

### Task 2: `Recording` package, settings and `ffmpeg` arguments

**Files:**
- Create: `Recording/Package.swift`, `Recording/Sources/Recording/RecordingSettings.swift`, `Recording/Sources/Recording/FFmpegArguments.swift`
- Test: `Recording/Tests/RecordingTests/FFmpegArgumentsTests.swift`, `Recording/Tests/RecordingTests/RecordingSettingsTests.swift`

**Interfaces:**
- Produces:
  - `public struct RecordingSettings: Codable, Equatable, Sendable { public var saveToFile: Bool; public var stream: StreamDestination?; public var isEnabled: Bool { get } }` — `isEnabled` = `saveToFile || stream != nil`. Default: everything off.
  - `public enum StreamDestination: Codable, Equatable, Sendable { case localHLS; case rtmp(serverURL: String) }`
  - `public struct RecordingOutputs: Equatable, Sendable { public var fileURL: URL?; public var hlsPlaylistURL: URL?; public var rtmpURL: URL? }` — `rtmpURL` already includes the key as last path component.
  - `public enum FFmpegArguments { public static func make(width: Int, height: Int, audioPipePath: String, outputs: RecordingOutputs) -> [String]; public static func redacted(_ arguments: [String]) -> [String] }`

- [ ] **Step 1: Write failing tests** (Swift Testing, `@Suite("FFmpeg arguments")`):
  - `videoInputIsRawNV12FromStdin`: args contain, in order, `-f rawvideo -pix_fmt nv12 -color_range pc -video_size 1920x1080 -use_wallclock_as_timestamps 1 -i pipe:0`.
  - `audioInputIsS16LEFromPipe`: contains `-f s16le -ar 48000 -ac 1 -i /tmp/a.pcm`.
  - `encodesWithVideoToolboxAndAAC`: contains `-c:v h264_videotoolbox -b:v 6M -g 60 -realtime 1 -c:a aac -b:a 128k -map 0:v -map 1:a -f tee`.
  - `mp4LegIsFragmented`: last arg contains `[f=mp4:movflags=+frag_keyframe+empty_moov+default_base_moof]/x/a.mp4`.
  - `hlsLeg`: contains `[f=hls:hls_time=2:hls_list_size=6:hls_flags=delete_segments]/h/live.m3u8`.
  - `rtmpLegIgnoresFailure`: contains `[f=flv:onfail=ignore]rtmp://a.example/live2/KEY`.
  - `onlyEnabledLegsAppearJoinedByPipe`: file + RTMP → exactly two legs separated by `|`.
  - `redactedHidesStreamKey`: `redacted(...)` last arg contains `rtmp://a.example/live2/****`, not `KEY`.
  - `RecordingSettingsTests.isEnabled`: off/off → false; file only → true; `.localHLS` only → true. `codableRoundTrip` for `.rtmp(serverURL:)`.
- [ ] **Step 2:** `cd Recording && swift test` → FAIL (types missing).
- [ ] **Step 3:** Create `Package.swift` (library `Recording`, target `Recording`, test target `RecordingTests`, no dependencies) and implement the types. Tee leg values containing `|`, `[`, `]` or `:` in paths must be escaped per FFmpeg's tee rules (backslash) — add test `pathWithColonIsEscaped`.
- [ ] **Step 4:** `swift test` → PASS.
- [ ] **Step 5:** Commit: `git add Recording && git commit -m "Add Recording package with FFmpeg argument builder"`

---

### Task 3: NV12 packer

**Files:** Create `Recording/Sources/Recording/NV12Packer.swift`; Test `Recording/Tests/RecordingTests/NV12PackerTests.swift`

**Interfaces:**
- Produces: `public enum NV12Packer { public static func pack(_ pixelBuffer: CVPixelBuffer) -> Data? }` — tightly packed Y plane (`width*height` bytes) then UV plane (`width*height/2`), row padding removed; `nil` for any format other than `420f`/`420v`.

- [ ] **Step 1: Failing tests:**
  - `stripsRowPadding`: create a 4×2 `420f` buffer with `kCVPixelBufferBytesPerRowAlignmentKey: 64`, fill Y with 1…8 and UV with 100…103; `pack` returns `[1…8, 100…103]` (12 bytes).
  - `rejectsBGRA`: 4×2 `32BGRA` → `nil`.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement (lock base address read-only, copy row by row). **Step 4:** Run → PASS.
- [ ] **Step 5:** Commit `"Pack NV12 frames for FFmpeg"`.

---

### Task 4: Audio pump

**Files:** Create `Recording/Sources/Recording/AudioPump.swift`; Test `Recording/Tests/RecordingTests/AudioPumpTests.swift`

**Interfaces:**
- Produces: `public final class AudioPump: Sendable { public init(maximumFrames: Int = 24_000); public func enqueue(_ buffer: AVAudioPCMBuffer); public func take(frameCount: Int) -> Data }` — 48 kHz mono s16le little-endian. `take` returns exactly `frameCount*2` bytes: queued samples first, zero-padded. `enqueue` accepts Int16 or Float32 buffers at 48 kHz (ignores other rates, like `MicrophoneFeed`), drops the oldest samples above `maximumFrames` (500 ms).

- [ ] **Step 1: Failing tests:** `takePadsWithSilence` (empty pump, `take(480)` → 960 zero bytes); `takeReturnsQueuedSamplesFirst` (enqueue Int16 `[1,2,3]`, `take(4)` → `[1,2,3,0]` as Int16 LE); `convertsFloat` (Float `0.5` → Int16 `16383` or `16384`); `dropsOldestPastMaximum` (`maximumFrames: 4`, enqueue `[1…6]`, `take(4)` → `[3,4,5,6]`); `ignoresOtherSampleRates` (44.1 kHz → `take(1)` is zero).
- [ ] **Step 2–4:** FAIL → implement with `OSAllocatedUnfairLock` → PASS.
- [ ] **Step 5:** Commit `"Add silence-padding audio pump for FFmpeg"`.

---

### Task 5: FFmpeg probe

**Files:** Create `Recording/Sources/Recording/FFmpegProbe.swift`; Test `Recording/Tests/RecordingTests/FFmpegProbeTests.swift`

**Interfaces:**
- Produces:
  - `public struct FFmpegCapabilities: Equatable, Sendable { public let version: String; public let missing: [String] /* e.g. ["encoder h264_videotoolbox", "protocol rtmps"] */; public var isUsable: Bool { missing.isEmpty } }`
  - `public enum FFmpegProbe { public static func parse(version: String, encoders: String, muxers: String, protocols: String) -> FFmpegCapabilities; public static func probe(executableURL: URL) async throws(FFmpegProbeError) -> FFmpegCapabilities }`
  - `public enum FFmpegProbeError: Error, Equatable { case notFound; case notRunnable(String) }`
- Required: encoders `h264_videotoolbox`, `aac`; muxers `tee`, `hls`, `mp4`, `flv`; protocols `rtmp`, `rtmps`, `pipe`, `file`. `probe` runs `-hide_banner -version`, `-encoders`, `-muxers`, `-protocols`.

- [ ] **Step 1: Failing tests:** `parseFindsEverything` and `parseReportsMissingRTMPS` with short fixture strings shaped like real `ffmpeg` output (copy the line format of `ffmpeg -encoders`: ` V....D h264_videotoolbox    VideoToolbox H.264 Encoder`; `-protocols` lists names under `Input:`/`Output:`); `probeOfMissingExecutableThrowsNotFound` (`/nonexistent/ffmpeg`); `probeOfNonFFmpegThrowsNotRunnable` (write a temp shell script `exit 3`, chmod +x).
- [ ] **Step 2–4:** FAIL → implement (version = first line of `-version`) → PASS.
- [ ] **Step 5:** Commit `"Probe an installed FFmpeg for required features"`.

---

### Task 6: FFmpeg session

**Files:** Create `Recording/Sources/Recording/FFmpegSession.swift`; Test `Recording/Tests/RecordingTests/FFmpegSessionTests.swift`, `Recording/Tests/RecordingTests/FFmpegTestSupport.swift`

**Interfaces:**
- Consumes: `FFmpegArguments.make`, `NV12Packer.pack`, `AudioPump`.
- Produces:
  - `public final class FFmpegSession: @unchecked Sendable`
  - `public init(executableURL: URL, width: Int, height: Int, outputs: RecordingOutputs, workingDirectory: URL, onExit: @escaping @Sendable (FFmpegExit) -> Void)`
  - `public func start() throws` — creates the FIFO in `workingDirectory`, launches the process, starts a 10 ms `DispatchSourceTimer` that writes `AudioPump.take` for the elapsed host time (so audio is real-time continuous).
  - `public func appendVideo(_ pixelBuffer: CVPixelBuffer)` — packs and hands to a serial write queue; **drops** the frame if a write is still in flight; increments `droppedFrames`.
  - `public func appendAudio(_ buffer: AVAudioPCMBuffer)` → `AudioPump.enqueue`.
  - `public func finish() async -> FFmpegExit` — closes stdin and the FIFO, waits up to 5 s, then `terminate()`.
  - `public var droppedFrames: Int { get }`
  - `public struct FFmpegExit: Equatable, Sendable { public let status: Int32; public let lastErrorLines: [String] /* last 20 stderr lines, stream key redacted */ ; public let wasRequested: Bool }`
- `FFmpegTestSupport.executable: URL?` — first existing of `/opt/homebrew/bin/ffmpeg`, `/usr/local/bin/ffmpeg`. Tests that need it use `.enabled(if: FFmpegTestSupport.executable != nil)`.

- [ ] **Step 1: Failing tests** (`.serialized`, `.timeLimit(.minutes(1))`):
  - `appendVideoNeverBlocks` (no `ffmpeg` needed): session whose executable is a temp script `sleep 5` that reads neither stdin nor the FIFO; append 200 1920×1080 frames; total time < 1 s and `droppedFrames > 0`.
  - `finishProducesPlayableFile` (needs ffmpeg): 640×360, 3 s of frames at 30 fps + audio buffers, file output; after `finish`, `status == 0`, file > 10 KB, and `ffprobe -v error -show_streams` (next to the ffmpeg binary) lists one `h264` and one `aac` stream.
  - `recordsWithoutAnyAudio` (needs ffmpeg): same with no `appendAudio`; still an `aac` stream and `status == 0`.
  - `hlsWritesPlaylist` (needs ffmpeg): HLS output in a temp dir; after 5 s, `live.m3u8` starts with `#EXTM3U` and at least one `.ts` exists.
  - `fileSurvivesUnreachableRTMP` (needs ffmpeg): file + `rtmp://127.0.0.1:1/live/KEY`; `finish` status 0, file playable as above, `lastErrorLines` contain no `KEY`.
- [ ] **Step 2:** Run → FAIL. If `ffmpeg` isn't installed, the ffmpeg tests show as skipped: say so in the report, don't mark them passed.
- [ ] **Step 3:** Implement. Write stdin with `FileHandle.write(contentsOf:)` on the write queue; ignore `SIGPIPE` for the process (`signal(SIGPIPE, SIG_IGN)` once) so a dead ffmpeg doesn't kill the app; on write error stop accepting frames. Open the FIFO's write end on the audio queue (opening blocks until ffmpeg opens it for reading), never on the caller's thread; `finish` must cope with a FIFO that was never opened.
- [ ] **Step 4:** Run → PASS.
- [ ] **Step 5:** Commit `"Run FFmpeg with raw video and padded audio"`.

---

### Task 7: HLS HTTP server

**Files:** Create `Recording/Sources/Recording/HLSServer.swift`; Test `Recording/Tests/RecordingTests/HLSServerTests.swift`

**Interfaces:**
- Produces: `public final class HLSServer: @unchecked Sendable { public init(directory: URL, port: UInt16 = 8080); public func start() throws; public func stop() }` — HTTP/1.1 over `NWListener` (TCP, LAN), `GET /<name>` only, one response per connection (`Connection: close`), `Cache-Control: no-cache`. Types: `.m3u8` → `application/vnd.apple.mpegurl`, `.ts` → `video/mp2t`. Any name with `/` or `..`, other methods, or a missing file → 404/405.

- [ ] **Step 1: Failing tests** (random port 41000…48999, `URLSession`): `servesPlaylistWithType`, `servesSegment`, `missingFileIs404`, `pathTraversalIs404` (`/..%2Fsecret`), `postIs405`, `startOnBusyPortThrows`.
- [ ] **Step 2–4:** FAIL → implement (accumulate until `\r\n\r\n`, partial reads safe) → PASS.
- [ ] **Step 5:** Commit `"Serve HLS segments over HTTP"`.

---

### Task 8: Wire recording into the Mac app

**Files:**
- Create: `FrontCameraContinuation/TCPServer/Model/RecordingController.swift`, `FrontCameraContinuation/TCPServer/Model/StreamKeyStore.swift`, `FrontCameraContinuation/TCPServer/Model/FFmpegLocationStore.swift`
- Modify: `FrontCameraContinuation/TCPServer/Model/ServerManager.swift`, `FrontCameraContinuation/FrontCameraContinuation.xcodeproj/project.pbxproj` (add `../Recording` local package + `Recording` product to the Cam2Mac target, like `../Media`)

**Interfaces:**
- Consumes: everything from Tasks 2–7.
- Produces:
  - `StreamKeyStore { static func load() -> String?; static func save(_ key: String?) }` — Keychain generic password, service `by.sy.TCPServer.rtmp-key`.
  - `FFmpegLocationStore { static func save(_ url: URL) throws; static func resolve() -> URL? }` — app-scoped security bookmark in `UserDefaults` key `macFFmpegBookmark`; `resolve` starts security-scoped access and refreshes stale bookmarks.
  - `final class RecordingController: @unchecked Sendable` with `var settings: RecordingSettings` (persisted as JSON under `macRecordingSettings`), `func frameArrived(_ pixelBuffer: CVPixelBuffer)`, `func audioArrived(_ buffer: AVAudioPCMBuffer)`, `func streamEnded() async`, `var statusPublisher: AnyPublisher<RecordingStatus, Never>`.
  - `enum RecordingStatus: Equatable { case off; case unavailable(String); case active(fileURL: URL?, streamDescription: String?); case failed(String) }`
- Behaviour: first frame with `settings.isEnabled` → resolve `ffmpeg`, probe once per app run (cache), build outputs (file in `~/Movies/Cam2Mac/`, HLS in `temporaryDirectory/hls` + start `HLSServer`, RTMP = server URL + `/` + key), start session. Frame size change → `finish` and start a new session. `streamEnded` → `finish`, stop `HLSServer`, delete HLS folder. Unusable `ffmpeg` → `.unavailable` with the missing list; never throws into `ServerManager`.
- `ServerManager`: own a `RecordingController`; call `frameArrived` in `handleReceivedFrame` (before effect processing), `audioArrived` in `onAudio`, `streamEnded` in `handleStreamUnavailable()` and `stop()`.

- [ ] **Step 1:** Add package reference; build the Cam2Mac scheme → SUCCEEDS with `import Recording` in `RecordingController.swift`.
- [ ] **Step 2:** Implement the three files and the `ServerManager` calls.
- [ ] **Step 3:** Build (command in Task 1) → `BUILD SUCCEEDED`. `cd Recording && swift test` still PASS.
- [ ] **Step 4:** Commit `"Record and stream the phone through FFmpeg in Cam2Mac"`.

---

### Task 9: Recording & Streaming settings UI

**Files:** Modify `FrontCameraContinuation/TCPServer/ViewModel/ConnectViewModel.swift`, `FrontCameraContinuation/TCPServer/View/MainView/ConnectView.swift`

**Interfaces:**
- Consumes: `RecordingController`, `RecordingSettings`, `StreamKeyStore`, `FFmpegLocationStore`, `FFmpegProbe`.
- Produces on `ConnectViewModel`: `saveToFile: Bool`, `streamEnabled: Bool`, `streamKind: StreamKind` (`.localHLS`, `.rtmp`), `rtmpServerURL: String`, `rtmpKey: String` (writes to Keychain), `ffmpegDescription: String` (version or "Not chosen"), `recordingStatus: RecordingStatus`, `hlsURL: String?`, `func chooseFFmpeg()`, `func revealRecordings()`, `func copyHLSURL()`.

UI: a new section after "Background Effect", same style:

```
Recording & Streaming
 FFmpeg: ffmpeg version 7.1.1          [Choose…]
 [x] Save to file                       [Show in Finder]
 [x] Stream   (•) Local network  ( ) Streaming service
       http://my-mac.local:8080/live.m3u8  [Copy]
       — or — Server [rtmp://…]  Key [SecureField]
 ● Recording — Cam2Mac-2026-12-17-101500.mp4
```
Checkboxes disabled until a usable `ffmpeg` is chosen; under them show the missing features if any. Settings changes apply from the next phone stream (say so in the footnote).

- [ ] **Step 1:** Implement view model properties (persist via `RecordingController.settings`).
- [ ] **Step 2:** Implement the section.
- [ ] **Step 3:** Build → `BUILD SUCCEEDED`.
- [ ] **Step 4: Manual check with the user** (needs a phone): choose ffmpeg; file only → stream 10 s → MP4 in `~/Movies/Cam2Mac` plays with sound; Local network → open the URL in Safari on another device; RTMP with a wrong key → file still saved, status shows error; rename the ffmpeg binary → status shows "choose it again" and the virtual camera keeps working.
- [ ] **Step 5:** Commit `"Add Recording & Streaming settings to Cam2Mac"`.

---

### Task 10: Docs

**Files:** Modify `AGENTS.md` (Main pieces: `Recording`; a short "Recording" bullet list: installed ffmpeg, raw NV12 stdin + FIFO audio, tee outputs, sandbox bookmark, key in Keychain, `cd Recording && swift test` — ffmpeg tests skip without ffmpeg), `README.md` (user-facing: install ffmpeg with Homebrew, choose it, where files go, HLS URL).

- [ ] **Step 1:** Edit both. **Step 2:** Commit `"Document FFmpeg recording and streaming"`.

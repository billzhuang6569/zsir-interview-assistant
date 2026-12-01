# Phase C Task: Independent Audio Path — Decouple Mic from Camera Session

## Context

Repo: /Users/billzhuang/Documents/AI Workspace/codex/庄Sir采访录制助手
Branch: feat/phase-c-independent-audio
Language: Swift (SwiftPM), macOS only.
Design authority: docs/milestones/stability-redesign-2026-12-01.md §4.3

Key files:
- clients/macos/Sources/ZSirCapture/CaptureEngine.swift  (main coordinator)
- clients/macos/Sources/RecordingCore/RecordingTrack.swift
- clients/macos/Sources/RecordingCore/MovieWriter.swift
- clients/macos/Sources/RecordingCore/RecordingContract.swift
- clients/macos/Checks/RecordingCoreChecks.swift

## Goal

Audio must continue recording even when the camera session is interrupted.
Currently mic audio is added as an input to the same AVCaptureSession as the
camera, so a camera interruption (Feishu taking exclusive access, permission
revoked, cable unplugged) can interrupt audio delivery too.

The fix: give the microphone its own independent AVCaptureSession, separate
from the camera video session. Both sessions share the same epoch and write
into the same camera.mp4 via the existing MovieWriter/RecordingTrack pipeline.

## Deliverables

### 1. Split AVCaptureSession in CaptureEngine

Currently CaptureEngine has a single `private let session = AVCaptureSession()`.

Add a second session:
```swift
private let audioSession = AVCaptureSession()
```

In `prepareCamera()` (read the existing method carefully):
- Keep all video device setup (camera input, video data output) on the existing
  `session` (video session).
- Move ALL microphone/audio input and audio data output setup to `audioSession`.
  - AVCaptureDeviceInput for the selected microphone → audioSession
  - AVCaptureAudioDataOutput → audioSession, same delegate, same captureQueue
- Set `audioSession.usesApplicationAudioSession = false` to prevent it from
  interfering with system audio routing.

In `startResources(...)`:
- After `session.startRunning()`, also call `audioSession.startRunning()` on
  sessionQueue (wrap in sessionWork {} like the existing pattern).
- Acquire `cameraClock` from `session.synchronizationClock` as before (video
  session drives the epoch clock).

In `stop()` / teardown:
- Stop `audioSession` alongside `session` wherever `session.stopRunning()` is
  called.

In `watchInterruptions()`:
- Register interruption observer on `session` (video) only — audio session
  interruption is handled separately.
- ADD a new observer for `audioSession` runtime errors that logs to diagnostics
  but does NOT call `fail()` (audio interruption alone must not stop the session).

### 2. Update session health check

In the AVCaptureSession interrupt/error notification handler (currently calls
`fail("摄像头或话筒采集被中断，正在保存已有素材")`):
- Change to only fire `fail()` if the interrupted session is the VIDEO session.
- If the interrupted session is the AUDIO session, instead call a new helper
  `noteAudioSessionInterruption()` that increments a counter and logs a
  diagnostic string (do not stop the recording).

Add `private var audioSessionInterruptions: UInt64 = 0` to CaptureEngine.
Surface it in the final report under a new key `"audioSessionInterruptions"` in
the existing report JSON writing path in `stop()`.

### 3. New synthetic check: `checkAudioSessionIsolation()`

Add to RecordingCoreChecks.swift. This check is device-free so it cannot test
real AVCaptureSession interruption. Instead, verify the structural separation:

- Instantiate a CaptureEngine.
- Call the new internal helper `noteAudioSessionInterruption()` directly (make
  it internal, not private, for testability).
- Assert `engine.audioSessionInterruptions == 1`.
- Assert the engine is not in a failed state after the call.
- Print "PASS: audio session interruption does not stop recording" or FAIL.

Wire into the existing check runner.

### 4. Build + full check suite

```
swift build --package-path clients/macos 2>&1 | tail -5
swift run --package-path clients/macos CaptureChecks 2>&1 | grep -E "PASS|FAIL"
```

ALL 24 checks must pass. Zero build errors.

## Constraints

- Do NOT change the epoch/clock source — it still comes from the video session's
  synchronizationClock. Audio samples are still normalised via
  MediaClock.hostSample using cameraClock as before.
- Do NOT change MovieWriter, RecordingTrack, or any media pipeline logic.
- Do NOT change the output format — camera.mp4 still contains both H.264 and AAC.
- audioSession must have usesApplicationAudioSession = false to avoid routing
  conflicts with Feishu.
- Match existing Swift style throughout.
- No new dependencies.

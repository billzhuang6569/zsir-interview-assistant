# Phase A Task: Fault-Injection Regression Harness + Per-Layer Instrumentation

## Context

Repo: /Users/billzhuang/Documents/AI Workspace/codex/庄Sir采访录制助手
Branch: feat/phase-a-regression-harness
Language: Swift (SwiftPM), macOS only for now.
Key files:
- clients/macos/Sources/RecordingCore/MovieWriter.swift
- clients/macos/Sources/RecordingCore/RecordingTrack.swift
- clients/macos/Sources/ZSirCapture/CaptureEngine.swift
- clients/macos/Checks/RecordingCoreChecks.swift  (existing synthetic test runner)

## Goal

Build a fault-injection regression harness that can reproduce and distinguish two independent failure classes:

**Class 1 — Source-side stall**: the camera is slow to deliver a new frame (source frame is late), but AVAssetWriterInput is ready.
**Class 2 — Writer-side stall**: AVAssetWriterInput.isReadyForMoreMediaData is false (downstream backpressure), regardless of whether source frames arrive.

The existing code has a single code path that conflates both: it throws "视频输入队列已满" or "视频调度延迟超过 3 帧" for either condition and stops the entire recording. The fix comes later; Phase A is only about making both failures OBSERVABLE and REPRODUCIBLE in a device-free synthetic test.

## Deliverables

### 1. New instrumentation fields (add to RecordingDiagnostics in RecordingContract.swift)

Add these fields to the existing `RecordingDiagnostics` struct:
- `sourceStallEvents: UInt64` — incremented each time a source frame arrives more than 1 frame-interval (33 ms at 30 fps) late
- `sourceStallMaxMs: Double` — longest observed source-side stall in milliseconds
- `writerNotReadyEvents: UInt64` — incremented each time advance() or append() finds isReadyForMoreMediaData == false
- `writerNotReadyMaxMs: Double` — longest observed continuous writer-not-ready duration in milliseconds
- `writerLastSuccessfulWriteUptime: Double` — ProcessInfo.processInfo.systemUptime at the last successful input.append()
- `consecutiveRepeatedFrames: UInt64` — current run length of repeated (held) frames; reset to 0 on a real new frame
- `consecutiveRepeatedFramesMax: UInt64` — peak run length

Update the existing diagnostics serialisation in CaptureEngine.swift (the `metrics()` func) to include all new fields.

### 2. Fault injection hooks (add to MovieWriter.swift)

Add an injectable delay mechanism for device-free testing only. Use a simple struct:

```swift
public struct FaultInjection {
    public var sourceDelayMs: Double = 0      // simulate late source frame
    public var writerStallMs: Double = 0      // simulate writer not-ready duration
}
```

Add `var faultInjection = FaultInjection()` to MovieWriter (public, settable).

In `append(_ sample:, isVideo: Bool)`:
- If `isVideo && faultInjection.sourceDelayMs > 0`: record a source stall event of that duration in diagnostics (do NOT actually sleep — this is a synthetic counter injection, not a real sleep, to keep tests fast).

In `advance(to:, exclusive:)`:
- If `faultInjection.writerStallMs > 0`: before the advance loop, record a writer-not-ready event of that duration in diagnostics (again, counter injection not real sleep).

### 3. New synthetic check: `checkFaultInjection()` (add to RecordingCoreChecks.swift)

Add a static async func `checkFaultInjection()` that runs THREE sub-cases using the existing device-free synthetic-media infrastructure (look at how existing checks create a MovieWriter with synthetic CMSampleBuffers):

**Sub-case A** — source stall only:
- Create a MovieWriter, set `faultInjection.sourceDelayMs = 250`
- Write 90 frames (3 seconds at 30 fps) with synthetic video + audio
- Assert: `diagnostics.sourceStallEvents > 0`
- Assert: recording completed WITHOUT throwing (no stop)
- Assert: `diagnostics.writerNotReadyEvents == 0`

**Sub-case B** — writer stall only:
- Create a MovieWriter, set `faultInjection.writerStallMs = 250`
- Write 90 frames
- Assert: `diagnostics.writerNotReadyEvents > 0`
- Assert: recording completed WITHOUT throwing
- Assert: `diagnostics.sourceStallEvents == 0`

**Sub-case C** — combined:
- Both delays set to 100 ms
- Write 90 frames
- Assert: both event counters > 0
- Assert: recording completed WITHOUT throwing

Print PASS/FAIL for each sub-case. All three will FAIL in Phase A (the existing code still throws and stops) — that is expected and correct. Phase A just establishes the baseline; the fix comes in Phase B.

### 4. Wire checkFaultInjection into the existing check runner

In Checks/RecordingCoreChecks.swift, find the main() or top-level runner and add `try await checkFaultInjection()` alongside existing checks.

### 5. Build verification

After all edits, run:
```
swift build --package-path clients/macos 2>&1 | tail -20
```

The build must succeed (zero errors). Test failures (FAIL: ...) are expected and acceptable; build errors are not.

## Constraints

- Do NOT change any existing recording behaviour, error strings, or public API surfaces yet.
- Do NOT remove or weaken existing checks.
- All new code is additive only.
- Keep all new test code in Checks/RecordingCoreChecks.swift or a new file in clients/macos/Checks/.
- No new dependencies.
- Match existing Swift style: no force-unwrap, prefer guard/throw, use existing RecordingError for errors.

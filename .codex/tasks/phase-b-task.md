# Phase B Task: Remove Auto-Stop on Short Stalls — Frame-Hold + Bounded Drain

## Context

Repo: /Users/billzhuang/Documents/AI Workspace/codex/庄Sir采访录制助手
Branch: feat/phase-b-no-auto-stop
Language: Swift (SwiftPM), macOS only.

Key files (all changed in Phase A, read them before editing):
- clients/macos/Sources/RecordingCore/MovieWriter.swift
- clients/macos/Sources/RecordingCore/RecordingTrack.swift
- clients/macos/Sources/ZSirCapture/CaptureEngine.swift
- clients/macos/Sources/RecordingCore/RecordingContract.swift
- clients/macos/Checks/RecordingCoreChecks.swift

Design authority: docs/milestones/stability-redesign-2026-12-01.md §4.2

## Goal

Short transient stalls (source-side OR writer-side) must NEVER stop the whole recording.
Only these situations should still stop the entire session:
  - All selected sources have failed beyond recovery budget
  - Output volume cannot be written (disk full / permission error from AVAssetWriter)
  - System sleep
  - User manually stops

## Deliverables

### 1. MovieWriter — fix the two fatal throw sites

**Site 1: `append(_:isVideo:)` — pendingVideo.count >= 3**
Current code throws `RecordingError("视频输入队列已满；已停止以避免不连续帧时间轴")`.

Change to:
- Increase `pendingVideo` capacity from 3 to 90 (≈3 seconds at 30fps).
- When capacity is still exceeded (> 90), do NOT throw. Instead:
  - Remove the OLDEST element from pendingVideo (keep the newest candidate).
  - Increment `diagnostics.backpressureFrames`.
  - Increment `droppedVideo`.
  - Continue normally (do not set any error, do not throw).

**Site 2: `advance(relative:exclusive:)` — `boundary - index >= 3`**
Current code throws `RecordingError("视频调度延迟超过 3 帧；已保留素材供恢复")`.

Change to:
- Remove the >= 3 guard entirely.
- Instead: if `boundary - index > 90` (more than 3 seconds of scheduling debt — genuine sustained stall), clamp by advancing `nextFrame` to `boundary - 90` before the while loop, so at most 90 frames of catch-up work is done per call. This bounds CPU work per advance tick.
- Increment `diagnostics.lateFrames` as before for each skipped frame.
- Do NOT throw. Do NOT stop the recording.

**Frame-hold logic (already present in advance loop — KEEP IT):**
The existing `lastVideo` / `heldGeneration` / `repeatedFrames` mechanism already implements frame-hold (it re-uses the last received frame for missing ticks). Keep this intact.
After writing a held frame, increment `diagnostics.consecutiveRepeatedFrames` (new field from Phase A).
When a NEW real frame arrives (heldGeneration changes), reset `diagnostics.consecutiveRepeatedFrames` to 0 and update `diagnostics.consecutiveRepeatedFramesMax`.

**Writer-side backpressure (`encode` method — `!input.isReadyForMoreMediaData`):**
Current code throws `RecordingError("编码器背压导致媒体时间轴中断")`.

Change to:
- Do NOT throw.
- If video: drop the frame, increment `droppedVideo`, record a `writerNotReadyEvents` increment (use the existing field from Phase A). Continue.
- If audio: drop the sample, increment `droppedAudio`. Continue.

### 2. RecordingTrack — fix the ingress queue fatal throw

**In `append(_:isVideo:)` — `videoDepth >= 3` guard:**
Current code sets `state.error` and throws `RecordingError("分路媒体输入队列已满；已停止并保留素材")`.

Change to:
- Increase per-track video capacity from 3 to 90.
- When exceeded (> 90): drop the oldest video sample from `samples` (dequeue one), increment rejected counter, do NOT set `state.error`, do NOT throw.

### 3. CaptureEngine — fix the admission overflow fatal path

**In `drainAdmissions()` — `if overflow { fail(...) }`:**
Current code calls `fail("采集队列超过容量，已停止并保留素材")` which stops the session.

Change to:
- Do NOT call `fail()` on overflow.
- Instead log the overflow to a new `admissionOverflowEvents` counter (add `var admissionOverflowEvents: UInt64 = 0` to CaptureEngine, reset each drain).
- Accumulate via `noteIngressRejection` as before for metrics.

**Watchdog threshold:**
Change the watchdog stall threshold from 8 seconds to 30 seconds (both the heartbeat check and the track progress check in `startWatchdog()`).

### 4. Update Phase A fault-injection checks

The existing checkFaultInjection() sub-cases A, B, C previously expected that recordings complete WITHOUT throwing (they already PASS in Phase A because fault injection only sets counters, not real stalls). Keep them passing.

ADD three new sub-cases that use REAL queue pressure (not counter injection):

**Sub-case D — real source queue saturation:**
- Create a MovieWriter. Without setting any faultInjection fields.
- Append 150 video frames rapidly without calling advance() in between (simulating a burst faster than the scheduler).
- Then call advance() to catch up.
- Assert: recording completed WITHOUT throwing/error.
- Assert: droppedVideo + backpressureFrames > 0 (some frames were dropped gracefully).
- Assert: writtenFrames > 0 (something was written).

**Sub-case E — real advance debt:**
- Create a MovieWriter. Append one video frame, then call advance(to: epoch + 120 frames) in one shot (4 seconds of scheduling debt in a single call).
- Assert: recording completed WITHOUT throwing.
- Assert: writtenFrames > 0.
- Assert: lateFrames > 0.

**Sub-case F — writer encode backpressure simulation:**
- Existing encode backpressure path is hard to trigger device-free since AVAssetWriterInput is always ready in synthetic tests.
- For now: just assert that a MovieWriter with 200 appended + advanced frames produces diagnostics.writerNotReadyEvents == 0 (expected in device-free) and writtenFrames == 200. This documents the baseline.

Print PASS/FAIL for D, E, F.

### 5. Build + full check suite

After all edits:
```
swift build --package-path clients/macos 2>&1 | tail -5
swift run --package-path clients/macos CaptureChecks 2>&1 | grep -E "PASS|FAIL"
```

ALL checks must pass (including all existing checks AND new D/E/F). Zero build errors.
If any existing check breaks, fix it before finishing.

## Constraints

- Keep ALL existing error strings for the cases that still legitimately stop recording (disk write failure from AVAssetWriter.status, system sleep, session device error). Only remove the queue-depth / scheduling-lag auto-stops.
- Keep the `finish()` path's 15-second timeout — that's a legitimate bounded stop.
- Keep the 10GB free space check at start — that's a legitimate pre-flight stop.
- Do NOT change the CFR timing logic, epoch handling, audio trimming, or file format.
- Do NOT remove Phase A's FaultInjection struct or new diagnostics fields.
- Match existing Swift style throughout.

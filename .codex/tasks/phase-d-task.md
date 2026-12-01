# Phase D Task: Session Coordinator + Recovery Self-Heal + UI Feedback

## Context

Repo: /Users/billzhuang/Documents/AI Workspace/codex/庄Sir采访录制助手
Branch: feat/phase-d-recovery-coordinator
Language: Swift (SwiftPM), macOS only.
Design authority: docs/milestones/stability-redesign-2026-12-01.md §4.5, §4.6, §4.7, §4.8

Key files:
- clients/macos/Sources/ZSirCapture/CaptureEngine.swift  (1041 lines)
- clients/macos/Sources/ZSirCapture/CaptureView.swift    (147 lines)
- clients/macos/Sources/ZSirCapture/App.swift
- clients/macos/Sources/RecordingCore/Recovery.swift     (133 lines)
- clients/macos/Sources/RecordingCore/RecordingContract.swift
- clients/macos/Checks/RecordingCoreChecks.swift

## Goal — three independent sub-deliverables

### SUB-DELIVERABLE 1: Session coordinator — single arbiter of whole-session stop

**Problem (noted by Phase C Codex):** A camera-triggered video failure still ends
the take including microphone capture. The session coordinator is what keeps audio
alive past a camera failure.

**Changes to CaptureEngine:**

Add a `SessionHealth` enum:
```swift
enum SessionHealth {
    case healthy
    case videoInterrupted(since: TimeInterval)   // systemUptime of first interruption
    case audioInterrupted(since: TimeInterval)
    case bothInterrupted(since: TimeInterval)
    case stopping                                 // user-initiated or terminal
}
var sessionHealth: SessionHealth = .healthy  // private(set), main-thread readable
```

Replace the current `fail()` call in the **video** session interruption handler with:
- Set `sessionHealth = .videoInterrupted(since: ProcessInfo.processInfo.systemUptime)`
- Call `onStatusChange?("摄像头中断，话筒仍在保存", false)` — NEW callback below.
- Do NOT call stop(). Do NOT call fail().

Add a new recovery timer: if `sessionHealth` stays `.videoInterrupted` for more than
30 seconds (video session never recovered), THEN call `fail("摄像头中断超过 30 秒，
正在保存已录制内容")`. This keeps the original behaviour for sustained failures but
gives 30 seconds for transient Feishu conflicts to resolve.

Add `var onStatusChange: ((String, Bool) -> Void)?` to CaptureEngine alongside the
existing `onFailure`, `onUpdate`, `onPreview`. Parameters: (message: String,
isFatal: Bool). Connect it in App.swift / CaptureView.swift.

When video session recovers (`AVCaptureSessionRuntimeErrorNotification` with
`AVCaptureSessionErrorKey == nil`, or a new frame arrives after interruption),
reset `sessionHealth = .healthy` and call `onStatusChange?("摄像头已恢复", false)`.

### SUB-DELIVERABLE 2: Startup self-heal

**Problem:** On app launch, abandoned Takes (from previous session crashes) silently
sit with `.recording.lock` absent (lock released by OS on process death) and
`state = needs_review`. The user doesn't know recovery is available.

**Changes to Recovery.swift — no changes. The scan() already works.**

**Changes to App.swift:**
Add a `checkForAbandonedTakes()` function called at app launch (in the existing
`onAppear` or `applicationDidFinishLaunching` path):
- Call `RecordingRecovery.scan(root: defaultRecordingRoot)` asynchronously.
- If candidates found, set a new `@State var pendingRecovery: [RecoveryCandidate]`
  on the root view.
- Show a non-blocking banner (SwiftUI overlay or sheet): "发现 N 条未完成录制，
  是否生成恢复副本？" with "恢复" and "忽略" buttons.
- "恢复" button: call `RecordingRecovery.recover()` for each candidate, show progress.
- "忽略" button: dismiss without deleting.

### SUB-DELIVERABLE 3: UI status — separate capture / write / export

**Problem:** UI shows only "正在录制" or "失败"。Camera interruption with audio
still running shows no feedback. Users can't tell if disk is stalling.

**Changes to CaptureView.swift:**
Replace or augment the single recording-state label with three status indicators:
```
采集  [●]  写盘  [●]  导出
```
Where [●] is a colored dot: green = healthy, yellow = degraded (drops > 0),
red = interrupted/stalled, grey = idle.

Wire this to:
- `onStatusChange` callback for camera/audio interruption state
- Existing `onUpdate` for recording duration
- Existing `onFailure` for fatal state

Add a `RecordingStatusView` SwiftUI component in CaptureView.swift that takes:
```swift
struct RecordingStatusView: View {
    var captureHealthy: Bool      // false when video or audio session interrupted
    var writeHealthy: Bool        // false when droppedVideo > N (threshold: 50)
    var durationSeconds: TimeInterval
    var statusMessage: String     // last onStatusChange message
}
```

### SUB-DELIVERABLE 4: Synthetic checks

Add `checkSessionCoordinator()` to RecordingCoreChecks.swift:
- Create a CaptureEngine.
- Simulate video interruption by calling the internal session-health setter directly.
- Assert `sessionHealth == .videoInterrupted(...)`.
- Assert `captureError == nil` (not fatal yet).
- Simulate recovery by resetting health.
- Assert `sessionHealth == .healthy`.
- Print PASS/FAIL.

Wire into check runner. ALL 25 checks must pass.

### Build + full check suite

```
swift build --package-path clients/macos 2>&1 | tail -5
swift run --package-path clients/macos CaptureChecks 2>&1 | grep -E "PASS|FAIL"
```

25/25 must pass. Zero build errors.

## Constraints

- Do NOT change MovieWriter, RecordingTrack, or any media pipeline.
- Do NOT change Recovery.scan() or Recovery.recover() logic.
- Keep all existing onFailure / onUpdate callbacks working unchanged.
- The 30-second video-interruption timer uses DispatchQueue.main.asyncAfter,
  not a new DispatchSourceTimer.
- SessionHealth must be readable from main thread (use @MainActor or dispatch).
- Match existing Swift/SwiftUI style throughout.
- No new dependencies.

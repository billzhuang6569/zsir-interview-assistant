import AppKit
import SwiftUI
import RecordingCore

struct CaptureView: View {
    @ObservedObject var model: CaptureModel
    @ObservedObject var permissions: PermissionSetup

    init(model: CaptureModel) {
        self.model = model
        self.permissions = model.permissions
    }
    private let accent = Color(red: 1, green: 0.39, blue: 0.20)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 26, height: 26)
                    .accessibilityHidden(true)
                Text(RecordingCapabilities.applicationName).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                Button { NSApp.terminate(nil) } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("退出采访录制助手").accessibilityLabel("退出采访录制助手")
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Circle().fill(model.canStop ? accent : (model.busy || model.error != nil ? .orange : .mint))
                        .frame(width: 7, height: 7)
                    Text(model.phase).font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("本地保存").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                if !model.detail.isEmpty {
                    Text(model.detail).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            RecordingStatusView(
                captureHealthy: model.captureHealthy, writeHealthy: model.droppedVideo <= 50,
                durationSeconds: model.recordedSeconds, statusMessage: model.statusMessage,
                isRecording: model.canStop, captureFailed: model.captureFailed,
                hasDrops: model.droppedVideo > 0, writeStall: model.writeStall,
                exportStatus: model.exportStatus, accent: accent
            )
            if let error = model.error {
                HStack(alignment: .top) {
                    Text(error).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer()
                    Button("知道了") { model.error = nil }.controlSize(.small)
                }
            }
            if !model.pendingRecovery.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("发现 \(model.pendingRecovery.count) 条未完成录制，是否生成恢复副本？")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("恢复") { model.recoverPendingTakes() }.disabled(model.busy)
                        Button("忽略") { model.dismissRecoveryPrompt() }
                    }.controlSize(.small)
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
            Picker("录制机位", selection: $model.mode) {
                ForEach(RecordingMode.allCases) { mode in Text(mode.title).tag(mode) }
            }.pickerStyle(.segmented).labelsHidden().disabled(model.busy || permissions.requesting != nil)

            VStack(spacing: 8) {
                Button { model.togglePreview() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: model.previewVisible ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold)).frame(width: 10)
                        Text(model.previewVisible ? "收起预览" : "展开预览")
                        Spacer()
                        Text(model.previewPaused ? "预览已暂停" : model.canStop || model.idlePreviewLive ? "实时画面" : (model.idlePreviewError == nil ? "等待预览" : "预览不可用"))
                            .foregroundStyle(.tertiary)
                    }.font(.system(size: 11)).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                if model.previewVisible {
                    if let error = model.idlePreviewError, !model.busy {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                    HStack(alignment: .top, spacing: 8) {
                        if model.mode.includesCamera {
                            LiveVideoPreview(feed: model.cameraPreview, title: "摄像头 · 话筒", symbol: "video", height: model.mode == .both ? 86 : 148, recording: model.canStop || model.idlePreviewLive, busy: model.busy)
                        }
                        if model.mode.includesDesktop {
                            LiveVideoPreview(feed: model.desktopPreview, title: model.systemAudio ? "桌面 · 系统声音" : "桌面 · 无声音", symbol: "display", height: model.mode == .both ? 86 : 148, recording: model.canStop || model.idlePreviewLive, busy: model.busy)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Button {
                    if model.canStop { model.stop() } else { model.start() }
                } label: {
                    Label(model.canStop ? "停止并保存" : "开始录制", systemImage: model.canStop ? "stop.fill" : "record.circle")
                        .font(.system(size: 12, weight: .semibold)).frame(maxWidth: .infinity).padding(.vertical, 3)
                }
                .disabled((!model.canStop && (model.busy || model.idlePreviewCleaning)) || permissions.requesting != nil).buttonStyle(RecorderActionStyle(accent: accent))
                Button { model.reveal() } label: { Image(systemName: "folder").frame(width: 20, height: 20) }
                    .help("打开素材目录").accessibilityLabel("打开素材目录")
                Button { model.openSettings() } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 20, height: 20)
                }.disabled(!model.canOpenSettings).help("设备、保存位置与素材恢复").accessibilityLabel("录制设置")
            }.controlSize(.regular)
        }
        .padding(16).frame(width: 336).fixedSize(horizontal: false, vertical: true)
        .background { ZStack { RecorderMaterial(); Color.black.opacity(0.56) } }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.10), lineWidth: 1).allowsHitTesting(false))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .background(GeometryReader { geometry in
            Color.clear.onAppear { model.onResize?(geometry.size.height) }
                .onChange(of: geometry.size.height) { height in model.onResize?(height) }
        })
        .preferredColorScheme(.dark).ignoresSafeArea()
        .task(id: model.idlePreviewID) {
            await model.updateIdlePreview(enabled: true).value
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.updateIdlePreview(enabled: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in model.setPreviewWindowVisible(false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in model.setPreviewWindowVisible(true) }
        .onDisappear { model.setPreviewWindowVisible(false) }
        .sheet(isPresented: $model.settingsVisible) { CaptureSettings(model: model).preferredColorScheme(.dark) }
        .sheet(isPresented: $permissions.visible) {
            PermissionSetupView(model: model, setup: permissions).preferredColorScheme(.dark)
        }
        .onAppear {
            model.setPreviewWindowVisible(true)
            permissions.present(for: model.mode, busy: model.busy, firstLaunch: true)
        }

    }
}

struct RecordingStatusView: View {
    enum ExportStatus {
        case idle, exporting, complete, failed
    }

    var captureHealthy: Bool
    var writeHealthy: Bool
    var durationSeconds: TimeInterval
    var statusMessage: String
    var isRecording: Bool
    var captureFailed: Bool
    var hasDrops: Bool
    var writeStall: String?
    var exportStatus: ExportStatus
    var accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 14) {
                if captureFailed || (isRecording && !captureHealthy) {
                    indicator("采集", color: .red, status: "中断")
                } else if isRecording {
                    indicator("采集", color: .green, status: "正常")
                } else {
                    indicator("采集", color: .gray, status: "空闲")
                }
                if writeStall != nil {
                    indicator("写盘", color: .red, status: "停滞")
                } else if isRecording && hasDrops {
                    indicator("写盘", color: .yellow, status: writeHealthy ? "有丢帧" : "丢帧超过 50")
                } else if isRecording {
                    indicator("写盘", color: .green, status: "正常")
                } else {
                    indicator("写盘", color: .gray, status: "空闲")
                }
                switch exportStatus {
                case .idle: indicator("导出", color: .gray, status: "空闲")
                case .exporting: indicator("导出", color: .green, status: "正在生成")
                case .complete: indicator("导出", color: .green, status: "已完成")
                case .failed: indicator("导出", color: .red, status: "需要检查")
                }
            }
            if !statusMessage.isEmpty && statusMessage != writeStall {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let writeStall {
                Text(writeStall).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if isRecording || durationSeconds > 0 {
                let timecode = CaptureModel.timecode(for: durationSeconds)
                HStack(alignment: .firstTextBaseline) {
                    Text(timecode).font(.system(size: 28, weight: .medium, design: .monospaced))
                        .monospacedDigit().foregroundStyle(isRecording ? accent : .secondary)
                        .accessibilityLabel("录制时长 \(timecode)")
                    Spacer()
                    Text(isRecording ? "15 秒无操作后收起" : "本次录制时长")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func indicator(_ title: String, color: Color, status: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .help("\(title)：\(status)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(status)
    }
}

private struct RecorderMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}


private struct RecorderActionStyle: ButtonStyle {
    let accent: Color
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 10).padding(.vertical, 7)
            .foregroundStyle(.white)
            .background(accent.opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}

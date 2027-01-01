import AppKit
import IMECore
import SwiftUI

/// Liquid Glass 悬浮语音胶囊（无焦点 `.nonactivatingPanel`），
/// 在内联模式下展示极简实时声波与模式标签，在悬浮预览/非 Liquid 源模式下展示实时流式文本。
final class VoiceHUDWindowController: NSObject {
    static let shared = VoiceHUDWindowController()

    private var panel: NSPanel?
    private var container: VoiceHUDContainer?
    private var lastAnchor: NSRect = .null

    private override init() {
        super.init()
    }

    func render(state: VoiceState, caretRect: NSRect) {
        if case .idle = state {
            hide()
            return
        }
        let (panel, container) = ensurePanel()
        let appearance = NSApp.effectiveAppearance
        panel.appearance = appearance
        container.applyAppearance(appearance)

        var root = container.host.rootView
        root.state = state
        root.inlineMode = (UserPrefs.voiceInputStyle == .inlineRealtime)
        container.host.rootView = root

        let targetSize = Self.panelSize(for: state, inlineMode: root.inlineMode)
        if CandidateWindowController.isValidCaret(caretRect) {
            lastAnchor = caretRect
        }
        let frame = Self.computeFrame(size: targetSize, caret: lastAnchor)
        panel.setFrame(frame, display: true)
        container.applySize(targetSize)
        if !panel.isVisible {
            panel.orderFront(nil)
        }
    }

    func hide() {
        panel?.orderOut(nil)
        lastAnchor = .null
    }

    private func ensurePanel() -> (NSPanel, VoiceHUDContainer) {
        if let panel, let container { return (panel, container) }
        let view = VoiceHUDView(
            state: .idle,
            inlineMode: true,
            onCycleMode: { VoiceSessionController.shared.cycleMode() },
            onCancel: { VoiceSessionController.shared.cancel() },
            onConfirm: { _ = VoiceSessionController.shared.confirmPreviewIfNeeded() },
            onOpenOnboarding: { PermissionOnboardingWindowController.shared.show(highlight: .microphone) }
        )
        let container = VoiceHUDContainer(root: view)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 42),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = container
        self.panel = panel
        self.container = container
        return (panel, container)
    }

    private static func panelSize(for state: VoiceState, inlineMode: Bool) -> NSSize {
        switch state {
        case .listening(_, let partial, _):
            if inlineMode || partial.isEmpty {
                return NSSize(width: 248, height: 36)
            }
            return NSSize(width: 396, height: 64)
        case .processing(_, _, _):
            if inlineMode {
                return NSSize(width: 268, height: 36)
            }
            return NSSize(width: 396, height: 64)
        case .preview:
            return NSSize(width: 420, height: 86)
        case .committedHint(let msg):
            let w = max(210, min(360, CGFloat(msg.count) * 12 + 44))
            return NSSize(width: w, height: 34)
        case .permissionRequired(let msg):
            let w = max(300, min(460, CGFloat(msg.count) * 12 + 110))
            return NSSize(width: w, height: 42)
        case .error(let msg):
            let w = max(240, min(420, CGFloat(msg.count) * 12 + 44))
            return NSSize(width: w, height: 40)
        case .idle:
            return NSSize(width: 248, height: 36)
        }
    }

    private static func computeFrame(size: NSSize, caret: NSRect) -> NSRect {
        let screen = NSScreen.screens.first { s in
            !caret.isNull && s.frame.contains(NSPoint(x: caret.minX, y: caret.midY))
        } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let inset = visible.insetBy(dx: 12, dy: 12)
        let x: CGFloat
        let y: CGFloat
        if caret.isNull {
            x = inset.midX - size.width / 2
            y = inset.minY + 48
        } else {
            x = min(max(caret.minX, inset.minX), inset.maxX - size.width)
            let above = caret.maxY + 10
            if above + size.height <= inset.maxY {
                y = above
            } else {
                y = max(inset.minY, caret.minY - size.height - 10)
            }
        }
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// 离屏渲染各状态 PNG，供 `--render-voice-hud` 验收。
    @MainActor
    static func renderPreviewPNG(to path: String) -> Bool {
        let stack = VStack(alignment: .leading, spacing: 10) {
            VoiceHUDView(
                state: .listening(level: 0.72, partial: "正在实时输入这段语音测试", mode: .polish),
                inlineMode: true,
                onCycleMode: {},
                onCancel: {},
                onConfirm: {},
                onOpenOnboarding: {}
            )
            .frame(width: 248, height: 36)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color(nsColor: .controlBackgroundColor)))

            VoiceHUDView(
                state: .processing(raw: "那个明天三点不对四点开会", partialOutput: "明天四点开会。", mode: .polish),
                inlineMode: false,
                onCycleMode: {},
                onCancel: {},
                onConfirm: {},
                onOpenOnboarding: {}
            )
            .frame(width: 396, height: 64)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .controlBackgroundColor)))

            VoiceHUDView(
                state: .committedHint(message: "✓ 已✦ 润色 · ⌥Z 还原原文"),
                inlineMode: true,
                onCycleMode: {},
                onCancel: {},
                onConfirm: {},
                onOpenOnboarding: {}
            )
            .frame(width: 250, height: 34)
            .background(RoundedRectangle(cornerRadius: 17).fill(Color(nsColor: .controlBackgroundColor)))

            VoiceHUDView(
                state: .permissionRequired(message: "未授权麦克风，请完成授权引导"),
                inlineMode: true,
                onCycleMode: {},
                onCancel: {},
                onConfirm: {},
                onOpenOnboarding: {}
            )
            .frame(width: 340, height: 42)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color(nsColor: .controlBackgroundColor)))
        }
        .padding(14)
        .background(Color(nsColor: .windowBackgroundColor))

        let renderer = ImageRenderer(content: stack)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            return true
        } catch {
            return false
        }
    }
}

private struct VoiceHUDView: View {
    var state: VoiceState
    var inlineMode: Bool
    var onCycleMode: () -> Void
    var onCancel: () -> Void
    var onConfirm: () -> Void
    var onOpenOnboarding: () -> Void
    @ObservedObject private var accentStore = AccentStore.shared

    var body: some View {
        Group {
            switch state {
            case .listening(let level, let partial, let mode):
                if inlineMode || partial.isEmpty {
                    HStack(spacing: 8) {
                        waveform(level: level)
                        Text("正在聆听…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        modeBadge(mode)
                        Text("Tab")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            waveform(level: level)
                            modeBadge(mode)
                            Spacer()
                            Text("Tab 切模式 · Esc 取消")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Text(partial)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .truncationMode(.head)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }

            case .processing(_, let partialOutput, let mode):
                if inlineMode {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在\(mode.displayName)…")
                            .font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 4)
                        modeBadge(mode)
                    }
                    .padding(.horizontal, 12)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("AFM3 \(mode.displayName)…")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            modeBadge(mode)
                        }
                        Text(partialOutput)
                            .font(.system(size: 13))
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }

            case .preview(_, let processed, let mode):
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        modeBadge(mode)
                        Spacer()
                        Button("上屏") { onConfirm() }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11, weight: .semibold))
                        Button("取消") { onCancel() }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                    }
                    Text(processed)
                        .font(.system(size: 13))
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            case .committedHint(let message):
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 12)

            case .permissionRequired(let message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 12))
                    Text(message)
                        .font(.system(size: 12))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("去授权") { onOpenOnboarding() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)

            case .error(let message):
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 12))
                    Text(message)
                        .font(.system(size: 12))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)

            case .idle:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func waveform(level: Float) -> some View {
        let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.75, 0.5]
        return HStack(spacing: 2) {
            ForEach(weights.indices, id: \.self) { i in
                let h = 4 + CGFloat(level) * 14 * weights[i]
                Capsule()
                    .fill(accentStore.color)
                    .frame(width: 2.5, height: max(4, min(18, h)))
            }
        }
        .frame(height: 18)
    }

    private func modeBadge(_ mode: VoiceMode) -> some View {
        Button(action: onCycleMode) {
            Text(mode.badgeText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accentStore.usesDarkText ? .black : .white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(accentStore.color))
        }
        .buttonStyle(.plain)
    }
}

private final class VoiceHUDContainer: NSView {
    private let glass = NSGlassEffectView()
    let host: NSHostingView<VoiceHUDView>

    init(root: VoiceHUDView) {
        host = NSHostingView(rootView: root)
        super.init(frame: .zero)
        wantsLayer = true
        glass.cornerRadius = 17
        glass.contentView = host
        addSubview(glass)
    }

    required init?(coder: NSCoder) { nil }

    func applySize(_ size: NSSize) {
        let rect = NSRect(origin: .zero, size: size)
        if glass.frame != rect { glass.frame = rect }
        if host.frame != rect { host.frame = rect }
    }

    func applyAppearance(_ appearance: NSAppearance) {
        glass.appearance = appearance
        host.appearance = appearance
    }
}

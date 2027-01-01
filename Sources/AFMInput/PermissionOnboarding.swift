import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import IMECore
import SwiftUI

enum OnboardingPermissionItem: String, CaseIterable {
    case microphone
    case speechModel
    case inputMonitoring
    case accessibility
    case afm3
}

final class PermissionStatusModel: ObservableObject {
    @Published var micStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var inputMonitoringGranted: Bool = VoiceTriggerMonitor.hasInputMonitoringPermission
    @Published var accessibilityGranted: Bool = AXIsProcessTrusted()
    @Published var afm3Available: Bool = VoicePostProcessor.shared.isOnDeviceAvailable
    @Published var speechLocaleID: String = UserPrefs.voiceLocaleID
    @Published var speechLocaleInstalled: Bool? = nil
    @Published var downloadingLocale: Bool = false
    @Published var triggerMode: VoiceTriggerMode = UserPrefs.voiceTriggerMode
    @Published var dontAutoShow: Bool = UserPrefs.voiceOnboardingDismissed {
        didSet { UserPrefs.voiceOnboardingDismissed = dontAutoShow }
    }
    @Published var statusMessage: String = ""
    @Published var highlighted: OnboardingPermissionItem?

    private var localeCheckTask: Task<Void, Never>?

    var micGranted: Bool { micStatus == .authorized }
    var needsInputMonitoring: Bool { triggerMode.usesF5 }

    var pendingRequiredCount: Int {
        (micGranted ? 0 : 1) + (needsInputMonitoring && !inputMonitoringGranted ? 1 : 0)
    }

    var allRequiredReady: Bool { pendingRequiredCount == 0 }

    func refresh() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        inputMonitoringGranted = VoiceTriggerMonitor.hasInputMonitoringPermission
        accessibilityGranted = AXIsProcessTrusted()
        afm3Available = VoicePostProcessor.shared.isOnDeviceAvailable
        speechLocaleID = UserPrefs.voiceLocaleID
        triggerMode = UserPrefs.voiceTriggerMode
        if dontAutoShow != UserPrefs.voiceOnboardingDismissed {
            dontAutoShow = UserPrefs.voiceOnboardingDismissed
        }
        if inputMonitoringGranted {
            VoiceTriggerMonitor.shared.refreshConfiguration()
        }

        let locale = speechLocaleID
        localeCheckTask?.cancel()
        localeCheckTask = Task { @MainActor [weak self] in
            let installed = await AppleSpeechAnalyzerBackend.isLocaleInstalled(locale)
            guard !Task.isCancelled, let self, self.speechLocaleID == locale else { return }
            self.speechLocaleInstalled = installed
        }
    }

    func requestMicrophone() {
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        micStatus = current
        if current == .notDetermined {
            NSApp.setActivationPolicy(.accessory)
            NSApp.activate(ignoringOtherApps: true)
            Task { @MainActor [weak self] in
                let ok = await AudioCaptureEngine.ensureMicrophonePermission()
                guard let self else { return }
                self.refresh()
                if ok {
                    self.statusMessage = "麦克风权限已授权。"
                } else {
                    self.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                    self.statusMessage = "请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Liquid。"
                }
            }
        } else {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            statusMessage = "请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Liquid。"
        }
    }

    func installSpeechLocale() {
        guard !downloadingLocale else { return }
        let locale = speechLocaleID
        downloadingLocale = true
        statusMessage = "正在检查并准备 \(locale) 本地语音模型…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let ok = try await AppleSpeechAnalyzerBackend.ensureLocaleInstalled(locale)
                self.downloadingLocale = false
                self.speechLocaleInstalled = ok
                self.statusMessage = ok
                    ? "\(locale) 本地语音模型已就绪。"
                    : "系统未返回 \(locale) 离线模型安装结果，请稍后重试或确认系统已登录 Apple 账户。"
            } catch {
                self.downloadingLocale = false
                self.statusMessage = "准备本地语音模型失败：\(error.localizedDescription)"
            }
        }
    }

    func requestInputMonitoring() {
        _ = VoiceTriggerMonitor.requestInputMonitoringPermission()
        refresh()
        if !inputMonitoringGranted {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
            statusMessage = "请在「输入监控」中勾选 Liquid；若列表中未出现，点「在 Finder 显示 Liquid.app」后拖入列表。"
        } else {
            statusMessage = "输入监控权限已就绪，F5 短按监听已开启。"
        }
    }

    func switchToRightOptionOnly() {
        UserPrefs.voiceTriggerMode = .rightOptionHold
        VoiceTriggerMonitor.shared.refreshConfiguration()
        refresh()
        statusMessage = "已切换为「仅长按右 Option」触发，无需输入监控权限。"
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refresh()
        if !accessibilityGranted {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            statusMessage = "请在「辅助功能」中勾选 Liquid，开启后支持窗口热词与精准光标定位。"
        } else {
            statusMessage = "辅助功能权限已就绪。"
        }
    }

    func resetTCCAndReRequest(service: String) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.gnawlrak.inputmethod.liquid"
        Task { @MainActor [weak self] in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                    proc.arguments = ["reset", service, bundleID]
                    try? proc.run()
                    proc.waitUntilExit()
                    cont.resume()
                }
            }
            guard let self else { return }
            if service == "ListenEvent" {
                self.requestInputMonitoring()
                self.statusMessage = "已清除旧的输入监控缓存并重新请求。请在系统设置重新勾选 Liquid，然后点击「重启输入法生效」。"
            } else if service == "Accessibility" {
                self.requestAccessibility()
                self.statusMessage = "已清除旧的辅助功能缓存并重新请求。请在系统设置重新勾选 Liquid。"
            }
        }
    }

    func openKeyboardDictationSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }

    func openAppleIntelligenceSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Siri-Settings.extension")
    }

    func openSystemSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    func revealAppInFinder() {
        let installedPath = "/Library/Input Methods/Liquid.app"
        let targetURL = FileManager.default.fileExists(atPath: installedPath)
            ? URL(fileURLWithPath: installedPath)
            : Bundle.main.bundleURL
        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
    }

    func relaunchLiquidInput() {
        let installedPath = "/Library/Input Methods/Liquid.app"
        let appPath = FileManager.default.fileExists(atPath: installedPath)
            ? installedPath
            : Bundle.main.bundlePath
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.4; open -g \"$1\"", "_", appPath]
        try? process.run()
        NSApp.terminate(nil)
    }
}

final class PermissionOnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = PermissionOnboardingWindowController()

    private let model = PermissionStatusModel()
    private var window: NSWindow?
    private var refreshTimer: Timer?
    private var activeObserver: NSObjectProtocol?
    private var hasAutoShownThisRun = false

    private override init() {
        super.init()
    }

    static func pendingRequiredCount() -> Int {
        let micMissing = AudioCaptureEngine.hasMicrophonePermission ? 0 : 1
        let inputMissing = (UserPrefs.voiceTriggerMode.usesF5 && !VoiceTriggerMonitor.hasInputMonitoringPermission) ? 1 : 0
        return micMissing + inputMissing
    }

    static func isCoreVoiceReady() -> Bool {
        pendingRequiredCount() == 0
    }

    func showIfNeededOnStartup() {
        guard !hasAutoShownThisRun,
              UserPrefs.voiceEnabled,
              !UserPrefs.voiceOnboardingDismissed,
              ProcessInfo.processInfo.environment["LIQUID_DISABLE_STARTUP_ALERT"] != "1",
              !Self.isCoreVoiceReady() else {
            return
        }
        hasAutoShownThisRun = true
        show(highlight: nil)
    }

    func show(highlight: OnboardingPermissionItem? = nil) {
        model.highlighted = highlight
        model.refresh()
        NSApp.setActivationPolicy(.accessory)
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            startObservers()
            return
        }
        let view = PermissionOnboardingView(
            model: model,
            onStartVoiceTest: { [weak self] in
                self?.close()
                VoiceSessionController.shared.toggleFromF5(client: InputController.lastActiveClient)
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 640),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Liquid 语音与权限授权引导"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.setFrameAutosaveName("LiquidPermissionOnboarding")
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        startObservers()
    }

    func close() {
        stopObservers()
        window?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopObservers()
        window?.orderOut(nil)
    }

    private func startObservers() {
        if refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.model.refresh()
                }
            }
        }
        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.model.refresh()
                }
            }
        }
    }

    private func stopObservers() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
    }

    @MainActor
    static func renderPreviewPNG(to path: String) -> Bool {
        let sample = PermissionStatusModel()
        sample.micStatus = .notDetermined
        sample.speechLocaleID = "zh-CN"
        sample.speechLocaleInstalled = true
        sample.inputMonitoringGranted = false
        sample.accessibilityGranted = false
        sample.afm3Available = true
        sample.triggerMode = .f5AndRightOption
        sample.highlighted = .inputMonitoring
        sample.statusMessage = "请在「输入监控」中勾选 Liquid；完成后可点击刷新状态。"

        let view = PermissionOnboardingView(
            model: sample,
            scrollable: false,
            onStartVoiceTest: {},
            onClose: {}
        )
        .frame(width: 620)
        .background(Color(nsColor: .windowBackgroundColor))

        let renderer = ImageRenderer(content: view)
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

private struct PermissionOnboardingView: View {
    @ObservedObject var model: PermissionStatusModel
    var scrollable: Bool = true
    let onStartVoiceTest: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if scrollable {
                ScrollView {
                    cardsList
                }
            } else {
                cardsList
            }

            if !model.statusMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.blue)
                    Text(model.statusMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.08)))
            }

            footer
        }
        .padding(18)
        .frame(minWidth: 600, minHeight: scrollable ? 600 : nil)
    }

    private var cardsList: some View {
        VStack(alignment: .leading, spacing: 10) {
            microphoneCard
            speechAndAFMCard
            inputMonitoringCard
            accessibilityCard
        }
        .padding(.vertical, 2)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Liquid 语音与权限授权引导")
                    .font(.system(size: 16, weight: .semibold))
                Text("全本地端侧运行：转写、AFM3 润色排版与习惯学习均不离开本机。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusPill(
                text: model.allRequiredReady
                    ? "✓ 核心语音权限已就绪"
                    : "还差 \(model.pendingRequiredCount) 项必需权限",
                ok: model.allRequiredReady
            )
        }
    }

    private var microphoneCard: some View {
        permissionCard(
            item: .microphone,
            icon: "mic.fill",
            title: "麦克风权限（必需）",
            badgeText: model.micGranted ? "✓ 已授权" : (model.micStatus == .denied ? "✗ 已拒绝" : "○ 未授权"),
            badgeOK: model.micGranted,
            subtitle: "用于实时采集本地语音音频（仅本地识别，绝不上传）。"
        ) {
            HStack(spacing: 8) {
                if !model.micGranted {
                    if model.micStatus == .notDetermined {
                        Button("立即授权") { model.requestMicrophone() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    Button("打开麦克风设置") {
                        model.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var speechAndAFMCard: some View {
        let localeReady = model.speechLocaleInstalled == true
        let bothReady = localeReady && model.afm3Available
        let localeText: String = {
            if model.downloadingLocale { return "下载中…" }
            switch model.speechLocaleInstalled {
            case .some(true): return "已安装"
            case .some(false): return "未安装"
            case .none: return "检查中…"
            }
        }()

        return permissionCard(
            item: .speechModel,
            icon: "cpu.fill",
            title: "端侧语音模型 & AFM3（全本地引擎）",
            badgeText: bothReady ? "✓ 引擎就绪" : "○ 待准备",
            badgeOK: bothReady,
            subtitle: "语音转写（\(model.speechLocaleID)）：\(localeText)  ·  Apple Foundation Models (AFM3)：\(model.afm3Available ? "就绪" : "未开启")。"
        ) {
            HStack(spacing: 8) {
                if model.speechLocaleInstalled != true {
                    Button(model.downloadingLocale ? "正在准备…" : "检查/下载离线模型") {
                        model.installSpeechLocale()
                    }
                    .disabled(model.downloadingLocale)
                    .controlSize(.small)
                }
                if !model.afm3Available {
                    Button("打开 Apple 智能设置") {
                        model.openAppleIntelligenceSettings()
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var inputMonitoringCard: some View {
        let usesF5 = model.needsInputMonitoring
        let ok = !usesF5 || model.inputMonitoringGranted
        let badge = !usesF5
            ? "✓ 当前未启用 F5（无需授权）"
            : (model.inputMonitoringGranted ? "✓ 已授权" : "○ 未授权")

        return permissionCard(
            item: .inputMonitoring,
            icon: "keyboard.badge.eye",
            title: "输入监控权限（F5 触发需要，保留长按 Siri）",
            badgeText: badge,
            badgeOK: ok,
            subtitle: usesF5
                ? "F5 自动重映射为独立热键（彻底屏蔽系统听写弹窗），短按切换 Liquid 语音、长按 ≥0.4s 自动唤醒 Siri；勾选后请点「重启输入法生效」。"
                : "当前触发方式为「\(model.triggerMode.displayName)」，无需输入监控权限。"
        ) {
            if usesF5 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if !model.inputMonitoringGranted {
                            Button("授权输入监控") { model.requestInputMonitoring() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            Button("在 Finder 显示 Liquid.app") { model.revealAppInFinder() }
                                .controlSize(.small)
                        }
                        Button("打开键盘听写设置") { model.openKeyboardDictationSettings() }
                            .controlSize(.small)
                    }
                    if !model.inputMonitoringGranted {
                        HStack(spacing: 8) {
                            Button("改用右 Option（免此权限）") { model.switchToRightOptionOnly() }
                                .controlSize(.small)
                            Button("清除旧缓存重授") { model.resetTCCAndReRequest(service: "ListenEvent") }
                                .controlSize(.small)
                            Button("重启输入法生效") { model.relaunchLiquidInput() }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private var accessibilityCard: some View {
        permissionCard(
            item: .accessibility,
            icon: "accessibility",
            title: "辅助功能权限（可选增强）",
            badgeText: model.accessibilityGranted ? "✓ 已授权" : "○ 未授权（可选）",
            badgeOK: model.accessibilityGranted,
            subtitle: "用于读取窗口热词上下文、以及在 Electron / 浏览器等宿主的兜底光标精准定位。"
        ) {
            if !model.accessibilityGranted {
                HStack(spacing: 8) {
                    Button("授权辅助功能") { model.requestAccessibility() }
                        .controlSize(.small)
                    Button("打开辅助功能设置") {
                        model.openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                    .controlSize(.small)
                    Button("清除旧缓存重授") { model.resetTCCAndReRequest(service: "Accessibility") }
                        .controlSize(.small)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Toggle("启动时不再自动弹出", isOn: $model.dontAutoShow)
                .font(.system(size: 11.5))
            Spacer()
            Button("刷新状态") { model.refresh() }
                .controlSize(.regular)
            Button("开始语音测试") { onStartVoiceTest() }
                .disabled(!model.micGranted)
                .controlSize(.regular)
            Button("完成") { onClose() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        }
    }

    private func permissionCard<Content: View>(
        item: OnboardingPermissionItem,
        icon: String,
        title: String,
        badgeText: String,
        badgeOK: Bool,
        subtitle: String,
        @ViewBuilder actions: () -> Content
    ) -> some View {
        let isHighlighted = model.highlighted == item
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(badgeOK ? .green : .orange)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                statusPill(text: badgeText, ok: badgeOK)
            }
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actions()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isHighlighted ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isHighlighted ? 1.5 : 1)
        )
    }

    private func statusPill(text: String, ok: Bool) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(ok ? Color.green : Color.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill((ok ? Color.green : Color.orange).opacity(0.14)))
    }
}

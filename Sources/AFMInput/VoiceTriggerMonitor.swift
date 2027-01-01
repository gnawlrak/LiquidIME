import AppKit
import ApplicationServices
import Carbon
import Foundation
import IOKit.hid
import IMECore

/// 只读监听 F5（🎤 听写键）：
/// - 绝不吞掉底层事件；
/// - 按住 < 380ms 松手 → 短按触发 LiquidIME 语音；
/// - 按住 >= 400ms → 放行系统 Siri（若 Liquid 正在录音，立即安静取消并释麦）。
final class VoiceTriggerMonitor {
    static let shared = VoiceTriggerMonitor()

    var onShortPressF5: (@MainActor () -> Void)?
    var onLongPressSiri: (@MainActor () -> Void)?

    private var hidManager: IOHIDManager?
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var f5DownAt: TimeInterval?
    private var longPressTimer: DispatchWorkItem?
    private var started = false
    private(set) var isHidRemapActive = false
    private var eventTapIsActive = false
    private let hidQueue = DispatchQueue(label: "com.gnawlrak.liquid.hidutil", qos: .utility)
    private var wakeObserver: NSObjectProtocol?
    private var fnDown = false
    private var lastShortPressAt: TimeInterval = 0

    private let shortPressMaxDuration: TimeInterval = 0.38
    private let siriLongPressThreshold: TimeInterval = 0.40

    private static var usesStandardFunctionKeys: Bool {
        CFPreferencesCopyAppValue("com.apple.keyboard.fnState" as CFString, kCFPreferencesAnyApplication) as? Bool ?? false
    }

    private init() {}

    static var hasInputMonitoringPermission: Bool {
        CGPreflightListenEventAccess()
    }

    @discardableResult
    static func requestInputMonitoringPermission() -> Bool {
        CGRequestListenEventAccess()
    }

    func startIfNeeded() {
        guard !started, UserPrefs.voiceEnabled, UserPrefs.voiceTriggerMode.usesF5 else { return }
        guard Self.hasInputMonitoringPermission else {
            DebugLog.log("F5 监听未启动：尚未授予输入监控权限（已自动使用右 Option / ⌥Space 触发）")
            return
        }
        started = true
        applyF5HidRemap()
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.started else { return }
                self.applyF5HidRemap()
            }
        }
        setupHIDManager()
        setupListenOnlyEventTap()
        NSLog("[AFM] F5 监听已启动 (hid=%@, tap=%@, remap=%d)",
              hidManager != nil ? "ok" : "nil",
              eventTap != nil ? "ok" : "nil",
              isHidRemapActive ? 1 : 0)
        DebugLog.log("F5 只读监听已启动")
    }

    func stop() {
        started = false
        fnDown = false
        lastShortPressAt = 0
        longPressTimer?.cancel()
        longPressTimer = nil
        f5DownAt = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        restoreF5HidRemap()
        if let hidManager {
            IOHIDManagerUnscheduleFromRunLoop(hidManager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.hidManager = nil
        }
        if let tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
            self.tapSource = nil
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            self.eventTap = nil
        }
        eventTapIsActive = false
    }

    private func applyF5HidRemap() {
        hidQueue.async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
            let src: UInt64 = (0x0C << 32) | 0xCF // 0xC000000CF = 51539607759 (kHIDUsage_Csmr_VoiceCommand)
            let dst: UInt64 = (0x07 << 32) | 0x68 // 0x700000068 = 30064771176 (F13 / kVK_F13)
            let payload = #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":\#(src),"HIDKeyboardModifierMappingDst":\#(dst)}]}"#
            proc.arguments = ["property", "--set", payload]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                let ok = (proc.terminationStatus == 0)
                let status = proc.terminationStatus
                DispatchQueue.main.async {
                    self?.isHidRemapActive = ok
                }
                NSLog("[AFM] hidutil F5->F13 重映射 exit=%d", status)
            } catch {
                DispatchQueue.main.async {
                    self?.isHidRemapActive = false
                }
                NSLog("[AFM] hidutil 重映射失败: %@", error.localizedDescription)
            }
        }
    }

    private func restoreF5HidRemap() {
        guard isHidRemapActive else { return }
        isHidRemapActive = false
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        proc.arguments = ["property", "--set", #"{"UserKeyMapping":[]}"#]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
        NSLog("[AFM] hidutil 已恢复 F5 原映射")
    }

    static func launchSiri() {
        let siriURL = URL(fileURLWithPath: "/System/Applications/Siri.app")
        guard FileManager.default.fileExists(atPath: siriURL.path) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: siriURL, configuration: cfg) { _, err in
            if let err {
                NSLog("[AFM] 唤醒 Siri 失败: %@", err.localizedDescription)
            }
        }
    }

    func refreshConfiguration() {
        if UserPrefs.voiceEnabled && UserPrefs.voiceTriggerMode.usesF5 {
            startIfNeeded()
        } else {
            stop()
        }
    }

    private func setupHIDManager() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: 0x01, // Generic Desktop
                kIOHIDDeviceUsageKey as String: 0x06,     // Keyboard (Apple Internal Keyboard)
            ],
            [
                kIOHIDDeviceUsagePageKey as String: 0x0C, // Consumer Page (外接/蓝牙键盘)
            ],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { ctx, _, _, value in
            guard let ctx else { return }
            let monitor = Unmanaged<VoiceTriggerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            let elem = IOHIDValueGetElement(value)
            let page = IOHIDElementGetUsagePage(elem)
            let usage = IOHIDElementGetUsage(elem)
            let intVal = IOHIDValueGetIntegerValue(value)

            // 跟踪 Fn/Globe 键（Apple Keyboard: UsagePage 0xFF, Usage 0x03）
            if page == 0xFF && usage == 0x03 {
                DispatchQueue.main.async {
                    monitor.fnDown = (intVal != 0)
                }
                return
            }

            // 0x0C:0xCF = kHIDUsage_Csmr_VoiceCommand（部分外接/蓝牙键盘）
            if page == 0x0C && usage == 0xCF {
                DispatchQueue.main.async {
                    monitor.handleF5Transition(isDown: intVal != 0, source: "HID(0x0C:0xCF)")
                }
                return
            }

            // 0x07:0x3E = 物理 F5（Apple Silicon MacBook 内置键盘 🎤 听写键）
            if page == 0x07 && usage == 0x3E {
                let isDown = (intVal != 0)
                DispatchQueue.main.async {
                    if isDown {
                        let mods = CGEventSource.flagsState(.combinedSessionState)
                            .intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
                        guard mods.isEmpty, monitor.fnDown == VoiceTriggerMonitor.usesStandardFunctionKeys else { return }
                        monitor.handleF5Transition(isDown: true, source: "HID(0x07:0x3E)")
                    } else {
                        monitor.handleF5Transition(isDown: false, source: "HID(0x07:0x3E)")
                    }
                }
            }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult == kIOReturnSuccess {
            hidManager = manager
            NSLog("[AFM] IOHIDManagerOpen 成功")
        } else {
            NSLog("[AFM] IOHIDManagerOpen 返回 %d", openResult)
            DebugLog.log("IOHIDManagerOpen 返回 \(openResult)")
        }
    }

    private func setupListenOnlyEventTap() {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, ctx in
            guard let ctx else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<VoiceTriggerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            let noMods = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
            // 105 = kVK_F13（由 hidutil 0xC000000CF -> 0x700000068 重映射而来）
            let isRemappedF5 = (keyCode == 105 && monitor.isHidRemapActive)
            // 176 = Apple Dictation 虚拟键码；96 = kVK_F5（无修饰按下时）
            let isLegacyDictationKey = keyCode == 176
                || (keyCode == Int64(kVK_F5) && !monitor.isHidRemapActive && noMods)
            if (isRemappedF5 || isLegacyDictationKey), type == .keyDown || type == .keyUp {
                let isDown = (type == .keyDown)
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat {
                    DispatchQueue.main.async {
                        monitor.handleF5Transition(isDown: isDown, source: "CGEvent(\(keyCode))")
                    }
                }
                if isRemappedF5 && monitor.eventTapIsActive {
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let activeTap: CFMachPort? = AXIsProcessTrusted()
            ? CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: context
            )
            : nil
        let tap: CFMachPort?
        if let activeTap {
            tap = activeTap
            eventTapIsActive = true
        } else {
            tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: context
            )
            eventTapIsActive = false
        }
        guard let tap else {
            DebugLog.log("CGEvent.tapCreate 失败")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        tapSource = source
    }

    private func handleF5Transition(isDown: Bool, source: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if isDown {
            // HID 与 CGEvent 可能同时上同一事件，50ms 内去重
            if let existing = f5DownAt, now - existing < 0.05 { return }
            f5DownAt = now
            longPressTimer?.cancel()
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.f5DownAt != nil else { return }
                DebugLog.log("F5 长按达 Siri 阈值(\(source)) → 释放麦克风并唤醒 Siri")
                let shouldLaunchSiri = self.isHidRemapActive
                Task { @MainActor in
                    self.onLongPressSiri?()
                    if shouldLaunchSiri {
                        VoiceTriggerMonitor.launchSiri()
                    }
                }
            }
            longPressTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + siriLongPressThreshold, execute: timer)
        } else {
            guard let downAt = f5DownAt else { return }
            f5DownAt = nil
            longPressTimer?.cancel()
            longPressTimer = nil
            let held = now - downAt
            if held < shortPressMaxDuration {
                guard now - lastShortPressAt >= 0.25 else { return }
                lastShortPressAt = now
                DebugLog.log("F5 短按(\(Int(held * 1000))ms, \(source)) → 切换 LiquidIME 语音")
                Task { @MainActor in self.onShortPressF5?() }
            } else {
                DebugLog.log("F5 长按松开(\(Int(held * 1000))ms, \(source)) → 保留系统 Siri")
            }
        }
    }

    /// CLI 探测工具：5 秒内实时打印本机 F5 底层事件流，用于硬件键码验证。
    static func runF5Probe(seconds: Int = 5) {
        print("Probing F5/Dictation events for \(seconds)s (hasInputMonitoring=\(hasInputMonitoringPermission))...")
        if !hasInputMonitoringPermission {
            print("WARNING: Input Monitoring permission not granted; run from authorized terminal or grant Liquid in System Settings.")
        }
        let monitor = VoiceTriggerMonitor.shared
        monitor.onShortPressF5 = { print("[PROBE] SHORT PRESS F5 (<380ms) -> LiquidIME Voice") }
        monitor.onLongPressSiri = { print("[PROBE] LONG PRESS F5 (>=400ms) -> Siri Passthrough") }
        monitor.started = false
        monitor.setupHIDManager()
        monitor.setupListenOnlyEventTap()
        RunLoop.current.run(until: Date().addingTimeInterval(TimeInterval(seconds)))
        monitor.stop()
        print("Probe finished.")
    }
}

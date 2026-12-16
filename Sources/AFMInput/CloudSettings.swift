import AppKit
import IMECore
import SwiftUI

final class CloudSettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = CloudSettingsWindowController()

    private var window: NSWindow?

    func show() {
        NSApp.setActivationPolicy(.accessory)
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Liquid 云端模型"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(
            rootView: CloudSettingsView { [weak self] in
                self?.window?.orderOut(nil)
            })
        window.center()
        window.setFrameAutosaveName("LiquidCloudSettings")
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.orderOut(nil)
    }
}

private struct CloudSettingsView: View {
    let onClose: () -> Void

    @State private var enabled = ModelPrefs.cloudEnabled
    @State private var format = ModelPrefs.cloudFormat
    @State private var baseURL = ModelPrefs.cloudBaseURL
    @State private var model = ModelPrefs.cloudModel
    @State private var apiKey = ModelPrefs.cloudAPIKey
    @State private var status = ""
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("云端 LLM")
                    .font(.title2.weight(.semibold))
                Spacer()
                Toggle("启用", isOn: $enabled)
                    .toggleStyle(.switch)
            }

            Text("云端启用后，AI 候选优先走云端：会发送当前拼音、候选和光标前少量上文。2-6 字母简拼失败直接回 Rime，长句 AFM 失败回落端侧。API Key 存 macOS Keychain。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                Picker("接口格式", selection: $format) {
                    Text("OpenAI 兼容").tag("openai")
                    Text("Anthropic Messages").tag("anthropic")
                }
                TextField("接口地址", text: $baseURL, prompt: Text("https://api.deepseek.com/v1"))
                TextField("模型名", text: $model, prompt: Text("deepseek-chat"))
                SecureField("API Key", text: $apiKey, prompt: Text("sk-..."))
            }
            .formStyle(.grouped)
            .frame(maxHeight: .infinity)

            Divider()
            HStack {
                Text("人名")
                    .font(.title2.weight(.semibold))
                Spacer()
                Toggle("排除英文名", isOn: Binding(
                    get: { UserPrefs.excludeEnglishNames },
                    set: { excluded in
                        UserDefaults.standard.set(excluded, forKey: "AFMExcludeEnglishNames")
                        status = excluded ? "已排除纯英文名(如 Tom)。" : "已恢复英文名。"
                    }))
                    .toggleStyle(.switch)
            }
            Text("开启后，纯英文显示名的联系人（如 Tom）不再出现在打字候选里；中英混合名不受影响。立即生效，无需保存。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Menu("填入预设") {
                    Button("DeepSeek") {
                        format = "openai"
                        baseURL = "https://api.deepseek.com/v1"
                        model = "deepseek-chat"
                    }
                    Button("OpenAI") {
                        format = "openai"
                        baseURL = "https://api.openai.com/v1"
                        model = "gpt-4.1-mini"
                    }
                    Button("Anthropic") {
                        format = "anthropic"
                        baseURL = "https://api.anthropic.com"
                        model = "claude-sonnet-4-5"
                    }
                    Button("Ollama（本机）") {
                        format = "openai"
                        baseURL = "http://127.0.0.1:11434/v1"
                        model = "qwen3:8b"
                    }
                }
                .menuStyle(.borderlessButton)
                .frame(width: 110)

                Button(testing ? "测试中…" : "测试连接") {
                    testConnection()
                }
                .disabled(testing || baseURL.isEmpty || model.isEmpty)

                Spacer()

                Button("取消", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
            }

            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(status.hasPrefix("✗") ? Color.red : Color.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(22)
        .frame(minWidth: 520, minHeight: 480)
    }

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: ModelPrefs.cloudEnabledKey)
        defaults.set(format == "anthropic" ? "anthropic" : "openai",
                     forKey: ModelPrefs.cloudFormatKey)
        defaults.set(baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                     forKey: ModelPrefs.cloudBaseURLKey)
        defaults.set(model.trimmingCharacters(in: .whitespacesAndNewlines),
                     forKey: ModelPrefs.cloudModelKey)
        defaults.set(format, forKey: ModelPrefs.cloudProviderKey)
        CloudKeychain.store(apiKey)
        defaults.removeObject(forKey: ModelPrefs.cloudAPIKeyKey)
        status = "已保存。下一次 AI 请求生效。"
    }

    private func testConnection() {
        testing = true
        status = "正在请求…"
        let base = baseURL
        let key = apiKey
        let modelName = model
        let wire = format
        Task {
            let result = await CloudProviderModel.probe(
                baseURL: base, apiKey: key, modelName: modelName, wireFormat: wire)
            await MainActor.run {
                testing = false
                status = result
            }
        }
    }
}

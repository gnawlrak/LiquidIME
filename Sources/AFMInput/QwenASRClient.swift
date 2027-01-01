import Foundation
import IMECore

/// 管理本地 `127.0.0.1` 上的 MLX Qwen3-ASR + 可选 MLX LLM 润色推理子进程（无任何外网推理请求）。
final class QwenASRLocalClient {
    static let shared = QwenASRLocalClient()

    struct HealthStatus: Equatable, Sendable {
        let reachable: Bool
        let model: String
        let ready: Bool
        let loading: Bool
        let error: String?
        let polishInstalled: Bool
        let polishModel: String
        let polishReady: Bool
        let polishLoading: Bool
        let polishError: String?

        static let unreachable = HealthStatus(
            reachable: false,
            model: "",
            ready: false,
            loading: false,
            error: nil,
            polishInstalled: false,
            polishModel: "",
            polishReady: false,
            polishLoading: false,
            polishError: nil
        )
    }

    struct TranscribeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let port = 18765
    private let baseURL = URL(string: "http://127.0.0.1:18765")!
    private let launchLock = NSLock()
    private var lastLaunchAttempt: Date = .distantPast
    private var isInstalling = false

    private init() {}

    static var venvDirURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Liquid/qwen-asr-venv", isDirectory: true)
    }

    static var venvPythonURL: URL {
        venvDirURL.appendingPathComponent("bin/python")
    }

    static var serverScriptURL: URL? {
        if let bundled = Bundle.main.url(forResource: "qwen_asr_server", withExtension: "py") {
            return bundled
        }
        let repoFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Data/voice/qwen_asr_server.py")
        return FileManager.default.fileExists(atPath: repoFallback.path) ? repoFallback : nil
    }

    static var setupScriptURL: URL? {
        if let bundled = Bundle.main.url(forResource: "setup_qwen_asr", withExtension: "sh") {
            return bundled
        }
        let repoFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("scripts/setup_qwen_asr.sh")
        return FileManager.default.fileExists(atPath: repoFallback.path) ? repoFallback : nil
    }

    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: Self.venvPythonURL.path)
    }

    var installing: Bool {
        launchLock.lock()
        defer { launchLock.unlock() }
        return isInstalling
    }

    func fetchHealth(timeout: TimeInterval = 0.3) async -> HealthStatus {
        var req = URLRequest(url: baseURL.appendingPathComponent("health"))
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .unreachable
            }
            return HealthStatus(
                reachable: true,
                model: (obj["model"] as? String) ?? "",
                ready: (obj["ready"] as? Bool) ?? false,
                loading: (obj["loading"] as? Bool) ?? false,
                error: obj["error"] as? String,
                polishInstalled: (obj["polish_installed"] as? Bool) ?? false,
                polishModel: (obj["polish_model"] as? String) ?? "",
                polishReady: (obj["polish_ready"] as? Bool) ?? false,
                polishLoading: (obj["polish_loading"] as? Bool) ?? false,
                polishError: obj["polish_error"] as? String
            )
        } catch {
            return .unreachable
        }
    }

    func ensureRunning(modelID: String, polishModelID: String? = nil) {
        guard isInstalled else { return }
        let wantPolish: String? = {
            if let polishModelID, !polishModelID.isEmpty { return polishModelID }
            if UserPrefs.voicePolishEngine == .auto || UserPrefs.voicePolishEngine == .localMLX {
                return UserPrefs.voiceMLXPolishModel
            }
            return nil
        }()
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let health = await self.fetchHealth()
            if health.reachable {
                if health.model != modelID {
                    await self.requestReload(modelID: modelID)
                }
                if let wantPolish, health.polishInstalled, !health.polishReady, !health.polishLoading {
                    await self.requestPolishLoad(modelID: wantPolish)
                }
                return
            }
            guard self.shouldAttemptSpawn(), let scriptURL = Self.serverScriptURL else { return }
            let proc = Process()
            proc.executableURL = Self.venvPythonURL
            var args = [
                scriptURL.path,
                "--model", modelID,
                "--port", "\(self.port)",
                "--idle-timeout", "0",
            ]
            if let wantPolish, !wantPolish.isEmpty {
                args.append(contentsOf: ["--polish-model", wantPolish])
            }
            proc.arguments = args
            let logURL = URL(fileURLWithPath: "/tmp/liquid-qwen-asr.log")
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                proc.standardOutput = handle
                proc.standardError = handle
            } else {
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
            }
            do {
                try proc.run()
                NSLog("[AFM] 启动本地 Qwen3-ASR 常驻服务 pid=%d model=%@ polish=%@", proc.processIdentifier, modelID, wantPolish ?? "none")
            } catch {
                NSLog("[AFM] 启动本地 Qwen3-ASR 失败: %@", error.localizedDescription)
            }
        }
    }

    func shutdown() {
        var req = URLRequest(url: baseURL.appendingPathComponent("shutdown"))
        req.httpMethod = "POST"
        req.timeoutInterval = 0.4
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 0.5)
    }

    func requestReload(modelID: String) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("reload"))
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": modelID])
        _ = try? await URLSession.shared.data(for: req)
    }

    func requestPolishLoad(modelID: String) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("polish/load"))
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": modelID])
        _ = try? await URLSession.shared.data(for: req)
    }

    func transcribe(
        wavURL: URL,
        localeID: String,
        hotwords: [String],
        timeout: TimeInterval = 12.0
    ) async throws -> (text: String, elapsedMs: Int, model: String) {
        let language: String?
        switch localeID {
        case "en-US": language = "English"
        case "zh-CN", "zh-TW": language = "Chinese"
        default: language = nil // auto: 释放 Qwen3-ASR 原生中英混说自动语种能力
        }
        let hotwordList = Array(hotwords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 2 }.prefix(15))

        var payload: [String: Any] = [
            "audio_path": wavURL.path,
        ]
        if let language { payload["language"] = language }
        if !hotwordList.isEmpty { payload["hotwords"] = hotwordList }

        var req = URLRequest(url: baseURL.appendingPathComponent("transcribe"))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw TranscribeError(message: msg ?? "qwen_asr_http_error")
        }
        let text = ((obj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let elapsedMs = (obj["elapsed_ms"] as? Int) ?? 0
        let model = (obj["model"] as? String) ?? ""
        return (text, elapsedMs, model)
    }

    func polish(
        system: String,
        user: String,
        maxTokens: Int = 512,
        timeout: TimeInterval = 8.0
    ) async throws -> (text: String, elapsedMs: Int, model: String) {
        let payload: [String: Any] = [
            "system": system,
            "user": user,
            "max_tokens": maxTokens,
            "temperature": 0.0,
        ]
        var req = URLRequest(url: baseURL.appendingPathComponent("polish"))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw TranscribeError(message: msg ?? "mlx_polish_http_error")
        }
        let text = ((obj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let elapsedMs = (obj["elapsed_ms"] as? Int) ?? 0
        let model = (obj["model"] as? String) ?? ""
        return (text, elapsedMs, model)
    }

    func installInBackground(
        modelID: String,
        polishModelID: String? = nil,
        onComplete: @escaping @MainActor (Bool, String) -> Void
    ) {
        guard let scriptURL = Self.setupScriptURL else {
            Task { @MainActor in onComplete(false, "未找到 setup_qwen_asr.sh 安装脚本。") }
            return
        }
        launchLock.lock()
        guard !isInstalling else {
            launchLock.unlock()
            return
        }
        isInstalling = true
        launchLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            var args = [scriptURL.path, modelID]
            if let polishModelID, !polishModelID.isEmpty {
                args.append(polishModelID)
            }
            proc.arguments = args
            let logURL = URL(fileURLWithPath: "/tmp/liquid-qwen-setup.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            if let handle = try? FileHandle(forWritingTo: logURL) {
                proc.standardOutput = handle
                proc.standardError = handle
            }
            let ok: Bool
            let message: String
            do {
                try proc.run()
                proc.waitUntilExit()
                ok = (proc.terminationStatus == 0)
                message = ok
                    ? "本地 MLX 环境与模型安装完成，正在后台预热…"
                    : "安装失败（退出码 \(proc.terminationStatus)），详见 /tmp/liquid-qwen-setup.log"
            } catch {
                ok = false
                message = "启动安装脚本失败：\(error.localizedDescription)"
            }
            if let self {
                self.launchLock.lock()
                self.isInstalling = false
                self.launchLock.unlock()
                if ok {
                    self.ensureRunning(modelID: modelID, polishModelID: polishModelID)
                }
            }
            Task { @MainActor in onComplete(ok, message) }
        }
    }

    private func shouldAttemptSpawn() -> Bool {
        launchLock.lock()
        defer { launchLock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastLaunchAttempt) >= 5.0 else { return false }
        lastLaunchAttempt = now
        return true
    }
}

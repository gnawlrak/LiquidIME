import Foundation

public enum LiquidLog {
    private static let disabled = ProcessInfo.processInfo.environment["LIQUID_DISABLE_LOGS"] == "1"
    private static let queue = DispatchQueue(label: "com.gnawlrak.liquid.log")
    private static let logURL: URL = {
        let folder = Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime" ? "LiquidIME" : "Liquid"
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(folder)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("ime.log")
    }()

    public static func write(_ message: String) {
        if disabled { return }
        queue.async {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let line = "[\(timestamp)] \(message)\n"
            fputs(line, stderr)
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL)
            }
        }
    }
}

import Foundation

public enum LiquidLog {
    private static let queue = DispatchQueue(label: "com.gnawlrak.liquid.log")
    private static let logURL: URL = {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LiquidIME", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("ime.log")
    }()

    public static func write(_ message: String) {
        guard ProcessInfo.processInfo.environment["LIQUID_DEBUG"] == "1" else { return }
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

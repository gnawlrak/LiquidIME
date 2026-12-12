import Foundation

public enum DebugLog {
    public static var isDebug: Bool {
        ProcessInfo.processInfo.environment["LIQUID_DEBUG"] == "1"
    }
    public static var logPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LiquidIME/debug.log").path
    }

    private static let queue = DispatchQueue(label: "moe.bemly.afm.debuglog")
    private static var handle: FileHandle?
    private static let tsFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    public static func log(_ message: String, file: String = #fileID, line: Int = #line, function: String = #function) {
        guard isDebug else { return }
        write("DEBUG", message, file: file, line: line, function: function)
    }

    public static func error(_ message: String, file: String = #fileID, line: Int = #line, function: String = #function) {
        if isDebug { write("ERROR", message, file: file, line: line, function: function) }
        NSLog("[AFM][ERROR] %@", message)
    }

    /// 计时工具:闭包耗时(ms)与返回值一起记日志(仅 debug)
    @discardableResult
    public static func time<T>(_ label: String, _ body: () throws -> T) rethrows -> T {
        guard isDebug else { return try body() }
        let t0 = Date()
        let value = try body()
        log("\(label): \(String(format: "%.2f", -t0.timeIntervalSinceNow * 1000))ms")
        return value
    }

    private static func write(_ level: String, _ message: String, file: String, line: Int, function: String) {
        let fname = (file as NSString).lastPathComponent
        let text = "[\(tsFormatter.string(from: Date()))] [\(level)] [\(fname):\(line) \(function)] \(message)\n"
        queue.sync {
            if handle == nil {
                if !FileManager.default.fileExists(atPath: logPath) {
                    let parent = URL(fileURLWithPath: logPath).deletingLastPathComponent()
                    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    FileManager.default.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                handle = FileHandle(forWritingAtPath: logPath)
                handle?.seekToEndOfFile()
            }
            if let data = text.data(using: .utf8) {
                handle?.write(data)
            }
            if level == "DEBUG" {
                FileHandle.standardError.write(data(text))
            }
        }
    }

    private static func data(_ s: String) -> Data { Data(s.utf8) }
}

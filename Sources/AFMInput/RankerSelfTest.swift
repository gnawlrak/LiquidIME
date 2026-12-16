import Foundation

enum RankerSelfTest {
    private struct Failure: LocalizedError {
        var errorDescription: String? { message }
        let message: String
    }

    private static func fixtureURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["LIQUID_RANKER_EVAL_PATH"] {
            return URL(fileURLWithPath: override)
        }
        if let bundled = Bundle.main.url(forResource: "ranker-eval", withExtension: "tsv") {
            return bundled
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Data/ranker-eval.tsv")
        return FileManager.default.fileExists(atPath: cwd.path) ? cwd : nil
    }

    static func run() throws {
        guard let url = fixtureURL(),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw Failure(message: "missing Data/ranker-eval.tsv")
        }
        var passed = 0
        var total = 0
        var totalMs = 0.0
        for line in source.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 4 else { continue }
            let context = String(fields[0])
            let correct = String(fields[1])
            let wrong = String(fields[2])
            let codes = fields[3].split(separator: ",").map(String.init)
            guard correct.count == codes.count, wrong.count == codes.count else { continue }
            let started = Date()
            guard let scores = NeuralRanker.shared.scores(
                input: "eval", context: context, candidates: [correct, wrong],
                segments: [codes, codes]) else {
                throw Failure(message: "Core ML scores unavailable")
            }
            totalMs += -started.timeIntervalSinceNow * 1000
            total += 1
            if scores[0] > scores[1] { passed += 1 }
        }
        let accuracy = total == 0 ? 0 : Double(passed) / Double(total)
        let ms = total == 0 ? 0 : totalMs / Double(total)
        print(String(format: "PASS ranker %d/%d (%.1f%%) avg=%.2fms",
                     passed, total, accuracy * 100, ms))
        guard total >= 200, accuracy >= 0.80 else {
            throw Failure(message: "ranker accuracy below 80%")
        }
    }
}

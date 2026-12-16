import Foundation
import RimeKit

enum IMEBench {
    private struct Metrics {
        var total = 0
        var baselineTop1 = 0
        var enhancedTop1 = 0
        var baselineTop3 = 0
        var enhancedTop3 = 0
        var decodedTop1 = 0
        var decodedTop3 = 0
        var decodeMs = 0.0

        mutating func add(baseline: [String], decoded: [String], enhanced: [String],
                          target: String, ms: Double) {
            total += 1
            if baseline.first == target { baselineTop1 += 1 }
            if enhanced.first == target { enhancedTop1 += 1 }
            if baseline.prefix(3).contains(target) { baselineTop3 += 1 }
            if enhanced.prefix(3).contains(target) { enhancedTop3 += 1 }
            if decoded.first == target { decodedTop1 += 1 }
            if decoded.prefix(3).contains(target) { decodedTop3 += 1 }
            decodeMs += ms
        }

        func line(_ name: String) -> String {
            let n = Double(max(1, total))
            return "\(name)\t\(total)\t\(baselineTop1)\t\(enhancedTop1)\t\(baselineTop3)\t\(enhancedTop3)\t\(decodedTop1)\t\(decodedTop3)\t\(String(format: "%.2f", decodeMs / n))"
        }
    }

    static func blend(rime: [String], decoded: [String], input: String) -> [String] {
        var result = rime
        let known = Set(result)
        var extras = decoded.filter { !known.contains($0) }
        guard !extras.isEmpty else { return result }
        var leader: String?
        if let first = extras.first, PinyinDecoder.shared.shouldLead(first, over: rime.first) {
            leader = extras.removeFirst()
            result.insert(first, at: 0)
        }
        if !extras.isEmpty {
            result.insert(contentsOf: extras, at: min(leader == nil ? 1 : 2, result.count))
        }
        return result
    }

    static func run(casesPath: String, outputPath: String?) throws {
        let source = try String(contentsOfFile: casesPath, encoding: .utf8)
        RimeEngine.shared.prepareAndWait()
        guard RimeEngine.shared.isReady, let session = Optional(RimeEngine.shared.createSession()), session != 0 else {
            throw NSError(domain: "IMEBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "rime unavailable"])
        }
        defer { RimeEngine.shared.destroySession(session) }
        PinyinDecoder.shared.warmup()
        var groups: [String: Metrics] = [:]
        var total = Metrics()
        var report = "group\tinput\ttarget\tbaseline\tenhanced\tbaseline_top3\tenhanced_top3\tms\n"
        for rawLine in source.split(separator: "\n") {
            let fields = rawLine.split(separator: "\t")
            guard fields.count == 3 else { continue }
            let group = String(fields[0])
            let input = String(fields[1])
            let target = String(fields[2])
            RimeEngine.shared.clear(session)
            for scalar in input.unicodeScalars {
                _ = RimeEngine.shared.step(session, keyCode: Int32(scalar.value), mask: 0)
            }
            let baseline = Array((RimeEngine.shared.snapshot(session)?.candidates ?? []).prefix(8).map(\.text))
            let started = Date()
            let decoded = PinyinDecoder.shared.alternatives(
                input: input, context: "", existing: baseline, useModel: true)
            let elapsed = -started.timeIntervalSinceNow * 1000
            let enhanced = blend(rime: baseline, decoded: decoded, input: input)
            groups[group, default: Metrics()].add(
                baseline: baseline, decoded: decoded, enhanced: enhanced, target: target, ms: elapsed)
            total.add(baseline: baseline, decoded: decoded, enhanced: enhanced, target: target, ms: elapsed)
            report += "\(group)\t\(input)\t\(target)\t\(baseline.first ?? "")\t\(enhanced.first ?? "")\t\(baseline.prefix(3).contains(target))\t\(enhanced.prefix(3).contains(target))\t\(String(format: "%.2f", elapsed))\n"
        }
        var summary = "group\tcases\tbase_top1\tenhanced_top1\tbase_top3\tenhanced_top3\tdecoded_top1\tdecoded_top3\tavg_decode_ms\n"
        for group in groups.keys.sorted() {
            summary += groups[group]!.line(group) + "\n"
        }
        summary += total.line("total") + "\n"
        print(summary, terminator: "")
        if let outputPath {
            try (summary + "\n" + report).write(toFile: outputPath, atomically: true, encoding: .utf8)
        }
    }
}

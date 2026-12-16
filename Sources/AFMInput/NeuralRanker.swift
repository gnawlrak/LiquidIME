import CoreML
import Foundation

final class NeuralRanker {
    static let shared = NeuralRanker()
    private let model: MLModel?

    private init() {
        let override = ProcessInfo.processInfo.environment["LIQUID_RANKER_PATH"]
        let url = override.map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.url(forResource: "LiquidRanker", withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "LiquidRanker", withExtension: "mlpackage")
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        model = url.flatMap { try? MLModel(contentsOf: $0, configuration: config) }
    }

    func warmup() {
        _ = scores(input: "nihao", context: "", candidates: ["你好", "拟好"],
                   segments: [["ni", "hao"], ["ni", "hao"]])
    }

    private static func codeID(_ segment: String) -> Int {
        var hash = 0
        for byte in segment.utf8 {
            hash = (hash * 131 + Int(byte)) % 257
        }
        return hash % 36
    }

    func scores(input: String, context: String, candidates: [String],
                segments: [[String]]) -> [Double]? {
        if ProcessInfo.processInfo.environment["LIQUID_DISABLE_RANKER"] == "1" { return nil }
        guard let model, (1...8).contains(candidates.count),
              candidates.count == segments.count,
              input.utf8.allSatisfy({ (97...122).contains($0) }),
              let tokens = try? MLMultiArray(shape: [8, 16, 3], dataType: .int32) else { return nil }
        let buffer = tokens.dataPointer.assumingMemoryBound(to: Int32.self)
        buffer.update(repeating: 0, count: tokens.count)
        let prefix = context.unicodeScalars.filter { (0x4e00...0x9fff).contains($0.value) }.suffix(12)
        for row in 0..<8 {
            let phrase = candidates[min(row, candidates.count - 1)].unicodeScalars
            let codes = segments[min(row, segments.count - 1)]
            guard !phrase.isEmpty, phrase.count == codes.count,
                  phrase.allSatisfy({ (0x4e00...0x9fff).contains($0.value) }) else { return nil }
            let contextItems = prefix.map { ($0, Optional<String>.none) }
            let phraseItems = zip(phrase, codes).map { ($0, Optional($1)) }
            let text = Array((contextItems + phraseItems).suffix(16))
            var previous = 0
            var codeMode = false
            for (index, item) in text.enumerated() {
                let offset = (row * 16 + index) * 3
                let value = Int(item.0.value) - 0x4e00 + 1
                buffer[offset] = Int32(value)
                buffer[offset + 1] = Int32((previous * 1009 + value) % 65536)
                if item.0.properties.isIdeographic, item.1 != nil { codeMode = true }
                let feature = item.0.properties.isIdeographic && codeMode
                    ? 2 + Self.codeID(item.1 ?? "") * 2
                    : 1
                buffer[offset + 2] = Int32(feature)
                previous = value
            }
        }
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["tokens": tokens]),
              let output = try? model.prediction(from: features).featureValue(for: "scores")?.multiArrayValue,
              output.count >= candidates.count else { return nil }
        let values = candidates.indices.map { output[$0].doubleValue }
        return values.allSatisfy(\.isFinite) ? values : nil
    }
}

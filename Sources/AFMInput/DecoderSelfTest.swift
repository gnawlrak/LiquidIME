import Foundation

enum DecoderSelfTest {
    private struct Failure: LocalizedError {
        var errorDescription: String? { message }
        let message: String
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func run() throws {
        let decoder = PinyinDecoder.shared
        let cases: [(String, String)] = [
            ("surufa", "输入法"),
            ("srf", "输入法"),
            ("wxiangqubeijing", "我想去北京"),
            ("zhegeappzenmeyong", "这个App怎么用")
        ]
        for (input, expected) in cases {
            let result = decoder.alternatives(input: input, context: "", existing: [], useModel: true)
            try check(result.contains(expected), "\(input) missing \(expected): \(result)")
        }
        try check(decoder.shouldLead("这个App怎么用", over: "这个挨批评怎么用"), "mixed input not promoted")
        try check(!decoder.shouldLead("南京", over: "蓝鲸"), "fuzzy pronunciation replaced exact head")
        let exactExtras = decoder.alternatives(
            input: "lanjing", context: "", existing: ["蓝鲸"], useModel: true)
        try check(!exactExtras.contains(where: { decoder.shouldLead($0, over: "蓝鲸") }),
                  "correction displaced an exact dictionary word: \(exactExtras)")
        let tech = decoder.alternatives(
            input: "xiugaikehuduanhuanjing", context: "",
            existing: ["修改客户端环境"], useModel: true)
        try check(!tech.contains("修改AI客户端环境"), "pinyin boundary split into false English term: \(tech)")
        let scores = NeuralRanker.shared.scores(
            input: "lanjing", context: "我们去了海洋馆看", candidates: ["蓝鲸", "南京"],
            segments: [["lan", "jing"], ["lan", "jing"]])
        try check(scores?.count == 2 && scores!.allSatisfy(\.isFinite), "Core ML scores unavailable")
        let started = Date()
        for _ in 0..<10 {
            _ = NeuralRanker.shared.scores(
                input: "wjdky", context: "我觉得", candidates: ["我觉得可以", "未经都可以"],
                segments: [["wo", "jue", "de", "ke", "yi"], ["wei", "jing", "du", "ke", "yi"]])
        }
        let ms = -started.timeIntervalSinceNow * 1000 / 10
        print(String(format: "PASS decoder + Core ML (%.2f ms/rerank)", ms))
    }
}

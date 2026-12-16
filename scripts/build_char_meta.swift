import Foundation

// 从本机 Rime 数据 + Unihan 生成候选分类所需的单字元数据：
//   char <TAB> strokes <TAB> radicalNum <TAB> decomp <TAB> radicalCode
// strokes  = 五笔画 dict 的码长（h/s/p/n/z）
// radicalNum = Unihan kRSUnicode 的部首编号（1-214，用于真部首分组）
// decomp   = 部件拆字 dict 的单字拆解码，如 好 → nv'zi
// radicalCode = 拆解码的第一个部件，如 好 → nv
// 输出给 Liquid 候选网格的「部首/笔画/拆字」页使用。

let fm = FileManager.default
let strokePath = "/Library/Input Methods/Squirrel.app/Contents/SharedSupport/stroke.dict.yaml"
let radicalPath = NSHomeDirectory() + "/Library/Rime/radical_pinyin.dict.yaml"
let unihanPath = ProcessInfo.processInfo.environment["UNIHAN_SRC"]
    ?? (FileManager.default.fileExists(atPath: "Data/Unihan_IRGSources.txt")
        ? "Data/Unihan_IRGSources.txt" : "/tmp/Unihan_IRGSources.txt")
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Data"
let outPath = outDir + "/char-meta.tsv"

guard let strokeText = try? String(contentsOfFile: strokePath, encoding: .utf8) else {
    fatalError("missing \(strokePath)")
}
guard let radicalText = try? String(contentsOfFile: radicalPath, encoding: .utf8) else {
    fatalError("missing \(radicalPath)")
}

var strokes: [String: Int] = [:]
for line in strokeText.split(separator: "\n") {
    if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("---") || line.contains(":") { continue }
    let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
    guard parts.count >= 2 else { continue }
    let ch = String(parts[0])
    guard ch.count == 1 else { continue }
    let count = parts[1].filter { "hspnz".contains($0) }.count
    if count > 0 { strokes[ch] = count }
}

var unihanStrokes: [String: Int] = [:]
var unihanRadicals: [String: Int] = [:]
if let unihanText = try? String(contentsOfFile: unihanPath, encoding: .utf8) {
    for line in unihanText.split(separator: "\n") {
        if line.hasPrefix("#") { continue }
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0].hasPrefix("U+") else { continue }
        guard let scalarValue = UInt32(parts[0].dropFirst(2), radix: 16),
              let scalar = Unicode.Scalar(scalarValue) else { continue }
        let char = Character(String(scalar))
        switch parts[1] {
        case "kRSUnicode":
            let value = parts[2].split(separator: " ").first.map(String.init) ?? ""
            let number = value.split(separator: ".").first.map(String.init) ?? ""
            if let n = Int(number.replacingOccurrences(of: "'", with: "")) {
                unihanRadicals[String(char)] = n
            }
        case "kTotalStrokes":
            let value = parts[2].split(separator: " ").first.map(String.init) ?? ""
            if let n = Int(value) { unihanStrokes[String(char)] = n }
        default:
            break
        }
    }
} else {
    print("warning: missing \(unihanPath)，部首编号将为空")
}

var decomp: [String: (code: String, radical: String)] = [:]
for line in radicalText.split(separator: "\n") {
    if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("---") || line.contains(":") { continue }
    let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
    guard parts.count >= 2 else { continue }
    let ch = String(parts[0])
    guard ch.count == 1 else { continue }
    let code = String(parts[1])
    guard !code.isEmpty else { continue }
    let radical = code.split(separator: "'").first.map(String.init) ?? code
    if let existing = decomp[ch], existing.code.count <= code.count { continue }
    decomp[ch] = (code, radical)
}

let all = Set(strokes.keys).union(decomp.keys).sorted()
var out = "char\tstrokes\tradicalNum\tdecomp\tradicalCode\n"
out.reserveCapacity(all.count * 24)
for ch in all {
    let s = (unihanStrokes[ch] ?? strokes[ch]).map(String.init) ?? ""
    let rn = unihanRadicals[ch].map(String.init) ?? ""
    let d = decomp[ch]?.code ?? ""
    let r = decomp[ch]?.radical ?? ""
    out += "\(ch)\t\(s)\t\(rn)\t\(d)\t\(r)\n"
}
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
try out.write(toFile: outPath, atomically: true, encoding: .utf8)
print("char-meta: \(all.count) chars → \(outPath)")

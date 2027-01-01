import Foundation
import IMECore

enum GridCategory: String, CaseIterable, Identifiable {
    case frequency
    case radical
    case stroke
    case emoji
    case decompose

    var id: String { rawValue }
    var title: String {
        switch self {
        case .frequency: return "词频"
        case .radical: return "部首"
        case .stroke: return "笔画"
        case .emoji: return "表情"
        case .decompose: return "拆字"
        }
    }
}

struct CharMeta {
    let strokes: Int?
    let radicalNumber: Int?
    let decomp: String?
    let radical: String?
}

/// 候选网格分类用的单字元数据（由 scripts/build_char_meta.swift 生成）。
final class CharMetaStore {
    static let shared = CharMetaStore()

    private(set) var count = 0
    private var map: [Character: CharMeta] = [:]

    private init() {
        guard let url = Bundle.main.url(forResource: "char-meta", withExtension: "tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            DebugLog.log("char-meta: 未打包（部首/笔画/拆字分类不可用）")
            return
        }
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 4, fields[0].count == 1, let ch = fields[0].first else { continue }
            map[ch] = CharMeta(
                strokes: Int(fields[1]),
                radicalNumber: Int(fields[2]),
                decomp: fields[3].isEmpty ? nil : String(fields[3]),
                radical: fields[4].isEmpty ? nil : String(fields[4]))
        }
        count = map.count
        DebugLog.log("char-meta: 已加载 \(count) 个单字")
    }

    func meta(for text: String) -> CharMeta? {
        guard let first = text.first else { return nil }
        return map[first]
    }

    static func isEmoji(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            $0.properties.isEmojiPresentation || $0.properties.isEmoji
        }
    }

    func isEmoji(_ text: String) -> Bool {
        Self.isEmoji(text)
    }

    /// 拆字/部首码是部件拼音，能映射到常见部首字形就显示字形。
    func radicalLabel(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return Self.radicalGlyphs[code] ?? code
    }

    func radicalGlyph(number: Int?) -> String? {
        guard let number else { return nil }
        return Self.radicalGlyphsByNumber[number]
    }

    /// 拆字码转成短横式：ren'er → ren+er；网格一行放得下。
    func decompLabel(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return String(code.replacingOccurrences(of: "'", with: "+").prefix(8))
    }

    private static let radicalGlyphs: [String: String] = [
        "ren": "亻", "nv": "女", "nan": "男", "zi": "子", "kou": "口",
        "mu": "木", "shui": "氵", "huo": "火", "tu": "土", "cao": "艹",
        "zhu": "竹", "si": "纟", "yan": "讠", "xin": "忄", "shou": "扌",
        "dao": "刂", "yi": "衤", "shi": "石", "wang": "王", "ri": "日",
        "yue": "月", "tian": "田", "li": "力", "da": "大", "xiao": "小",
        "che": "车", "ma": "马", "niao": "鸟", "yu": "鱼", "chong": "虫",
        "jin": "钅", "mi": "米", "zou": "走", "zu": "足", "shen": "身",
        "men": "门", "bao": "宀", "guang": "广", "bing": "冫", "shui4": "氵",
        "shi4": "礻", "yi1": "一", "er4": "二", "san1": "三", "si4": "四",
        "wu3": "五", "liu4": "六", "qi1": "七", "ba1": "八", "jiu3": "九",
        "shi2": "十", "bai3": "白", "hei1": "黑", "hong2": "红", "qing1": "青"
    ]

    /// 214 康熙部首；显示时用常见简体/偏旁变体覆盖。
    private static let kangxiString = "一丨丶丿乙亅二亠人儿入八冂冖冫几凵刀力勹匕匚匸十卜卩厂厶又口囗土士夂夊夕大女子宀寸小尢尸屮山巛工己巾干幺广廴廾弋弓彐彡彳心戈戶手支攴文斗斤方无日曰月木欠止歹殳毋比毛氏气水火爪父爻爿片牙牛犬玄玉瓜瓦甘生用田疋疒癶白皮皿目矛矢石示禸禾穴立竹米糸缶网羊羽老而耒耳聿肉臣自至臼舌舛舟艮色艸虍虫血行衣西见角言谷豆豕豸贝赤走足身车辛辰辵邑酉釆里金长门阜隶隹雨青非面革韦韭音页风飞食首香马骨高髟鬥鬯鬲鬼鱼鸟卤鹿麦麻黄黍黑黹黾鼎鼓鼠鼻齐齿龙龟龠"

    private static let radicalGlyphsByNumber: [Int: String] = {
        var map: [Int: String] = [:]
        for (index, ch) in kangxiString.enumerated() {
            map[index + 1] = String(ch)
        }
        // 偏旁/简化的常用显示形
        map[9] = "亻"
        map[61] = "忄"
        map[64] = "扌"
        map[85] = "氵"
        map[94] = "犭"
        map[113] = "礻"
        map[118] = "⺮"
        map[120] = "纟"
        map[140] = "艹"
        map[145] = "衤"
        map[149] = "讠"
        map[162] = "辶"
        map[163] = "阝"
        map[167] = "钅"
        map[170] = "阝"
        map[184] = "饣"
        map[187] = "马"
        map[195] = "鱼"
        map[196] = "鸟"
        map[199] = "麦"
        map[205] = "黾"
        map[210] = "齐"
        map[211] = "齿"
        map[212] = "龙"
        map[213] = "龟"
        return map
    }()
}

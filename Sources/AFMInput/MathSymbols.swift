import Foundation

struct MathSymbolMatch {
    let symbol: String
    let alias: String
}

enum MathSymbols {
    private struct Entry {
        let alias: String
        let symbol: String
        var upper: String? = nil
    }

    private static let entries: [Entry] = [
        .init(alias: "alpha", symbol: "α", upper: "Α"),
        .init(alias: "beta", symbol: "β", upper: "Β"),
        .init(alias: "gamma", symbol: "γ", upper: "Γ"),
        .init(alias: "delta", symbol: "δ", upper: "Δ"),
        .init(alias: "epsilon", symbol: "ε", upper: "Ε"),
        .init(alias: "varepsilon", symbol: "ε"),
        .init(alias: "zeta", symbol: "ζ", upper: "Ζ"),
        .init(alias: "eta", symbol: "η", upper: "Η"),
        .init(alias: "theta", symbol: "θ", upper: "Θ"),
        .init(alias: "vartheta", symbol: "ϑ"),
        .init(alias: "iota", symbol: "ι", upper: "Ι"),
        .init(alias: "kappa", symbol: "κ", upper: "Κ"),
        .init(alias: "lambda", symbol: "λ", upper: "Λ"),
        .init(alias: "mu", symbol: "μ", upper: "Μ"),
        .init(alias: "nu", symbol: "ν", upper: "Ν"),
        .init(alias: "xi", symbol: "ξ", upper: "Ξ"),
        .init(alias: "omicron", symbol: "ο", upper: "Ο"),
        .init(alias: "pi", symbol: "π", upper: "Π"),
        .init(alias: "rho", symbol: "ρ", upper: "Ρ"),
        .init(alias: "sigma", symbol: "σ", upper: "Σ"),
        .init(alias: "varsigma", symbol: "ς"),
        .init(alias: "tau", symbol: "τ", upper: "Τ"),
        .init(alias: "upsilon", symbol: "υ", upper: "Υ"),
        .init(alias: "phi", symbol: "φ", upper: "Φ"),
        .init(alias: "fai", symbol: "φ", upper: "Φ"),  // φ 的中文读音
        .init(alias: "pai", symbol: "π", upper: "Π"),  // π 的中文读音
        .init(alias: "varphi", symbol: "ϕ"),
        .init(alias: "chi", symbol: "χ", upper: "Χ"),
        .init(alias: "psi", symbol: "ψ", upper: "Ψ"),
        .init(alias: "omega", symbol: "ω", upper: "Ω"),
        .init(alias: "pm", symbol: "±"),
        .init(alias: "mp", symbol: "∓"),
        .init(alias: "times", symbol: "×"),
        .init(alias: "div", symbol: "÷"),
        .init(alias: "cdot", symbol: "·"),
        .init(alias: "ast", symbol: "∗"),
        .init(alias: "star", symbol: "⋆"),
        .init(alias: "circ", symbol: "∘"),
        .init(alias: "bullet", symbol: "•"),
        .init(alias: "le", symbol: "≤"),
        .init(alias: "leq", symbol: "≤"),
        .init(alias: "ge", symbol: "≥"),
        .init(alias: "geq", symbol: "≥"),
        .init(alias: "ne", symbol: "≠"),
        .init(alias: "neq", symbol: "≠"),
        .init(alias: "approx", symbol: "≈"),
        .init(alias: "equiv", symbol: "≡"),
        .init(alias: "cong", symbol: "≅"),
        .init(alias: "sim", symbol: "∼"),
        .init(alias: "propto", symbol: "∝"),
        .init(alias: "ll", symbol: "≪"),
        .init(alias: "gg", symbol: "≫"),
        .init(alias: "subset", symbol: "⊂"),
        .init(alias: "supset", symbol: "⊃"),
        .init(alias: "subseteq", symbol: "⊆"),
        .init(alias: "supseteq", symbol: "⊇"),
        .init(alias: "in", symbol: "∈"),
        .init(alias: "notin", symbol: "∉"),
        .init(alias: "ni", symbol: "∋"),
        .init(alias: "emptyset", symbol: "∅"),
        .init(alias: "varnothing", symbol: "∅"),
        .init(alias: "forall", symbol: "∀"),
        .init(alias: "exists", symbol: "∃"),
        .init(alias: "nexists", symbol: "∄"),
        .init(alias: "neg", symbol: "¬"),
        .init(alias: "land", symbol: "∧"),
        .init(alias: "lor", symbol: "∨"),
        .init(alias: "implies", symbol: "⇒"),
        .init(alias: "iff", symbol: "⇔"),
        .init(alias: "therefore", symbol: "∴"),
        .init(alias: "because", symbol: "∵"),
        .init(alias: "cup", symbol: "∪"),
        .init(alias: "cap", symbol: "∩"),
        .init(alias: "setminus", symbol: "∖"),
        .init(alias: "oplus", symbol: "⊕"),
        .init(alias: "otimes", symbol: "⊗"),
        .init(alias: "odot", symbol: "⊙"),
        .init(alias: "perp", symbol: "⊥"),
        .init(alias: "parallel", symbol: "∥"),
        .init(alias: "angle", symbol: "∠"),
        .init(alias: "triangle", symbol: "△"),
        .init(alias: "square", symbol: "□"),
        .init(alias: "degree", symbol: "°"),
        .init(alias: "prime", symbol: "′"),
        .init(alias: "dprime", symbol: "″"),
        .init(alias: "ldots", symbol: "…"),
        .init(alias: "dots", symbol: "…"),
        .init(alias: "cdots", symbol: "⋯"),
        .init(alias: "sum", symbol: "∑"),
        .init(alias: "prod", symbol: "∏"),
        .init(alias: "int", symbol: "∫"),
        .init(alias: "iint", symbol: "∬"),
        .init(alias: "iiint", symbol: "∭"),
        .init(alias: "oint", symbol: "∮"),
        .init(alias: "partial", symbol: "∂"),
        .init(alias: "nabla", symbol: "∇"),
        .init(alias: "infty", symbol: "∞"),
        .init(alias: "inf", symbol: "∞"),
        .init(alias: "sqrt", symbol: "√"),
        .init(alias: "to", symbol: "→"),
        .init(alias: "arrow", symbol: "→"),
        .init(alias: "rightarrow", symbol: "→"),
        .init(alias: "leftarrow", symbol: "←"),
        .init(alias: "leftrightarrow", symbol: "↔"),
        .init(alias: "mapsto", symbol: "↦"),
        .init(alias: "uparrow", symbol: "↑"),
        .init(alias: "downarrow", symbol: "↓"),
        .init(alias: "updownarrow", symbol: "↕"),
        .init(alias: "hbar", symbol: "ℏ"),
        .init(alias: "ell", symbol: "ℓ"),
        .init(alias: "->", symbol: "→"),
        .init(alias: "<-", symbol: "←"),
        .init(alias: "<->", symbol: "↔"),
        .init(alias: "=>", symbol: "⇒"),
        .init(alias: "<=>", symbol: "⇔"),
        .init(alias: "<=", symbol: "≤"),
        .init(alias: ">=", symbol: "≥"),
        .init(alias: "!=", symbol: "≠"),
        .init(alias: "+-", symbol: "±"),
    ]

    /// 符号模式空查询的预览:全希腊字母在前 + 常用数学符号,让用户浏览即可见、不必背别名
    private static let defaultAliases = [
        "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta",
        "iota", "kappa", "lambda", "mu", "nu", "xi", "omicron", "pi",
        "rho", "sigma", "tau", "upsilon", "phi", "chi", "psi", "omega",
        "pm", "times", "div", "degree", "ne", "approx", "sum", "int",
        "sqrt", "infty", "to", "forall", "exists",
    ]

    static func matches(for query: String, limit: Int = 16) -> [MathSymbolMatch] {
        let raw = query
        let q = raw.lowercased()
        let preferUpper = raw.unicodeScalars.contains {
            CharacterSet.uppercaseLetters.contains($0)
        }

        let candidates: [(Entry, Int)] = q.isEmpty
            ? defaultAliases.compactMap { alias in
                entries.enumerated().first { $0.element.alias == alias }
                    .map { ($0.element, $0.offset) }
            }
            : entries.enumerated().compactMap { index, entry in
                let alias = entry.alias.lowercased()
                return alias.hasPrefix(q) ? (entry, index) : nil
            }

        let sorted: [(Entry, Int)] = q.isEmpty ? candidates : candidates.sorted { lhs, rhs in
            func rank(_ pair: (Entry, Int)) -> (Int, Int, Int, Int) {
                let alias = pair.0.alias.lowercased()
                let closeness = alias == q ? 0 : (alias.hasPrefix(q) ? 1 : 2)
                let upperRank = preferUpper && pair.0.upper != nil ? 0 : 1
                return (closeness, upperRank, alias.count, pair.1)
            }
            return rank(lhs) < rank(rhs)
        }

        var seen = Set<String>()
        var result: [MathSymbolMatch] = []
        for (entry, _) in sorted {
            let symbol = preferUpper ? (entry.upper ?? entry.symbol) : entry.symbol
            if seen.insert(symbol).inserted {
                result.append(MathSymbolMatch(symbol: symbol, alias: entry.alias))
            }
            if result.count >= limit { break }
        }
        return result
    }

    /// 普通打字流直打符号:查询与别名精确相等(大小写不敏感)时返回对应符号。
    /// 调用方(InputController.symbolExtras)要求 ≥3 字母,避免 mu/pi/xi/ni 这类与拼音音节撞码
    static func exactMatches(for query: String) -> [MathSymbolMatch] {
        let q = query.lowercased()
        guard q.count >= 3 else { return [] }
        return matches(for: q, limit: 8).filter { $0.alias == q }
    }
}

import Foundation

/// 候选栏计算器求值器 —— 【休眠,未接线】2026-12-13 用户决定计算器暂不下放打字流,
/// InputController 侧接线已拆除;本文件的求值器经 15 项单测验证(/tmp/mathtest.swift 思路:
/// 递归下降算式 + 离线单位换算),恢复功能时重新在 handleRimeKey 前挂 handleMathKey 即可。
/// 算式 = 自写递归下降求值(NSExpression 对非法输入抛 ObjC 异常,Swift 不可捕获,弃用);
/// 单位换算 = 离线换算表。均无网络依赖。
enum MathMode {

    // MARK: - 候选生成

    /// 返回候选 (display, commit);buffer 允许带 '=' 触发前缀。空 = 无结果
    static func candidates(for buffer: String) -> [(display: String, commit: String)] {
        var out: [(String, String)] = []
        var expr = buffer
        if expr.hasPrefix("=") { expr = String(expr.dropFirst()) }
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first.isNumber else { return [] }

        // 单位换算(纯 数字+单位)
        if let convs = unitConversions(trimmed) {
            out.append(contentsOf: convs)
        }

        // 算式:含运算符且整串可求值
        if trimmed.contains(where: { "+-*/^%".contains($0) }), let value = arithmeticResult(trimmed) {
            out.insert((format(value, grouping: true), format(value, grouping: true)), at: 0)
        }
        return out
    }

    // MARK: - 算式求值(递归下降)

    /// 返回 nil 表示不是合法完整表达式(尾随运算符、括号不闭合、除零等)
    static func arithmeticResult(_ expr: String) -> Double? {
        let chars = Array(expr.filter { !$0.isWhitespace })
        guard !chars.isEmpty else { return nil }
        var pos = 0
        func peek() -> Character? { pos < chars.count ? chars[pos] : nil }
        func advance() { pos += 1 }

        func parseExpression() -> Double? {
            guard var left = parseTerm() else { return nil }
            while let op = peek(), op == "+" || op == "-" {
                advance()
                guard let right = parseTerm() else { return nil }
                left = op == "+" ? left + right : left - right
            }
            return left
        }
        func parseTerm() -> Double? {
            guard var left = parseFactor() else { return nil }
            while let op = peek(), op == "*" || op == "/" || op == "%" {
                advance()
                guard let right = parseFactor() else { return nil }
                switch op {
                case "*": left *= right
                case "/": guard right != 0 else { return nil }; left /= right
                default: left = left.truncatingRemainder(dividingBy: right)
                }
            }
            return left
        }
        func parseFactor() -> Double? {   // ^ 右结合
            guard let base = parseUnary() else { return nil }
            if peek() == "^" {
                advance()
                guard let exponent = parseFactor() else { return nil }
                return pow(base, exponent)
            }
            return base
        }
        func parseUnary() -> Double? {
            if peek() == "-" { advance(); return parseUnary().map { -$0 } }
            if peek() == "+" { advance(); return parseUnary() }
            return parsePrimary()
        }
        func parsePrimary() -> Double? {
            guard let c = peek() else { return nil }
            if c == "(" {
                advance()
                guard let v = parseExpression(), peek() == ")" else { return nil }
                advance()
                return v
            }
            guard c.isNumber || c == "." else { return nil }
            var num = ""
            while let d = peek(), d.isNumber || d == "." {
                num.append(d)
                advance()
            }
            return Double(num)
        }

        let value = parseExpression()
        guard value != nil, pos == chars.count else { return nil }   // 整串必须消耗完
        return value
    }

    // MARK: - 格式化

    static func format(_ value: Double, grouping: Bool, maxFraction: Int = 6) -> String {
        if value == value.rounded() && abs(value) < 1e15 {
            let i = Int64(value)
            if grouping {
                let f = NumberFormatter()
                f.numberStyle = .decimal
                f.usesGroupingSeparator = true
                return f.string(from: NSNumber(value: i)) ?? String(i)
            }
            return String(i)
        }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = grouping
        f.maximumFractionDigits = maxFraction
        f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: value)) ?? String(value)
    }

    // MARK: - 单位换算(离线表)

    private struct UnitDef {
        let names: [String]
        let toBase: Double
        let display: String
    }

    /// 按声明序 = 常用序;换算结果按「显示长度短者优先」截 3 个
    private static let unitGroups: [[UnitDef]] = [
        [ // 长度 → 米
            UnitDef(names: ["km"], toBase: 1000, display: "km"),
            UnitDef(names: ["m"], toBase: 1, display: "m"),
            UnitDef(names: ["cm"], toBase: 0.01, display: "cm"),
            UnitDef(names: ["mm"], toBase: 0.001, display: "mm"),
            UnitDef(names: ["mile", "mi"], toBase: 1609.344, display: "mile"),
            UnitDef(names: ["ft"], toBase: 0.3048, display: "ft"),
            UnitDef(names: ["inch", "in"], toBase: 0.0254, display: "inch"),
        ],
        [ // 质量 → 千克
            UnitDef(names: ["t"], toBase: 1000, display: "t"),
            UnitDef(names: ["kg"], toBase: 1, display: "kg"),
            UnitDef(names: ["jin"], toBase: 0.5, display: "斤"),
            UnitDef(names: ["g"], toBase: 0.001, display: "g"),
            UnitDef(names: ["mg"], toBase: 1e-6, display: "mg"),
            UnitDef(names: ["lb"], toBase: 0.45359237, display: "lb"),
            UnitDef(names: ["oz"], toBase: 0.0283495231, display: "oz"),
        ],
        [ // 体积 → 升
            UnitDef(names: ["l"], toBase: 1, display: "L"),
            UnitDef(names: ["ml"], toBase: 0.001, display: "mL"),
            UnitDef(names: ["gal"], toBase: 3.785411784, display: "gal"),
        ],
        [ // 数据 → 字节
            UnitDef(names: ["tb"], toBase: 1_099_511_627_776, display: "TB"),
            UnitDef(names: ["gb"], toBase: 1_073_741_824, display: "GB"),
            UnitDef(names: ["mb"], toBase: 1_048_576, display: "MB"),
            UnitDef(names: ["kb"], toBase: 1024, display: "KB"),
        ],
        [ // 速度 → km/h
            UnitDef(names: ["kmh", "kph"], toBase: 1, display: "km/h"),
            UnitDef(names: ["mps"], toBase: 3.6, display: "m/s"),
        ],
    ]

    /// 解析「数字+单位」:返回换算候选;非该形态返回 nil
    static func unitConversions(_ buffer: String) -> [(display: String, commit: String)]? {
        let s = buffer.lowercased().trimmingCharacters(in: .whitespaces)
        let letters = String(s.reversed().prefix(while: { $0.isLetter }).reversed())
        guard !letters.isEmpty else { return nil }
        let numPart = String(s.prefix(s.count - letters.count)).trimmingCharacters(in: .whitespaces)
        guard let value = Double(numPart) else { return nil }

        // 温度:非线性,单独分支
        if ["c", "f", "k"].contains(letters) {
            return temperatureConversions(value, from: letters)
        }

        guard let group = unitGroups.first(where: { g in g.contains { $0.names.contains(letters) } }),
              let src = group.first(where: { $0.names.contains(letters) }) else { return nil }
        let baseValue = value * src.toBase
        var out: [(display: String, commit: String, scale: Double)] = []
        for dst in group where dst.display != src.display {
            let converted = baseValue / dst.toBase
            guard converted != 0 else { continue }
            let text = conversionText(converted)
            out.append(("\(text) \(dst.display)", "\(text)\(dst.display)", abs(log10(abs(converted)))))
        }
        // 人类量级优先:|log10| 距 0 越近越可读(100km → mile 先于 m/cm)
        out.sort { $0.scale < $1.scale }
        return out.prefix(3).map { ($0.display, $0.commit) }
    }

    private static func conversionText(_ v: Double) -> String {
        let t = format(v, grouping: false, maxFraction: 2)
        if Double(t) == 0 || Double(t) == nil, v != 0 {
            return format(v, grouping: false, maxFraction: 6)
        }
        return t
    }

    private static func temperatureConversions(_ value: Double, from unit: String) -> [(display: String, commit: String)]? {
        func toCelsius(_ v: Double, _ u: String) -> Double {
            switch u {
            case "f": return (v - 32) / 1.8
            case "k": return v - 273.15
            default: return v
            }
        }
        let c = toCelsius(value, unit)
        var out: [(String, String)] = []
        let f = c * 1.8 + 32
        let k = c + 273.15
        // 与输入最常用的目标优先:c→℉、f→℃、k→℃,再补第三个
        if unit != "f" {
            out.append(("\(format(f, grouping: false))℉", "\(format(f, grouping: false))℉"))
        }
        if unit != "c" {
            out.append(("\(format(c, grouping: false))℃", "\(format(c, grouping: false))℃"))
        }
        if unit != "k" {
            out.append(("\(format(k, grouping: false))K", "\(format(k, grouping: false))K"))
        }
        return out.isEmpty ? nil : out
    }
}

import Foundation
import RimeKit

enum LearningSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func run() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("liquid-learning-\(UUID().uuidString)")
        let engine = RimeEngine.shared
        engine.prepareAndWait(userDirectory: directory.appendingPathComponent("Rime"))
        let session = engine.createSession()
        guard session != 0 else { throw Failure(message: "isolated Rime session unavailable") }
        defer { engine.destroySession(session) }

        func type(_ input: String) throws -> RimeSnapshot {
            engine.clear(session)
            for scalar in input.unicodeScalars { _ = engine.step(session, keyCode: Int32(scalar.value), mask: 0) }
            guard let snap = engine.snapshot(session), !snap.candidates.isEmpty else { throw Failure(message: "no candidates for \(input)") }
            return snap
        }

        let file = directory.appendingPathComponent("ranking.json")
        let old = ["nh\u{1F}你好": 99]
        try JSONEncoder().encode(old).write(to: file, options: .atomic)
        let history = PersonalRanking(fileURL: file)
        try check(history.snapshot == old, "legacy frequencies failed to load")

        typealias Candidate = InputController.BarCandidate
        for input in ["nh", "shangshi"] {
            let snap = try type(input)
            let flat = engine.collectCandidates(session, maxPages: InputController.gridMaxPages).0
            let head = snap.candidates[0].text
            guard let pick = flat.first(where: {
                $0.page > 0 && $0.text != head && $0.text.count == 2 && $0.text.unicodeScalars.allSatisfy(\.properties.isIdeographic)
            }) else { throw Failure(message: "missing second-page word for \(input)") }
            let accept = engine.selectAt(session, page: pick.page, indexInPage: pick.indexInPage, currentPage: snap.page, expectedText: pick.text)
            try check(accept.handled && accept.commit == pick.text, "grid selection did not commit \(pick.text)")
            let consumed = PersonalRanking.consumedInput(before: snap.preedit, remaining: accept.snapshot?.preedit ?? "")
            try check(consumed == input, "wrong learned input for \(input)")
            history.record(input: consumed, candidate: pick.text, explicit: true)
            history.record(input: input, candidate: head, explicit: false)
            _ = history.merge([input + "\u{1F}" + head: 99])

            func bar(_ pool: [RimeEngine.FlatCandidate]) -> [Candidate] {
                let first = pool.filter { $0.page == 0 }
                let boosts = InputController.boosts(from: pool, outside: Set(first.map(\.text)), for: input, short: input == "nh", ranking: history)
                return (first + boosts).map { Candidate(text: $0.text, rime: $0, isAI: $0.text == head, extra: nil) }
            }

            let items = bar(flat)
            let learned = Candidate.arrange(items, for: input, ranking: history, keeping: nil, defaultIndex: 0)
            try check(learned.selected == 0 && learned.items.first?.rime?.page == pick.page && learned.items.first?.text == pick.text,
                      "one choice did not promote and focus the off-page word")
            let grid = history.ordered(flat, for: input) { $0.text }
            try check(grid.first?.text == pick.text, "grid and bar disagree")
            let focused = Candidate.arrange(items, for: input, ranking: history, keeping: items.first, defaultIndex: 0)
            try check(focused.items[focused.selected].text == head, "async refresh stole manual focus")

            let again = try type(input)
            let next = Candidate.arrange(bar(engine.collectCandidates(session, maxPages: InputController.gridMaxPages).0), for: input,
                                         ranking: history, keeping: nil, defaultIndex: 0)
            guard let source = next.items[next.selected].rime else { throw Failure(message: "lost Rime position") }
            let stale = engine.selectAt(session, page: source.page, indexInPage: source.indexInPage, currentPage: again.page, expectedText: "invalid")
            try check(!stale.handled && stale.snapshot?.page == again.page, "stale position changed the composition")
            let space = engine.selectAt(session, page: source.page, indexInPage: source.indexInPage, currentPage: again.page, expectedText: source.text)
            try check(space.commit == pick.text, "highlight and commit disagree")
            print("PASS \(input)  手选「\(pick.text)」一次，下一次首选和空格均为「\(pick.text)」")

            history.record(input: input, candidate: head, explicit: true)
            history.flush()
            let reload = PersonalRanking(fileURL: file)
            try check(reload.lastChoice(for: input) == head && reload.score(input: input, candidate: head) > reload.score(input: input, candidate: pick.text),
                      "newest explicit choice did not survive reload")
        }

        let long = try type("duodadiandongxi")
        guard let firstWord = engine.collectCandidates(session, maxPages: InputController.gridMaxPages).0.first(where: { $0.text == "多" }) else {
            throw Failure(message: "no partial candidate 多")
        }
        let part = engine.selectAt(session, page: firstWord.page, indexInPage: firstWord.indexInPage, currentPage: long.page, expectedText: firstWord.text)
        let rest = part.snapshot?.preedit ?? ""
        try check(part.handled && PersonalRanking.consumedInput(before: long.preedit, remaining: rest) == "duo" && PersonalRanking.pendingPinyin(rest) == "dadiandongxi",
                  "partial selection learned the untouched suffix")

        history.record(input: "shishi", candidate: "史诗", explicit: true)
        let syllables = ["shi", "shi", "jie", "wei"]
        let prefixes = InputController.lookupPrefixCandidates(session: session, syllables: syllables, existing: [], full: "事实结尾", learned: history.prefixChoices(for: syllables))
        try check(prefixes.contains(where: { $0.commit == "史诗" && $0.consumeSyllables == 2 }), "learned phrase disappeared after appending pinyin")

        history.learnPhrase(key: "jintianzhenhao", phrase: "今天真好")
        history.recordCollocation(prev: "今天", key: "zhen", word: "很")
        history.flush()
        let phraseReload = PersonalRanking(fileURL: file)
        try check(phraseReload.phrase(for: "jintianzhenhao") == "今天真好", "learned phrase did not survive reload")
        let collocationCandidates = [
            Candidate(text: "真", rime: nil, isAI: false, extra: nil),
            Candidate(text: "很", rime: nil, isAI: false, extra: nil)
        ]
        let collocated = Candidate.arrange(collocationCandidates, for: "zhen", ranking: phraseReload, prev: "今天", keeping: nil, defaultIndex: 0)
        try check(collocated.selected == 0 && collocated.items.first?.text == "很", "collocation did not promote and auto-select")

        // 候选栏 leader 提升与异步保焦点回归测试
        let nihaDisplayed = [
            RimeKit.RimeCandidate(text: "里哈", comment: nil),
            RimeKit.RimeCandidate(text: "里", comment: nil),
            RimeKit.RimeCandidate(text: "力", comment: nil),
        ]
        let nihaDecoded = [
            ExtraSuggestion(display: "你啊", commit: "你啊", consumeSyllables: 0),
            ExtraSuggestion(display: "你还", commit: "你还", consumeSyllables: 0),
            ExtraSuggestion(display: "你好", commit: "你好", consumeSyllables: 0),
        ]
        let nihaRanking = PersonalRanking(fileURL: directory.appendingPathComponent("niha-ranking.json"))
        let promoted = InputController.mergeBarCandidates(
            displayed: nihaDisplayed, rimePage: 0, rimeHighlighted: 0,
            preedit: "ni ha", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: [],
            personalCandidates: [], decodedCandidates: nihaDecoded,
            extraCandidates: nihaDecoded, prefixCandidates: [],
            previous: nil, preserveFocus: false, hideEmoji: false,
            shouldLead: { cand, head in cand == "你啊" && head == "里哈" }
        )
        try check(promoted.items.prefix(2).map(\.text) == ["你啊", "里哈"] && promoted.selected == 0,
                  "promoted decoded leader did not focus index 0: \(promoted.items.map(\.text)) sel=\(promoted.selected)")

        let prefixYou = ExtraSuggestion(display: "你", commit: "你", consumeSyllables: 1)
        let afterAsyncPrefix = InputController.mergeBarCandidates(
            displayed: nihaDisplayed, rimePage: 0, rimeHighlighted: 0,
            preedit: "ni ha", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: [],
            personalCandidates: [], decodedCandidates: nihaDecoded,
            extraCandidates: nihaDecoded + [prefixYou], prefixCandidates: [prefixYou],
            previous: promoted.items[0], preserveFocus: true, hideEmoji: false,
            shouldLead: { cand, head in cand == "你啊" && head == "里哈" }
        )
        try check(afterAsyncPrefix.items.prefix(2).map(\.text) == ["你啊", "里哈"] && afterAsyncPrefix.selected == 0,
                  "async keepingFocus swapped #1/#2 or moved selection: \(afterAsyncPrefix.items.map(\.text)) sel=\(afterAsyncPrefix.selected)")

        let manualSecond = InputController.mergeBarCandidates(
            displayed: nihaDisplayed, rimePage: 0, rimeHighlighted: 0,
            preedit: "ni ha", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: [],
            personalCandidates: [], decodedCandidates: nihaDecoded,
            extraCandidates: nihaDecoded + [prefixYou], prefixCandidates: [prefixYou],
            previous: afterAsyncPrefix.items[1], preserveFocus: true, hideEmoji: false,
            shouldLead: { cand, head in cand == "你啊" && head == "里哈" }
        )
        try check(manualSecond.items.prefix(2).map(\.text) == ["你啊", "里哈"]
                  && manualSecond.selected == 1
                  && manualSecond.items[manualSecond.selected].text == "里哈",
                  "manual selection was not preserved without swapping #1/#2: \(manualSecond.items.map(\.text)) sel=\(manualSecond.selected)")

        let ssDisplayed = [
            RimeKit.RimeCandidate(text: "事实", comment: nil),
            RimeKit.RimeCandidate(text: "实施", comment: nil),
        ]
        let ssBoosts = [
            RimeEngine.FlatCandidate(text: "实时", page: 1, indexInPage: 0),
            RimeEngine.FlatCandidate(text: "师生", page: 1, indexInPage: 1),
        ]
        let ssPersonal = [ExtraSuggestion(display: "手势", commit: "手势", consumeSyllables: 0)]
        let ssFirst = InputController.mergeBarCandidates(
            displayed: ssDisplayed, rimePage: 0, rimeHighlighted: 0,
            preedit: "s s", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: ssBoosts,
            personalCandidates: ssPersonal, decodedCandidates: [],
            extraCandidates: ssPersonal, prefixCandidates: [],
            previous: nil, preserveFocus: false, hideEmoji: true,
            shouldLead: { _, _ in false }
        )
        try check(ssFirst.items.first?.text == "手势" && ssFirst.selected == 0,
                  "personal leader + pageBoosts did not focus index 0: \(ssFirst.items.map(\.text)) sel=\(ssFirst.selected)")
        let ssSecond = InputController.mergeBarCandidates(
            displayed: ssDisplayed, rimePage: 0, rimeHighlighted: 0,
            preedit: "s s", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: ssBoosts,
            personalCandidates: ssPersonal, decodedCandidates: [],
            extraCandidates: ssPersonal, prefixCandidates: [],
            previous: ssFirst.items[0], preserveFocus: true, hideEmoji: true,
            shouldLead: { _, _ in false }
        )
        try check(ssSecond.items.first?.text == "手势" && ssSecond.selected == 0,
                  "personal leader + pageBoosts shifted on keepingFocus: \(ssSecond.items.map(\.text)) sel=\(ssSecond.selected)")

        nihaRanking.recordRejection(input: "niha", candidate: "你啊")
        let rejectedArrange = Candidate.arrange([
            Candidate(text: "你啊", rime: nil, isAI: false, extra: nil),
            Candidate(text: "里哈", rime: nil, isAI: false, extra: nil),
        ], for: "niha", ranking: nihaRanking, prev: "", keeping: nil, defaultIndex: 0)
        try check(rejectedArrange.items.first?.text == "里哈" && rejectedArrange.selected == 0,
                  "rejected default candidate was still followed: \(rejectedArrange.items.map(\.text)) sel=\(rejectedArrange.selected)")

        // 候选条隐藏表情:简拼(原有)与 ≤4 字母的完整短音节(si/shi/san/shen)都隐藏;
        // 多音节/长输入(zhuang/nihao/jintian)与非拼音保持显示
        try check(["si", "shen", "sj", "zh"].allSatisfy(InputController.hidesEmoji(for:)),
                  "emoji should be hidden for short pinyin input")
        try check(!["zhuang", "nihao", "jintian", "3*14"].contains(where: InputController.hidesEmoji(for:)),
                  "emoji should stay visible for long or non-pinyin input")

        // 符号直打:≥3 字母别名精确匹配(phi/fai/pai/sum/chi);2 字母(pi/mu)与多音节拼音不注入
        try check(InputController.symbolExtras(for: "phi") == ["φ"], "phi should map to φ: \(InputController.symbolExtras(for: "phi"))")
        try check(InputController.symbolExtras(for: "fai") == ["φ"], "fai should map to φ")
        try check(InputController.symbolExtras(for: "pai") == ["π"], "pai should map to π")
        try check(InputController.symbolExtras(for: "sum") == ["∑"], "sum should map to ∑")
        try check(InputController.symbolExtras(for: "chi") == ["χ"], "chi should append χ")
        try check(InputController.symbolExtras(for: "pi").isEmpty && InputController.symbolExtras(for: "mu").isEmpty,
                  "2-letter aliases must not inject symbols")
        try check(InputController.symbolExtras(for: "nihao").isEmpty && InputController.symbolExtras(for: "jintian").isEmpty,
                  "non-alias pinyin must not inject symbols")

        print("PASS 分段只学 duo，保留 dadiandongxi；shi shi 后追加 jie wei 仍能选「史诗」")
        print("PASS 旧记录迁移、改选覆盖、重新载入、网格、异步焦点、失效页位、词组学习、搭配记忆")
    }
}

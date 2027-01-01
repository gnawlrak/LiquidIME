import Foundation
import IMECore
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

        // 跨上屏词组学习:上一上屏段 + 本次段 10 秒内组合,键 = 用户实际打的键
        let shalPair = InputController.crossCommitPair(pending: ("sha", "啥"), elapsed: 3, key: "l", word: "了")
        try check(shalPair?.key == "shal" && shalPair?.phrase == "啥了",
                  "cross-commit shal→啥了 failed: \(shalPair.map { "\($0.key)/\($0.phrase)" } ?? "nil")")
        let shalePair = InputController.crossCommitPair(pending: ("sha", "啥"), elapsed: 3, key: "le", word: "了")
        try check(shalePair?.key == "shale" && shalePair?.phrase == "啥了",
                  "cross-commit shale→啥了 failed")
        let nihaoPair = InputController.crossCommitPair(pending: ("nihao", "你好"), elapsed: 3, key: "a", word: "啊")
        try check(nihaoPair?.key == "nihaoa" && nihaoPair?.phrase == "你好啊",
                  "cross-commit multi-syllable pair failed")
        try check(InputController.crossCommitPair(pending: ("sha", "啥"), elapsed: 11, key: "l", word: "了") == nil,
                  "stale cross-commit pair must not learn")
        try check(InputController.crossCommitPair(pending: nil, elapsed: 3, key: "l", word: "了") == nil,
                  "cross-commit without pending must not learn")
        try check(InputController.crossCommitPair(pending: ("s", "啥"), elapsed: 3, key: "h", word: "会") == nil,
                  "too-short cross-commit key must not learn")

        // 展开/收起动画:阻尼弹簧(柔起步、中段最快、软着陆、展开轻微过冲后落定)+ 首次回调时钟
        // (默认 0,首帧最多推进 1/60s 防卡顿跳变)。2026-12-24 用户:「太线性不自然」——
        // 旧的二次 ease-out 首帧即最高速、之后匀减速;弹簧第二帧必须比第一帧快(从静止加速)
        func springProfile(_ duration: CFTimeInterval) -> (arrival: Double, arrivalFrame: Int, overshoot: Double, steps: [Double]) {
            let frames = Int((duration * 60).rounded())
            var previous = 0.0
            var steps: [Double] = []
            var arrival = duration
            var arrivalFrame = frames
            var overshoot = 0.0
            for frame in 1...frames {
                let value = DisclosureCurve.ease(Double(frame) / Double(frames))
                steps.append(value - previous)
                if value >= 1, arrival == duration {
                    arrival = Double(frame) / Double(frames) * duration
                    arrivalFrame = frame
                }
                overshoot = max(overshoot, value - 1)
                previous = value
            }
            return (arrival, arrivalFrame, overshoot, steps)
        }
        let expand = springProfile(DisclosureCurve.expandDuration)
        let collapse = springProfile(DisclosureCurve.collapseDuration)
        try check(DisclosureCurve.expandDuration <= 0.32 && DisclosureCurve.collapseDuration <= 0.30
                  && expand.arrival <= 0.15 && collapse.arrival <= 0.14,
                  "disclosure must reach its target as fast as before: expand arrival=\(expand.arrival) collapse arrival=\(collapse.arrival)")
        try check(DisclosureCurve.duration(for: 0.5, expanding: false) < DisclosureCurve.collapseDuration,
                  "mid-flight reversal duration must scale with remaining distance")
        var start: CFTimeInterval?
        try check(DisclosureCurve.progress(start: &start, now: 100, duration: 0.16) == 0 && start == 100,
                  "disclosure clock must start on the first display-link callback")
        try check(abs(DisclosureCurve.progress(start: &start, now: 100.04, duration: 0.16) - 0.25) < 1e-9,
                  "disclosure progress must advance from the first callback")
        var stepStart: CFTimeInterval?
        let oneFrameProgress = DisclosureCurve.progress(start: &stepStart, now: 100, duration: 0.16, initialStep: 1.0 / 60.0)
        try check(abs(oneFrameProgress - (1.0 / 60.0) / 0.16) < 1e-6,
                  "first callback should advance immediately by one frame: \(oneFrameProgress)")
        var clampStart: CFTimeInterval?
        let clampedProgress = DisclosureCurve.progress(start: &clampStart, now: 100, duration: 0.16, initialStep: 0.2)
        try check(abs(clampedProgress - (1.0 / 60.0) / 0.16) < 1e-6,
                  "initialStep must clamp to 1/60s to prevent layout-stall jumps: \(clampedProgress)")
        try check(DisclosureCurve.ease(0) == 0 && DisclosureCurve.ease(1) == 1,
                  "disclosure curve must span exactly 0...1")
        try check(expand.overshoot > 0.015 && expand.overshoot < 0.03,
                  "expand must overshoot slightly and settle (spring landing): \(expand.overshoot)")
        try check(expand.steps[0..<expand.arrivalFrame].allSatisfy { $0 >= 0 }
                  && collapse.steps[0..<collapse.arrivalFrame].allSatisfy { $0 >= 0 },
                  "disclosure must never move backwards before its first arrival")
        for (name, profile) in [("expand", expand), ("collapse", collapse)] {
            let peak = profile.steps.max() ?? 0
            let landing = profile.steps[profile.arrivalFrame - 1]
            try check(peak < 0.25, "\(name) single-frame step must stay smooth: \(peak)")
            try check(profile.steps.count > 2 && profile.steps[1] > profile.steps[0] && peak > 1.5 * profile.steps[0],
                      "\(name) must accelerate from rest instead of starting at top speed: \(profile.steps.prefix(4))")
            try check(landing > 0 && landing < 0.3 * peak,
                      "\(name) must decelerate into its target (soft landing): landing=\(landing) peak=\(peak)")
        }
        try check(DisclosureCurve.ease(0.5) > 1, "expand must be past its target before mid-duration: \(DisclosureCurve.ease(0.5))")
        try check(abs(DisclosureCurve.ease(0.9) - 1) < 0.005, "disclosure must be settled by 90% of the duration")
        try check(DisclosureCurve.settled(remaining: 0.003, distance: 145) && !DisclosureCurve.settled(remaining: 0.01, distance: 145),
                  "disclosure must settle within half a pixel, not before")
        try check(!DisclosureCurve.settled(remaining: 0.003, distance: 145, overshootPending: true),
                  "an expand that just crossed its target must keep going through the overshoot instead of being cut there")

        // 【未接线】两段式不同侧过渡的曲线(先整体平移再锚定顶边长高,2026-12-24「跳」):装机后被用户
        // 否决,接线中的是单段(见下方 flipDisclosureOriginY 断言)。单段插值会让钉在顶边的内容 130ms
        // 挪 208pt、每帧正好跨一整行——这是已知的「跳」,解法待用户定。以下断言只为保住休眠代码不烂
        let flipTravel = 208.0     // 条位到整板首行的距离(贴屏底场景)
        let flipFrames = Int((DisclosureCurve.flipExpandDuration * 60).rounded())
        let flipValues = (0...flipFrames).map { DisclosureCurve.flipEase(Double($0) / Double(flipFrames)) }
        let flipArrival = flipValues.firstIndex { $0 >= 1 } ?? flipValues.count
        let flipSteps = zip(flipValues, flipValues.dropFirst()).map { $1 - $0 }
        let flipSlideFrames = Int((DisclosureCurve.flipExpandDuration * DisclosureCurve.flipExpandSlideTimeShare * 60).rounded())
        try check(flipValues.first == 0 && flipArrival < flipValues.count
                  && flipSteps.prefix(flipArrival).allSatisfy { $0 >= 0 }
                  && abs(DisclosureCurve.flipEase(DisclosureCurve.flipExpandSlideTimeShare) - DisclosureCurve.flipSlideShare) < 1e-9
                  && (flipSteps.prefix(flipSlideFrames).max() ?? 1) * flipTravel < 18,
                  "flip curve must slide first at well under a row pitch per frame, then grow: \(flipSteps.prefix(flipSlideFrames).map { $0 * flipTravel })")
        let foldFrames = Int((DisclosureCurve.flipCollapseDuration * 60).rounded())
        let foldValues = (0...foldFrames).map { DisclosureCurve.flipCollapseEase(Double($0) / Double(foldFrames)) }
        let foldSteps = zip(foldValues, foldValues.dropFirst()).map { $0 - $1 }
        let foldPhaseFrames = Int((DisclosureCurve.flipCollapseDuration * DisclosureCurve.flipCollapseFoldTimeShare * 60).rounded())
        try check(foldValues.first == 1 && foldValues.last == 0 && foldSteps.allSatisfy { $0 >= 0 }
                  && foldSteps[0] >= 0.08 && foldSteps.last! < 0.3 * foldSteps[0]
                  && (foldSteps.prefix(foldPhaseFrames).max() ?? 1) * (flipTravel - 63) < 18
                  && (foldSteps.dropFirst(foldPhaseFrames).max() ?? 1) * flipTravel < 18,
                  "flip collapse must fold promptly, then glide to a stop: \(foldSteps)")
        try check(DisclosureCurve.duration(for: 1, expanding: true, flipsSide: true) == DisclosureCurve.flipExpandDuration
                  && DisclosureCurve.duration(for: 1, expanding: true) == DisclosureCurve.expandDuration
                  && DisclosureCurve.duration(for: 0.5, expanding: false, flipsSide: true) < DisclosureCurve.flipCollapseDuration,
                  "flipped transitions use their own timing; same-side timing is unchanged")
        // 动画式按归一化进度算 reveal:收起 = 1 − 进度。不同侧收起曲线按绝对 reveal 定义,必须经
        // easedProgress 取反——曾漏取反,收起首帧 reveal 掉到 0.09 再长回整板
        let flipCollapseReveal = (0...foldFrames).map {
            1 - DisclosureCurve.easedProgress(Double($0) / Double(foldFrames), expanding: false, flipsSide: true)
        }
        try check(flipCollapseReveal.first == 1 && flipCollapseReveal.last! == 0
                  && zip(flipCollapseReveal, flipCollapseReveal.dropFirst()).allSatisfy { $0 >= $1 }
                  && flipCollapseReveal[1] <= 0.92
                  && DisclosureCurve.easedProgress(0.5, expanding: true, flipsSide: false) == DisclosureCurve.ease(0.5),
                  "flipped collapse must start from the full panel and shrink from the first frame: \(flipCollapseReveal.prefix(4))")

        // 表情隐藏后条格有空余:按引擎原序补后续页文字候选(2026-12-24「a」只剩 5 个、留白一半)
        let aPage = ["啊", "😲", "😦", "😧", "阿", "吖", "锕", "腌"].map { RimeKit.RimeCandidate(text: $0, comment: nil) }
        let aBackfill = [RimeEngine.FlatCandidate(text: "呵", page: 1, indexInPage: 1),
                         RimeEngine.FlatCandidate(text: "嗄", page: 1, indexInPage: 2),
                         RimeEngine.FlatCandidate(text: "am", page: 1, indexInPage: 3)]
        let filled = InputController.mergeBarCandidates(
            displayed: aPage, rimePage: 0, rimeHighlighted: 0, preedit: "a", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: [], backfill: aBackfill,
            personalCandidates: [], decodedCandidates: [], extraCandidates: [], prefixCandidates: [],
            previous: nil, preserveFocus: false, hideEmoji: true)
        try check(filled.items.map(\.text) == ["啊", "阿", "吖", "锕", "腌", "呵", "嗄", "am"]
                  && filled.items[5].rime?.page == 1 && filled.items[5].rime?.indexInPage == 1,
                  "sparse page after emoji hiding must be refilled from later pages in engine order: \(filled.items.map(\.text))")
        let stillSparse = InputController.mergeBarCandidates(
            displayed: aPage, rimePage: 0, rimeHighlighted: 0, preedit: "a", ranking: nihaRanking, prev: "",
            fmText: nil, pageBoosts: [],
            personalCandidates: [], decodedCandidates: [], extraCandidates: [], prefixCandidates: [],
            previous: nil, preserveFocus: false, hideEmoji: true)
        try check(stillSparse.items.map(\.text) == ["啊", "阿", "吖", "锕", "腌"],
                  "without backfill the sparse page must stay exactly as it was: \(stillSparse.items.map(\.text))")

        // 光标行判定:firstRect 与 line box 同行(竖向大半重叠)才算一行;宿主把 firstRect
        // 报高一整行(2026-12-23 ZCode 编曲器日志:160–178.5 对 142–160.5,只搭 0.5pt)必须判不同行,
        // 否则候选条按 firstRect 放置会压住真实文字行
        let wrongLineFirst = NSRect(x: 336, y: 160, width: 0, height: 18.5)
        let realLineBox = NSRect(x: 336, y: 142, width: 1, height: 18.5)
        try check(!CandidateWindowController.onSameLine(wrongLineFirst, realLineBox),
                  "firstRect one line above the line box must not count as the same line")
        let tightFirst = NSRect(x: 336, y: 146.5, width: 0, height: 12)
        try check(CandidateWindowController.onSameLine(tightFirst, realLineBox),
                  "glyph-tight firstRect inside the line box must count as the same line")
        try check(CandidateWindowController.onSameLine(realLineBox, realLineBox),
                  "a rect is on its own line")

        // firstRect 竖向偏差校准与纠偏(2026-12-24 09:23 日志:marked>0 时 lineBox 归零,
        // firstRect 仍高一整行 21pt)
        let zcodeFirst21 = NSRect(x: 495, y: 86, width: 0, height: 21)
        let zcodeLine21 = NSRect(x: 495, y: 65, width: 1, height: 21)
        let ratio21 = CandidateWindowController.firstRectVerticalBiasRatio(firstRect: zcodeFirst21, lineBox: zcodeLine21)
        try check(ratio21 != nil && abs(ratio21! - (-1.0)) < 1e-6,
                  "ZCode 21pt shifted firstRect must produce ratio -1.0: \(String(describing: ratio21))")
        let adjusted21 = CandidateWindowController.applyingVerticalBias(
            NSRect(x: 553.28, y: 86, width: 0, height: 21), ratio: ratio21!)
        try check(abs(adjusted21.minY - 65.0) < 1e-6 && abs(adjusted21.minX - 553.28) < 1e-6,
                  "applying -1.0 bias must preserve minX and shift minY to 65.0: \(adjusted21)")
        let ratio185 = CandidateWindowController.firstRectVerticalBiasRatio(firstRect: wrongLineFirst, lineBox: realLineBox)
        try check(ratio185 != nil && abs(ratio185! - (-18.0 / 18.5)) < 1e-6,
                  "ZCode 18.5pt shifted firstRect must compute exact ratio: \(String(describing: ratio185))")
        let adjusted185 = CandidateWindowController.applyingVerticalBias(wrongLineFirst, ratio: ratio185!)
        try check(abs(adjusted185.minY - 142.0) < 1e-6,
                  "applying 18.5pt bias must land at real lineBox minY 142.0: \(adjusted185)")
        let normalRatio = CandidateWindowController.firstRectVerticalBiasRatio(firstRect: tightFirst, lineBox: realLineBox)
        try check(normalRatio == 0
                  && CandidateWindowController.applyingVerticalBias(tightFirst, ratio: 0) == tightFirst,
                  "normal same-line host must record zero bias and leave firstRect unchanged")
        let unrelatedLineBox = NSRect(x: 495, y: 300, width: 1, height: 21)
        try check(CandidateWindowController.firstRectVerticalBiasRatio(firstRect: zcodeFirst21, lineBox: unrelatedLineBox) == nil,
                  "unrelated multi-line rects must not calibrate a vertical bias")

        // Terminal.app 遮挡回归(2026-12-26 01:22 日志: marked=79 firstRect=(24,798,0,17) lineBox=(0,0,0,0))
        let termFirst = NSRect(x: 24, y: 798, width: 0, height: 17)
        let termLine0 = NSRect(x: 24, y: 781, width: 1, height: 17)
        let termResolved = CandidateWindowController.resolveBiasedMarkedFirst(
            markedFirst: termFirst, line0: termLine0)
        try check(termResolved != nil
                  && abs(termResolved!.corrected.minY - 781.0) < 1e-6
                  && abs(termResolved!.corrected.minX - 24.0) < 1e-6
                  && abs(termResolved!.ratio - (-1.0)) < 1e-6,
                  "Terminal markedFirst shifted +1 line above line0 must resolve to line0 minY=781: \(String(describing: termResolved))")
        // 多行文档首行在上方(dy > 0)不得误校准
        try check(CandidateWindowController.resolveBiasedMarkedFirst(
            markedFirst: NSRect(x: 24, y: 700, width: 0, height: 17),
            line0: NSRect(x: 24, y: 734, width: 1, height: 17)) == nil,
            "multi-line document line0 above cursor must not trigger bias")
        // 横向漂移过大不得误校准
        try check(CandidateWindowController.resolveBiasedMarkedFirst(
            markedFirst: NSRect(x: 400, y: 700, width: 0, height: 17),
            line0: NSRect(x: 24, y: 683, width: 1, height: 17)) == nil,
            "far horizontal line0 must not trigger bias")
        // 正常同行宿主保持 markedFirst 原值
        try check(CandidateWindowController.resolveBiasedMarkedFirst(
            markedFirst: NSRect(x: 28, y: 700, width: 0, height: 17),
            line0: NSRect(x: 20, y: 700, width: 1, height: 17)) == nil,
            "same-line host must keep markedFirst unchanged")

        // 条与整板各按自己的高度定方向(2026-12-24 09:32 日志:贴屏底输入框里条在行下,展开却
        // 只按条的方向往下长,窗口底到 y=-8 还盖住文字行)。数值取自该场景:行下 55pt、行上 815pt
        let compactH: CGFloat = 31, fullH: CGFloat = 176
        try check(!CandidateWindowController.prefersAbove(roomBelow: 55, roomAbove: 815, height: compactH)
                  && CandidateWindowController.prefersAbove(roomBelow: 55, roomAbove: 815, height: fullH),
                  "tight host: compact bar stays below the line while the full panel must flip above it")
        try check(!CandidateWindowController.prefersAbove(roomBelow: 400, roomAbove: 400, height: fullH),
                  "roomy host: both states stay below the line")
        try check(CandidateWindowController.prefersAbove(roomBelow: 60, roomAbove: 100, height: fullH)
                  && !CandidateWindowController.prefersAbove(roomBelow: 60, roomAbove: 40, height: fullH),
                  "when neither side fits the full panel, pick the roomier side")
        try check(!CandidateWindowController.prefersAbove(roomBelow: 55, roomAbove: 815, height: compactH, preferred: false)
                  && CandidateWindowController.prefersAbove(roomBelow: 200, roomAbove: 815, height: fullH, preferred: true)
                  && !CandidateWindowController.prefersAbove(roomBelow: 200, roomAbove: 100, height: fullH, preferred: true),
                  "stickiness keeps the previous side only while that side still fits")
        func flipFrame(_ reveal: CGFloat) -> (originY: CGFloat, height: CGFloat) {
            CandidateWindowController.flipDisclosureFrame(
                compactY: 28, edge: 92, compactHeight: compactH, disclosureHeight: fullH - compactH,
                reveal: reveal, scale: 2)
        }
        let slideStart = flipFrame(0), slideEnd = flipFrame(DisclosureCurve.flipSlideShare)
        let grown = flipFrame(1), half = flipFrame(0.75)
        let slideOrigins = (0...10).map { flipFrame(CGFloat($0) / 20).originY }
        try check(slideStart.originY == 28 && slideStart.height == compactH
                  && slideEnd.originY == 92 + fullH - compactH && slideEnd.height == compactH
                  && zip(slideOrigins, slideOrigins.dropFirst()).allSatisfy { $0 <= $1 },
                  "flipping transition must first slide the one-row window from the bar up to the panel's first row without growing")
        try check(grown.originY == 92 && grown.height == fullH
                  && half.height > compactH && half.originY < slideEnd.originY
                  && half.originY + half.height == slideEnd.originY + slideEnd.height,
                  "flipping transition must then grow down to the full panel with its top edge pinned")
        // 接线中的不同侧过渡 = 单段:底缘从条底滑到行上方的整板底缘,同时长高,与同侧同一套弹簧和时长。
        // 两段式(flipDisclosureFrame)2026-12-24 装机后被用户否决,只留休眠;同批被否的还有
        // 「词频网格首行按候选条排法」(InputController.gridBarFirstRow)——不为过渡去锁静止态的排布
        let liveOrigins = (0...10).map {
            CandidateWindowController.flipDisclosureOriginY(compactY: 28, edge: 92, reveal: CGFloat($0) / 10)
        }
        try check(liveOrigins.first == 28 && liveOrigins.last == 92
                  && zip(liveOrigins, liveOrigins.dropFirst()).allSatisfy { $0 <= $1 }
                  && abs(CandidateWindowController.flipDisclosureOriginY(compactY: 28, edge: 92, reveal: 0.5) - 60) < 1e-9
                  && liveOrigins.first! + compactH == slideStart.originY + slideStart.height
                  && liveOrigins.last! + fullH == grown.originY + grown.height
                  && DisclosureCurve.duration(for: 1, expanding: true) == DisclosureCurve.expandDuration
                  && DisclosureCurve.duration(for: 1, expanding: false) == DisclosureCurve.collapseDuration
                  && !InputController.gridBarFirstRow,
                  "the live flipped transition must be the single-stage slide-and-grow with the same-side timing, and the grid's first row must not be locked to the bar layout")
        try check(CandidateWindowController.disclosureOriginY(compactY: 28, edge: 59, growsUp: false,
                                                              height: fullH, floor: 4) == 4
                  && CandidateWindowController.disclosureOriginY(compactY: 28, edge: 59, growsUp: false,
                                                                  height: compactH, floor: 4) == 28
                  && CandidateWindowController.disclosureOriginY(compactY: 92, edge: 92, growsUp: true,
                                                                  height: fullH, floor: 4) == 92,
                  "same-side transitions keep the existing anchoring: top-anchored below, bottom-anchored above")

        // 【未接线】词频网格首行 = 候选条那一行:个数与格宽都按候选条的算法(2026-12-24「词的位置变化会跳」——
        // 首行换成网格等宽列后,同一个词在展开的一瞬间横跳 11–52pt)。装机后被用户否决(见上方 gridBarFirstRow
        // 断言),以下只为保住休眠的排法代码
        let ssItems = ["损失", "屎山", "史上", "是啥", "实时", "受损", "锁死", "试试", "是", "谁说", "上手", "事实"]
            .enumerated().map { CandidateItem(index: $0.offset, text: $0.element, isAI: false) }
        let gridContentWidth = CandidatePanelLayout.preferredWidth - 2 * CandidatePanelLayout.insetH
        let barRows = CandidateFlowLayout.gridRows(
            items: ssItems, fontSize: 14, contentWidth: gridContentWidth, grouped: false, maxPerRow: 6,
            minimumCellWidth: nil, numberSlotWidth: 8,
            barFirstRowCount: CandidateFlowLayout.barRowCount(
                texts: ssItems.map(\.text), fontSize: 14, contentWidth: gridContentWidth))
        let barCount = barRows.first?.count ?? 0
        // 候选条列表超过 9 个时 fittingCount 把编号槽算宽(每个词多留 3pt):同样的词只放得下 6 个——
        // 网格首行的个数必须跟着候选条那份列表算,不能拿网格列表(长度不同)去猜
        try check(barCount == 6 && barCount == CandidateBarMetrics.fittingCount(
                    ssItems, width: CandidatePanelLayout.preferredWidth, fontSize: 14),
                  "grid first row must follow the bar's own fitting count: \(barCount)")
        var barX: CGFloat = 0
        var barAligned = true
        for k in 0..<barCount {
            let rect = CandidateFlowLayout.selectedGridCellRect(
                in: barRows, selectedIndex: k, fontSize: 14, contentWidth: gridContentWidth,
                grouped: false, minimumCellWidth: nil, numberSlotWidth: 8, barFirstRowCount: barCount)
            let width = CandidateFlowLayout.barCellWidth(for: ssItems[k].text, fontSize: 14, bold: false)
            // 候选条里第 k 格的 x = 前面各格(宽 + 间距 1)之和;网格行首多 1pt 内边距
            barAligned = barAligned && rect.map { $0.minX == 1 + barX && $0.width == width } ?? false
            barX += width + 1
        }
        try check(barRows.count == 2 && barRows[0].count == barCount && barCount == 6
                  && barRows[1].count == 6 && barRows[1][0].text == ssItems[barCount].text && barAligned
                  && barRows.flatMap { $0.map(\.index) } == Array(0..<ssItems.count),
                  "frequency grid must open with exactly the bar's row at the bar's cell positions: \(barRows.map { $0.count }) aligned=\(barAligned)")
        // 短词时候选条放得下 8 个:首行就是 8 个(控制器数字标签/方向键的行表按同一函数切分),其后每行 6 个
        let shortItems = ["是", "时", "事", "实", "十", "师", "使", "史", "士", "世", "市", "式", "示", "失"]
            .enumerated().map { CandidateItem(index: $0.offset, text: $0.element, isAI: false) }
        let shortCount = CandidateFlowLayout.barRowCount(
            texts: shortItems.map(\.text), fontSize: 14, contentWidth: gridContentWidth)
        let shortRows = CandidateFlowLayout.gridRows(
            items: shortItems, fontSize: 14, contentWidth: gridContentWidth, grouped: false, maxPerRow: 6,
            minimumCellWidth: nil, numberSlotWidth: 8, barFirstRowCount: shortCount)
        try check(shortCount == 8 && shortRows.map { $0.count } == [8, 6]
                  && shortRows.flatMap { $0.map(\.index) } == Array(0..<shortItems.count),
                  "a bar that fits eight words must own an eight-cell first row: \(shortRows.map { $0.count })")

        // 浮动选中胶囊模型:打字/删改(候选列表变化)保持内联胶囊瞬变无动画;
        // 同列表内 ←/→ 切项启用浮动胶囊滑动;展开/收起由 reveal 1:1 同步插值(支持中途反转)
        let rectA = CGRect(x: 2, y: 1, width: 44, height: 27)
        let rectB = CGRect(x: 2, y: 1, width: 84, height: 28)
        try check(CandidateSelectionModel.lerp(rectA, rectB, t: 0) == rectA
                  && CandidateSelectionModel.lerp(rectA, rectB, t: 1) == rectB
                  && abs(CandidateSelectionModel.lerp(rectA, rectB, t: 0.5).width - 64) < 1e-9,
                  "lerp must interpolate linearly at 0, 0.5, and 1")
        let selModel = CandidateSelectionModel()
        selModel.syncBar(selectedIndex: 0, validTexts: ["蓝", "懒", "栏"], isPlaceholder: false, panelVisible: true)
        selModel.noteBarFrame(0, CGRect(x: 2, y: 1, width: 44, height: 27))
        try check(selModel.barRect == CGRect(x: 2, y: 1, width: 44, height: 27)
                  && !selModel.animateBar && selModel.showsInlineBarPill,
                  "first typing frame must use instant inline pill without animation")
        selModel.syncBar(selectedIndex: 0, validTexts: ["蓝色", "懒", "栏"], isPlaceholder: false, panelVisible: true)
        selModel.noteBarFrame(0, CGRect(x: 2, y: 1, width: 64, height: 27))
        try check(selModel.barRect == CGRect(x: 2, y: 1, width: 64, height: 27)
                  && !selModel.animateBar && selModel.showsInlineBarPill,
                  "typing wider word must keep inline pill without width animation")
        selModel.syncBar(selectedIndex: 0, validTexts: ["蓝色选中框", "蓝", "懒"], isPlaceholder: false, panelVisible: true)
        selModel.noteBarFrame(0, CGRect(x: 2, y: 1, width: 112, height: 27))
        try check(selModel.barRect == CGRect(x: 2, y: 1, width: 112, height: 27)
                  && !selModel.animateBar && selModel.showsInlineBarPill,
                  "typing longer phrase must snap inline without animation")
        selModel.syncBar(selectedIndex: 0, validTexts: ["蓝", "懒", "栏"], isPlaceholder: false, panelVisible: true)
        selModel.noteBarFrame(0, CGRect(x: 2, y: 1, width: 44, height: 27))
        try check(selModel.barRect == CGRect(x: 2, y: 1, width: 44, height: 27)
                  && !selModel.animateBar && selModel.showsInlineBarPill,
                  "shrinking word on backspace must snap inline without animation")
        selModel.noteBarFrame(1, CGRect(x: 41, y: 1, width: 58, height: 27))
        selModel.syncBar(selectedIndex: 1, validTexts: ["蓝", "懒", "栏"], isPlaceholder: false, panelVisible: true)
        try check(selModel.barRect == CGRect(x: 41, y: 1, width: 58, height: 27)
                  && selModel.animateBar && !selModel.showsInlineBarPill,
                  "arrow-key selection within same candidate list must glide with floating pill")
        selModel.syncBar(selectedIndex: 0, validTexts: ["兰", "蓝", "懒"], isPlaceholder: false, panelVisible: true)
        try check(selModel.showsInlineBarPill && !selModel.animateBar,
                  "new typing update after arrow move must switch back to instant inline pill")
        selModel.noteBarFrame(1, CGRect(x: 41, y: 1, width: 58, height: 27))
        selModel.syncBar(selectedIndex: 1, validTexts: ["兰", "蓝", "懒"], isPlaceholder: false, panelVisible: true)
        let targetGrid = CGRect(x: 1, y: 1, width: 98, height: 28)
        selModel.beginExpandMorph(targetGridRect: targetGrid, reveal: 0)
        try check(selModel.gridRect == CGRect(x: 41, y: 1, width: 58, height: 27) && !selModel.animateGrid,
                  "expand morph must start at bar width without SwiftUI spring")
        selModel.updateDisclosure(reveal: 0.5)
        try check(abs((selModel.gridRect?.width ?? 0) - 78) < 1e-6 && !selModel.animateGrid,
                  "expand morph midpoint must track reveal 1:1")
        // 中途反转收起:从当前 reveal=0.5 无缝回缩
        selModel.beginCollapseMorph(gridTopRow: 0, targetBarIndex: 1, reveal: 0.5)
        selModel.updateDisclosure(reveal: 0.25)
        try check(abs((selModel.gridRect?.width ?? 0) - 68) < 1e-6 && !selModel.animateGrid,
                  "mid-flight reversal must track reveal smoothly without snapping")
        // 完整展开 → 完整收起落位
        selModel.updateDisclosure(reveal: 1.0)
        selModel.finishExpandDisclosure()
        try check(selModel.gridRect == targetGrid && !selModel.animateGrid,
                  "finished expand must land exactly at targetGridRect")
        selModel.beginCollapseMorph(gridTopRow: 0, targetBarIndex: 1, reveal: 1.0)
        try check(selModel.gridRect == targetGrid && !selModel.animateGrid,
                  "collapse morph must start at full grid width")
        selModel.updateDisclosure(reveal: 0.5)
        try check(abs((selModel.gridRect?.width ?? 0) - 78) < 1e-6 && !selModel.animateGrid,
                  "collapse morph must shrink simultaneously with window height")
        selModel.updateDisclosure(reveal: 0.0)
        selModel.finishCollapseToBar(barSelectedIndex: 1, validTexts: ["兰", "蓝", "懒"], isPlaceholder: false)
        try check(selModel.barRect == CGRect(x: 41, y: 1, width: 58, height: 27)
                  && !selModel.animateBar && selModel.showsInlineBarPill,
                  "finished collapse must land inline at exact bar frame without trailing animation")
        selModel.reset()
        try check(selModel.barRect == nil && selModel.gridRect == nil && selModel.showsInlineBarPill,
                  "reset must clear rects and restore inline pill")

        // 首行候选横移 + 条尾附件(| ▾ / 溢出词)展开收起动画模型
        let morph = CandidateDisclosureMorphModel()
        let ssGridRows = CandidateFlowLayout.gridRows(
            items: ssItems, fontSize: 14, contentWidth: gridContentWidth, grouped: false,
            maxPerRow: 6, minimumCellWidth: nil, numberSlotWidth: 8, barFirstRowCount: 0)
        let ssBarFrames = CandidateDisclosureMorphModel.estimatedBarFrames(
            items: ssItems, selectedIndex: 0, fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth)
        let ssGridX = CandidateDisclosureMorphModel.gridRow0XPositions(
            row0: ssGridRows[0], fontSize: 14, contentWidth: gridContentWidth,
            grouped: false, minimumCellWidth: nil, numberSlotWidth: 8)
        morph.begin(barItems: ssItems, barSelectedIndex: 0, barFrames: ssBarFrames,
                    barTexts: ssItems.prefix(6).map(\.text), gridRow0: ssGridRows[0],
                    fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth,
                    itemLimit: 8, grouped: false, symbolGrid: false, nameGrid: false,
                    barFirstRowCount: 0, minimumCellWidth: nil, numberSlotWidth: 8,
                    gridTopRow: 0, reveal: 0)
        try check(morph.isActive && morph.overflowBarItems.isEmpty && morph.showsTrailingChrome,
                  "morph must activate for 6-word ss row with no overflow items")
        for idx in 0..<6 {
            let barX = ssBarFrames[idx]!.minX
            let gridX = ssGridX[idx]!
            let delta = morph.row0StartDeltaX[idx]!
            try check(abs(delta - (barX - gridX)) < 1e-6
                      && abs(gridX + morph.cellOffsetX(for: idx) - barX) < 1e-6,
                      "at reveal=0, row-0 item \(idx) must sit at exact barX without horizontal jump")
            if idx > 0 {
                try check(delta < 0,
                          "row-0 item \(idx) must shift leftward at reveal=0 to match compact bar")
            }
        }
        morph.update(reveal: 0.5)
        for idx in 0..<6 {
            let expected = morph.row0StartDeltaX[idx]! * 0.5
            try check(abs(morph.cellOffsetX(for: idx) - expected) < 1e-6,
                      "at reveal=0.5, row-0 item \(idx) must be at midpoint")
        }
        morph.update(reveal: 1.0)
        for idx in 0..<6 {
            try check(morph.cellOffsetX(for: idx) == 0,
                      "at reveal=1.0, row-0 item \(idx) must land at exact gridX")
        }
        morph.update(reveal: 1.02)
        for idx in 0..<6 {
            try check(morph.cellOffsetX(for: idx) == 0,
                      "spring overshoot reveal=1.02 must clamp cellOffsetX to 0")
        }
        let chromeAlphaSamples = [0.0, 0.1, 0.2, 0.3, 0.5, 1.0].map {
            CandidateDisclosureMorphModel.trailingChromeOpacity(reveal: CGFloat($0))
        }
        try check(chromeAlphaSamples.first == 1.0 && chromeAlphaSamples[3] == 0.0
                  && chromeAlphaSamples.last == 0.0
                  && zip(chromeAlphaSamples, chromeAlphaSamples.dropFirst()).allSatisfy { $0 >= $1 },
                  "trailing chrome opacity must fade out monotonically over reveal 0..0.30")

        // 短词 8 格条 vs 6 格网格首行:第 7、8 项进入 overflowBarItems
        let shortGridRows = CandidateFlowLayout.gridRows(
            items: shortItems, fontSize: 14, contentWidth: gridContentWidth, grouped: false,
            maxPerRow: 6, minimumCellWidth: nil, numberSlotWidth: 8, barFirstRowCount: 0)
        let shortBarFrames = CandidateDisclosureMorphModel.estimatedBarFrames(
            items: shortItems, selectedIndex: 0, fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth)
        morph.reset()
        morph.begin(barItems: shortItems, barSelectedIndex: 0, barFrames: shortBarFrames,
                    barTexts: shortItems.prefix(8).map(\.text), gridRow0: shortGridRows[0],
                    fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth,
                    itemLimit: 8, grouped: false, symbolGrid: false, nameGrid: false,
                    barFirstRowCount: 0, minimumCellWidth: nil, numberSlotWidth: 8,
                    gridTopRow: 0, reveal: 0)
        try check(morph.isActive && morph.overflowBarItems.map(\.item.index) == [6, 7]
                  && morph.overflowBarItems.allSatisfy { $0.barX == shortBarFrames[$0.item.index]!.minX },
                  "overflow items 6 and 7 must carry exact barX positions")
        let overflowShifts = [0.0, 0.15, 0.30, 0.60].map { reveal -> CGFloat in
            morph.update(reveal: CGFloat(reveal))
            return morph.overflowOffsetX
        }
        try check(overflowShifts.first == 0
                  && zip(overflowShifts, overflowShifts.dropFirst()).allSatisfy { $0 <= $1 },
                  "overflowOffsetX must advance monotonically over reveal 0..0.30")

        // 中途反转保留原 deltas
        let savedDeltas = morph.row0StartDeltaX
        morph.update(reveal: 0.45)
        morph.begin(barItems: shortItems, barSelectedIndex: 0, barFrames: shortBarFrames,
                    barTexts: shortItems.prefix(8).map(\.text), gridRow0: shortGridRows[0],
                    fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth,
                    itemLimit: 8, grouped: false, symbolGrid: false, nameGrid: false,
                    barFirstRowCount: 0, minimumCellWidth: nil, numberSlotWidth: 8,
                    gridTopRow: 0, reveal: 0.45)
        try check(morph.isActive && morph.row0StartDeltaX == savedDeltas && abs(morph.reveal - 0.45) < 1e-9,
                  "mid-flight reversal must preserve row0StartDeltaX without discontinuity")

        // 守卫:滚动偏移、分组/符号/人名网格、词频不匹配(切换分类)均不启用横移
        let guardCases: [(String, Bool, Bool, Bool, Int, [CandidateItem])] = [
            ("gridTopRow>0", false, false, false, 2, shortGridRows[0]),
            ("grouped", true, false, false, 0, shortGridRows[0]),
            ("symbolGrid", false, true, false, 0, shortGridRows[0]),
            ("nameGrid", false, false, true, 0, shortGridRows[0]),
            ("mismatched", false, false, false, 0, ssGridRows[0]),
        ]
        for (label, grouped, symbolGrid, nameGrid, topRow, gridRow0) in guardCases {
            morph.reset()
            morph.begin(barItems: shortItems, barSelectedIndex: 0, barFrames: shortBarFrames,
                        barTexts: shortItems.prefix(8).map(\.text), gridRow0: gridRow0,
                        fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth,
                        itemLimit: 8, grouped: grouped, symbolGrid: symbolGrid, nameGrid: nameGrid,
                        barFirstRowCount: 0, minimumCellWidth: nil, numberSlotWidth: 8,
                        gridTopRow: topRow, reveal: 0)
            try check(!morph.isActive && morph.cellOffsetX(for: 0) == 0 && morph.trailingChromeOpacity == 0,
                      "morph must stay disabled for guard case: \(label)")
        }

        // finish() 与 reset() 清空状态
        morph.begin(barItems: ssItems, barSelectedIndex: 0, barFrames: ssBarFrames,
                    barTexts: ssItems.prefix(6).map(\.text), gridRow0: ssGridRows[0],
                    fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth,
                    itemLimit: 8, grouped: false, symbolGrid: false, nameGrid: false,
                    barFirstRowCount: 0, minimumCellWidth: nil, numberSlotWidth: 8,
                    gridTopRow: 0, reveal: 0.5)
        morph.finish()
        try check(!morph.isActive && morph.cellOffsetX(for: 1) == 0 && morph.trailingChromeOpacity == 0,
                  "finish() must clear active state and trailing chrome")
        morph.reset()
        try check(!morph.isActive && morph.cellOffsetX(for: 1) == 0 && morph.trailingChromeOpacity == 0,
                  "reset() must clear active state and trailing chrome")

        // 展开态选择第一行第 2 项后收起,条行必须保留第 2 项选中
        let collapseBarIDs = ["0:0", "0:1", "0:2", "0:3", "0:4", "0:5", "0:6"]
        let collapseBarTexts = ["损失", "屎山", "史上", "是啥", "实时", "受损", "锁死"]
        try check(InputController.collapsedBarSelectionIndex(
                    selectedGridID: "0:1", selectedGridText: "屎山",
                    barItemIDs: collapseBarIDs, barItemTexts: collapseBarTexts,
                    visibleBarCount: 6) == 1,
                  "collapsing from row-0 index 1 must map back to bar index 1")
        try check(InputController.collapsedBarSelectionIndex(
                    selectedGridID: "suffix:other", selectedGridText: "史上",
                    barItemIDs: collapseBarIDs, barItemTexts: collapseBarTexts,
                    visibleBarCount: 6) == 2,
                  "collapsing with differing extra/FM ID must fall back to matching visible text")
        try check(InputController.collapsedBarSelectionIndex(
                    selectedGridID: "1:4", selectedGridText: "不存在",
                    barItemIDs: collapseBarIDs, barItemTexts: collapseBarTexts,
                    visibleBarCount: 6) == nil
                  && InputController.collapsedBarSelectionIndex(
                    selectedGridID: "0:6", selectedGridText: "锁死",
                    barItemIDs: collapseBarIDs, barItemTexts: collapseBarTexts,
                    visibleBarCount: 6) == nil,
                  "collapsing from an item outside visibleBarCount must return nil")

        // 展开起点在条 0,网格中移到格 1 后收起:胶囊必须平滑插值到 barFrames[1] 并落位到 barFrames[1]
        let crossSel = CandidateSelectionModel()
        let crossBar0 = CGRect(x: 0, y: 1, width: 54, height: 25)
        let crossBar1 = CGRect(x: 55, y: 1, width: 54, height: 25)
        let crossGrid0 = CGRect(x: 1, y: 1, width: 62, height: 28)
        let crossGrid1 = CGRect(x: 64, y: 1, width: 62, height: 28)
        crossSel.syncBar(selectedIndex: 0, validTexts: ["损失", "屎山", "史上"], isPlaceholder: false, panelVisible: true)
        crossSel.noteBarFrame(0, crossBar0)
        crossSel.noteBarFrame(1, crossBar1)
        crossSel.beginExpandMorph(targetGridRect: crossGrid0, reveal: 0)
        crossSel.updateDisclosure(reveal: 1.0)
        crossSel.finishExpandDisclosure()
        crossSel.syncGridRect(crossGrid1)
        crossSel.beginCollapseMorph(gridTopRow: 0, targetBarIndex: 1, reveal: 1.0)
        crossSel.updateDisclosure(reveal: 0.5)
        try check(abs((crossSel.gridRect?.minX ?? 0) - 59.5) < 1e-6
                  && abs((crossSel.gridRect?.width ?? 0) - 58) < 1e-6,
                  "collapse morph to bar index 1 must interpolate from grid cell 1 to barFrames[1]")
        crossSel.updateDisclosure(reveal: 0.0)
        crossSel.finishCollapseToBar(barSelectedIndex: 1, validTexts: ["损失", "屎山", "史上"], isPlaceholder: false)
        try check(crossSel.barRect == crossBar1 && crossSel.showsInlineBarPill && !crossSel.animateBar,
                  "finished collapse must land on barFrames[1] inline without trailing animation")

        // 防卡死自测:static isEmoji 不触发全表加载;过期 epoch 立即放弃后台补选;并发 DebugLog 不死锁
        try check(CharMetaStore.isEmoji("😀") && !CharMetaStore.isEmoji("你好") && CharMetaStore.isEmoji("⬆️"),
                  "CharMetaStore.isEmoji static check must match emoji scalars without loading char-meta.tsv")
        let e0 = InputController.currentKeystrokeEpoch()
        let e1 = InputController.bumpKeystrokeEpoch()
        try check(e1 > e0 && InputController.currentKeystrokeEpoch() == e1,
                  "bumpKeystrokeEpoch must strictly advance currentKeystrokeEpoch")
        try check(InputController.lookupPrefixCandidates(
                    session: 1, syllables: ["ni", "hao", "shi"], existing: [], full: "你好是",
                    expectedEpoch: e0).isEmpty
                  && InputController.lookupMixedCandidates(
                    session: 1, raw: "nihaoapp", existing: [], full: "你好app",
                    expectedEpoch: e0).isEmpty,
                  "stale expectedEpoch must abort background suffix/mixed lookups immediately")
        let logGroup = DispatchGroup()
        for t in 0..<4 {
            logGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                for i in 0..<5 { DebugLog.log("concurrent-log t=\(t) i=\(i)") }
                logGroup.leave()
            }
        }
        DebugLog.log("concurrent-log main")
        try check(logGroup.wait(timeout: .now() + 2.0) == .success,
                  "concurrent DebugLog writes must complete quickly without deadlocking")

        // 长句部分选字后自动收起(replaceCollapsingGrid 语义):新候选必须重新武装胶囊与首行横移/| ▾ 动画
        let partialSel = CandidateSelectionModel()
        let oldBar0 = CGRect(x: 0, y: 1, width: 120, height: 25)
        let newBar0 = CGRect(x: 0, y: 1, width: 54, height: 25)
        let newGrid0 = CGRect(x: 1, y: 1, width: 62, height: 28)
        partialSel.syncBar(selectedIndex: 0, validTexts: ["长句候选"], isPlaceholder: false, panelVisible: true)
        partialSel.noteBarFrame(0, oldBar0)
        partialSel.beginCollapseMorph(fromGridRect: newGrid0, toBarRect: newBar0, reveal: 1.0)
        try check(partialSel.gridRect == newGrid0 && !partialSel.animateGrid,
                  "partial-word collapse morph must start at newGrid0 without SwiftUI spring")
        partialSel.updateDisclosure(reveal: 0.5)
        try check(abs((partialSel.gridRect?.width ?? 0) - 58) < 1e-6,
                  "partial-word collapse morph midpoint must interpolate cleanly to newBar0")
        partialSel.updateDisclosure(reveal: 0.0)
        partialSel.finishCollapseToBar(barSelectedIndex: 0, validTexts: ["损失", "屎山"], isPlaceholder: false)
        try check(partialSel.barRect == CGRect(x: 0, y: 1, width: 54, height: 25)
                  && partialSel.showsInlineBarPill && !partialSel.animateBar,
                  "finishCollapseToBar must discard stale old-preedit barFrames and land at newBar0")

        let partialMorph = CandidateDisclosureMorphModel()
        partialMorph.begin(barItems: ssItems, barSelectedIndex: 0, barFrames: ssBarFrames,
                           barTexts: ssItems.prefix(6).map(\.text), gridRow0: ssGridRows[0],
                           fontSize: 14, panelWidth: CandidatePanelLayout.preferredWidth,
                           itemLimit: 8, grouped: false, symbolGrid: false, nameGrid: false,
                           barFirstRowCount: 0, minimumCellWidth: nil, numberSlotWidth: 8,
                           gridTopRow: 0, reveal: 1.0)
        try check(partialMorph.isActive && partialMorph.trailingChromeOpacity == 0.0,
                  "re-armed partial collapse morph must start with chrome hidden at reveal=1.0")
        partialMorph.update(reveal: 0.0)
        for idx in 0..<6 {
            try check(abs(ssGridX[idx]! + partialMorph.cellOffsetX(for: idx) - ssBarFrames[idx]!.minX) < 1e-6,
                      "re-armed partial collapse morph must land row-0 item \(idx) at exact barX at reveal=0.0")
        }
        try check(partialMorph.trailingChromeOpacity == 1.0,
                  "re-armed partial collapse morph must fade trailing chrome in to 1.0 at reveal=0.0")

        print("PASS 分段只学 duo，保留 dadiandongxi；shi shi 后追加 jie wei 仍能选「史诗」")
        print("PASS 旧记录迁移、改选覆盖、重新载入、网格、异步焦点、失效页位、词组学习、搭配记忆")
    }
}

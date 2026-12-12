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
        print("PASS 分段只学 duo，保留 dadiandongxi；shi shi 后追加 jie wei 仍能选「史诗」")
        print("PASS 旧记录迁移、改选覆盖、重新载入、网格、异步焦点、失效页位")
    }
}

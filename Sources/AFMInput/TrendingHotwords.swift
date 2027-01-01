import Foundation
import IMECore
import NaturalLanguage

struct TrendingHotwordItem: Codable, Equatable, Hashable {
    var term: String
    var score: Int
    var sources: [String]
}

struct TrendingHotwordMatch: Equatable {
    let term: String
    let exactFullMatch: Bool
    let score: Int
}

struct TrendingHotwordsCache: Codable {
    var version: Int
    var updatedAt: Date
    var sourceCounts: [String: Int]
    var items: [TrendingHotwordItem]
}

struct TrendingHotwordsSnapshot {
    var items: [TrendingHotwordItem]
    var updatedAt: Date?
    var sourceCounts: [String: Int]
    var isRefreshing: Bool
    var lastError: String?
}

/// 联网热词：严格单向 GET 拉取国内 + 海外公开热榜、维基百科中英热榜与科技/AI/体育热词
/// （绝不上传任何用户输入）。缓存到本地 JSON（默认 6 小时 TTL，上限 1500 词），
/// 复用 GbrianSync.buildNameEntry/matchNames 支撑普通打字精确注入 + 语音 ASR/AFM3 同音纠偏。
final class TrendingHotwordsStore: @unchecked Sendable {
    static let shared = TrendingHotwordsStore()
    static let didUpdateNotification = Notification.Name("LiquidTrendingHotwordsDidUpdate")

    private static let cacheVersion = 2
    private static let maxCachedTerms = 1500
    private static let failureBackoffSeconds: TimeInterval = 30 * 60
    private static let maxStaleSeconds: TimeInterval = 7 * 24 * 3600
    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let wikimediaUserAgent = "LiquidIME/1.0 (macOS IME; https://github.com/liquidime)"

    enum FeedBucket: String {
        case domestic
        case overseas
        case wiki
        case tech
    }

    struct FeedSource {
        let id: String
        let displayName: String
        let url: URL
        let directTerms: Bool
        let bucket: FeedBucket
        let customUserAgent: String?
        let parser: (Data) -> [String]

        init(
            id: String,
            displayName: String,
            url: URL,
            directTerms: Bool,
            bucket: FeedBucket,
            customUserAgent: String? = nil,
            parser: @escaping (Data) -> [String]
        ) {
            self.id = id
            self.displayName = displayName
            self.url = url
            self.directTerms = directTerms
            self.bucket = bucket
            self.customUserAgent = customUserAgent
            self.parser = parser
        }
    }

    private static func bucket(for sourceID: String) -> FeedBucket {
        switch sourceID {
        case "wiki_zh", "wiki_en":
            return .wiki
        case "gtrends_hk", "gtrends_tw", "gtrends_us", "gnews_world", "gnews_sports", "gnews_tech", "bbc_zh":
            return .overseas
        case "ithome", "v2ex", "huggingface", "hn":
            return .tech
        default:
            return .domestic
        }
    }

    static func activeFeeds(now: Date = Date()) -> [FeedSource] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let twoDaysAgo = utc.date(byAdding: .day, value: -2, to: now) ?? now
        let fmt = DateFormatter()
        fmt.calendar = utc
        fmt.timeZone = utc.timeZone
        fmt.dateFormat = "yyyy/MM/dd"
        let wikiDate = fmt.string(from: twoDaysAgo)

        return [
            // 国内热梗 / 热搜 / 科技
            FeedSource(
                id: "baidu_phrase",
                displayName: "百度热梗",
                url: URL(string: "https://top.baidu.com/api/board?platform=wise&tab=phrase")!,
                directTerms: true,
                bucket: .domestic,
                parser: parseBaiduBoardJSON
            ),
            FeedSource(
                id: "baidu_realtime",
                displayName: "百度热搜",
                url: URL(string: "https://top.baidu.com/api/board?platform=wise&tab=realtime")!,
                directTerms: false,
                bucket: .domestic,
                parser: parseBaiduBoardJSON
            ),
            FeedSource(
                id: "bilibili",
                displayName: "B站热搜",
                url: URL(string: "https://api.bilibili.com/x/web-interface/search/square?limit=50")!,
                directTerms: false,
                bucket: .domestic,
                parser: parseBilibiliSearchJSON
            ),
            FeedSource(
                id: "douyin",
                displayName: "抖音热榜",
                url: URL(string: "https://www.iesdouyin.com/web/api/v2/hotsearch/billboard/word/")!,
                directTerms: false,
                bucket: .domestic,
                parser: parseDouyinHotJSON
            ),
            FeedSource(
                id: "toutiao",
                displayName: "头条热榜",
                url: URL(string: "https://www.toutiao.com/hot-event/hot-board/?origin=toutiao_pc")!,
                directTerms: false,
                bucket: .domestic,
                parser: parseToutiaoHotJSON
            ),
            FeedSource(
                id: "ithome",
                displayName: "IT之家",
                url: URL(string: "https://www.ithome.com/rss/")!,
                directTerms: false,
                bucket: .tech,
                parser: parseRSSTitles
            ),
            FeedSource(
                id: "v2ex",
                displayName: "V2EX",
                url: URL(string: "https://www.v2ex.com/api/topics/hot.json")!,
                directTerms: false,
                bucket: .tech,
                parser: parseV2EXHotJSON
            ),
            FeedSource(
                id: "huggingface",
                displayName: "HuggingFace",
                url: URL(string: "https://huggingface.co/api/trending?limit=25")!,
                directTerms: false,
                bucket: .tech,
                parser: parseHuggingFaceTrendingJSON
            ),
            // 海外热榜 / 维基百科中英 / Google Trends / Google News / BBC / HN
            FeedSource(
                id: "wiki_zh",
                displayName: "维基中文热榜",
                url: URL(string: "https://wikimedia.org/api/rest_v1/metrics/pageviews/top/zh.wikipedia/all-access/\(wikiDate)")!,
                directTerms: true,
                bucket: .wiki,
                customUserAgent: wikimediaUserAgent,
                parser: { parseWikimediaTopJSON($0, isChinese: true) }
            ),
            FeedSource(
                id: "wiki_en",
                displayName: "维基英文热榜",
                url: URL(string: "https://wikimedia.org/api/rest_v1/metrics/pageviews/top/en.wikipedia/all-access/\(wikiDate)")!,
                directTerms: true,
                bucket: .wiki,
                customUserAgent: wikimediaUserAgent,
                parser: { parseWikimediaTopJSON($0, isChinese: false) }
            ),
            FeedSource(
                id: "gtrends_hk",
                displayName: "Google热搜HK",
                url: URL(string: "https://trends.google.com/trending/rss?geo=HK")!,
                directTerms: true,
                bucket: .overseas,
                parser: { parseGoogleTrendsRSS($0, convertSimplified: true) }
            ),
            FeedSource(
                id: "gtrends_tw",
                displayName: "Google热搜TW",
                url: URL(string: "https://trends.google.com/trending/rss?geo=TW")!,
                directTerms: true,
                bucket: .overseas,
                parser: { parseGoogleTrendsRSS($0, convertSimplified: true) }
            ),
            FeedSource(
                id: "gtrends_us",
                displayName: "Google热搜US",
                url: URL(string: "https://trends.google.com/trending/rss?geo=US")!,
                directTerms: true,
                bucket: .overseas,
                parser: { parseGoogleTrendsRSS($0, convertSimplified: false) }
            ),
            FeedSource(
                id: "gnews_world",
                displayName: "Google国际",
                url: URL(string: "https://news.google.com/rss/headlines/section/topic/WORLD?hl=zh-CN&gl=CN&ceid=CN:zh-Hans")!,
                directTerms: false,
                bucket: .overseas,
                parser: parseGoogleNewsRSS
            ),
            FeedSource(
                id: "gnews_sports",
                displayName: "Google体育",
                url: URL(string: "https://news.google.com/rss/headlines/section/topic/SPORTS?hl=zh-CN&gl=CN&ceid=CN:zh-Hans")!,
                directTerms: false,
                bucket: .overseas,
                parser: parseGoogleNewsRSS
            ),
            FeedSource(
                id: "gnews_tech",
                displayName: "Google科技",
                url: URL(string: "https://news.google.com/rss/headlines/section/topic/TECHNOLOGY?hl=zh-CN&gl=CN&ceid=CN:zh-Hans")!,
                directTerms: false,
                bucket: .overseas,
                parser: parseGoogleNewsRSS
            ),
            FeedSource(
                id: "bbc_zh",
                displayName: "BBC中文",
                url: URL(string: "https://feeds.bbci.co.uk/zhongwen/simp/rss.xml")!,
                directTerms: false,
                bucket: .overseas,
                parser: parseBBCChineseRSS
            ),
            FeedSource(
                id: "hn",
                displayName: "Hacker News",
                url: URL(string: "https://hn.algolia.com/api/v1/search?tags=front_page&hitsPerPage=30")!,
                directTerms: false,
                bucket: .tech,
                parser: parseHackerNewsJSON
            ),
        ]
    }

    static var defaultFeeds: [FeedSource] { activeFeeds() }

    /// 精选常青国内外热词兜底（含 F1 / 国际体育 / AI 科技 / 芯片 / 国际热点人物）
    static let baselineTerms: [String] = [
        // 国内 AI / 科技 / 文化
        "DeepSeek", "OpenClaw", "Antigravity", "Qwen", "Claude", "Gemini",
        "Cursor", "Manus", "Vibecoding", "MCP", "豆包", "千问", "扣子",
        "宇树", "具身智能", "大模型", "智驾", "鸿蒙", "尊界", "哪吒2",
        "黑神话", "泡泡玛特", "小米SU7", "智谱", "月之暗面",
        // F1 / 赛车
        "安东内利", "Antonelli", "维斯塔潘", "Verstappen", "皮亚斯特里", "Piastri",
        "诺里斯", "Norris", "勒克莱尔", "Leclerc", "汉密尔顿", "Hamilton",
        "拉塞尔", "Russell", "塞恩斯", "Sainz", "阿隆索", "Alonso",
        "阿尔本", "角田裕毅", "贝尔曼", "Bearman", "劳森", "哈贾尔", "Hadjar",
        "博托莱托", "Bortoleto", "霍肯伯格", "加斯利", "奥康", "斯特罗尔", "科拉平托",
        "梅赛德斯", "迈凯伦", "法拉利", "红牛", "阿斯顿马丁", "威廉姆斯", "索伯",
        "沃尔夫", "霍纳", "纽维",
        // 国际体育（足球 / NBA / 网球 / MLB）
        "亚马尔", "姆巴佩", "贝林厄姆", "哈兰德", "维尼修斯", "罗德里", "帕尔默",
        "萨卡", "佩德里", "维尔茨", "穆西亚拉", "文班亚马", "东契奇", "约基奇",
        "亚历山大", "爱德华兹", "布伦森", "塔图姆", "大谷翔平", "阿尔卡拉斯",
        "辛纳", "德约科维奇", "萨巴伦卡", "斯瓦泰克", "郑钦文",
        // 全球 AI / 科技 / 芯片 / 航天
        "OpenAI", "Anthropic", "DeepMind", "Perplexity", "Mistral", "xAI", "Grok",
        "ChatGPT", "Llama", "Windsurf", "英伟达", "台积电", "阿斯麦", "博通",
        "帕兰提尔", "星链", "星舰", "特斯拉", "黄仁勋", "奥特曼", "马斯克",
        "扎克伯格", "阿莫代伊", "哈萨比斯", "卡帕西", "苏茨克维", "李飞飞",
        // 国际时政 / 影视文化
        "特朗普", "万斯", "鲁比奥", "鲍威尔", "内塔尼亚胡", "泽连斯基",
        "斯塔默", "马克龙", "米莱", "爱泼斯坦", "复仇者联盟", "末日博士", "阿凡达",
    ]

    private static let englishStopwords: Set<String> = [
        "the", "and", "for", "with", "from", "this", "that", "your", "have", "will",
        "are", "was", "were", "not", "but", "all", "can", "get", "set", "out", "now",
        "pro", "max", "plus", "mini", "ultra", "new", "app", "ios", "mac", "web", "api",
        "http", "https", "www", "com", "org", "net", "pdf", "png", "jpg", "jpeg", "gif",
        "svg", "usb", "cpu", "gpu", "ram", "ssd", "hdd", "note", "air", "watch", "news",
        "video", "live", "top", "hot", "day", "year", "time", "user", "code", "data",
        "file", "free", "test", "demo", "beta", "alpha", "preview", "update", "version",
        "release", "official", "china", "world", "more", "best", "real", "open", "auto",
        "fast", "smart", "super", "hyper", "meta", "one", "two", "how", "why", "what",
        "when", "where", "who", "its", "our", "you", "they", "them", "been", "into",
        "over", "under", "about", "after", "before", "mode", "tool", "tools", "help",
        "work", "home", "chat", "post", "page", "list", "view", "link", "site", "info",
        "tech", "android", "iphone", "ipad", "macos", "windows", "linux", "send", "save",
        "sync", "like", "just", "only", "very", "good", "high", "low", "big", "old",
        "show", "ask", "tell", "main", "wiki", "wikipedia", "special", "search",
    ]

    private static let cjkTrailingNoise = [
        "调查结果发布", "最新进展", "调查细节", "发文回应", "事件", "回应", "通报",
        "致歉", "道歉", "热议", "曝光", "发布", "详情", "原因", "细节", "最新", "进展"
    ]

    private static let cjkRejectedTerms: Set<String> = [
        "我们", "你们", "他们", "她们", "自己", "什么", "怎么", "为什么", "因为", "所以",
        "但是", "如果", "已经", "开始", "发现", "表示", "认为", "可能", "需要", "应该",
        "可以", "没有", "不是", "还是", "或者", "以及", "关于", "对于", "今天", "明天",
        "昨天", "今年", "明年", "去年", "目前", "官方", "消息", "记者", "央视", "网友",
        "回应", "通报", "事件", "视频", "曝光", "发布", "最新", "首次", "正式", "中国",
        "美国", "日本", "韩国", "全球", "全国", "国内", "国外", "公司", "集团", "平台",
        "新华网", "凤凰网", "观察者网", "中国新闻网", "中国日报网", "财联社", "央视网",
        "人民网", "人民日报", "联合早报", "纽约时报", "华尔街日报", "上观新闻", "中华网",
        "自贡网", "谷歌新闻", "维基百科", "首页", "主页面",
    ]

    private static let mixedPrefixNoiseChars: Set<Character> = Set("的了在是我有和就不人都一个上也很到说要去会着没看与及或把被让给从对向为以评刷用登录陆披露发布采用再喜欢普通码农搭载")

    private static let modelVariantSuffixes = [
        "-Uncensored", "-Instruct", "-Preview", "-GSQ-RCO", "-GGUF", "-AWQ", "-GPTQ",
        "-MLX", "-FP8", "-FP16", "-BF16", "-INT4", "-INT8", "-8bit", "-4bit", "-2bit",
        "-Q4", "-Q8", "-LoRA", "-Base", "-Chat"
    ]

    private let cacheURL: URL
    private let lock = NSLock()
    private var items: [TrendingHotwordItem] = []
    private var scoreByKey: [String: Int] = [:]
    private var indexedEntries: [GbrianName] = []
    private var updatedAt: Date?
    private var sourceCounts: [String: Int] = [:]
    private var isRefreshing = false
    private var lastError: String?
    private var lastFailureAt: Date?

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 16
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    init(cacheURL: URL? = nil) {
        if let cacheURL {
            self.cacheURL = cacheURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.cacheURL = support
                .appendingPathComponent("Liquid", isDirectory: true)
                .appendingPathComponent("trending-hotwords.json")
        }
        loadCacheOrBaseline()
    }

    var termCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }

    func snapshot() -> TrendingHotwordsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return TrendingHotwordsSnapshot(
            items: items,
            updatedAt: updatedAt,
            sourceCounts: sourceCounts,
            isRefreshing: isRefreshing,
            lastError: lastError
        )
    }

    func topTerms(limit: Int = 8) -> [String] {
        guard limit > 0, UserPrefs.trendingHotwordsEnabled else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return Array(items.prefix(limit).map(\.term))
    }

    func allTerms(limit: Int = 1500) -> [String] {
        guard limit > 0, UserPrefs.trendingHotwordsEnabled else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return Array(items.prefix(limit).map(\.term))
    }

    /// 普通打字精确匹配（含是否全拼精确命中标记，供 InputController 智能置顶判断）
    func detailedMatches(for preedit: String, limit: Int = 2) -> [TrendingHotwordMatch] {
        guard limit > 0,
              UserPrefs.trendingHotwordsEnabled,
              !PrivacyGuard.isSecureInputActive() else {
            return []
        }
        let normalizedInput = preedit.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalizedInput.count >= 3 else { return [] }

        lock.lock()
        let entries = indexedEntries
        let scores = scoreByKey
        lock.unlock()
        guard !entries.isEmpty else { return [] }

        let rawHits = GbrianSync.matchNames(preedit: normalizedInput, people: entries, limit: max(8, limit * 4))
        let filtered = rawHits.filter { hit in
            let isLatin = Self.isPureLatinOrAlnum(hit.display)
            if hit.score == 1000 {
                return normalizedInput.count >= 4 || (isLatin && normalizedInput.count >= 3)
            }
            if hit.score == 900 {
                return normalizedInput.count >= 3
            }
            if hit.score >= 800 {
                return isLatin && normalizedInput.count >= 4
            }
            return false
        }

        return filtered
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                let ls = scores[lhs.display.lowercased()] ?? 0
                let rs = scores[rhs.display.lowercased()] ?? 0
                if ls != rs { return ls > rs }
                return lhs.display.count < rhs.display.count
            }
            .prefix(limit)
            .map { hit in
                TrendingHotwordMatch(
                    term: hit.display,
                    exactFullMatch: hit.score == 1000,
                    score: hit.score
                )
            }
    }

    func matches(for preedit: String, limit: Int = 2) -> [String] {
        detailedMatches(for: preedit, limit: limit).map(\.term)
    }

    func clearCache() {
        try? FileManager.default.removeItem(at: cacheURL)
        lock.lock()
        updatedAt = nil
        sourceCounts = [:]
        lastError = nil
        lastFailureAt = nil
        applyLocked(items: Self.baselineItems())
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
        }
    }

    func refreshIfNeeded(
        force: Bool = false,
        feeds: [FeedSource]? = nil,
        completion: ((TrendingHotwordsSnapshot) -> Void)? = nil
    ) {
        if !force && !UserPrefs.trendingHotwordsEnabled {
            completion?(snapshot())
            return
        }

        let now = Date()
        let ttl = TimeInterval(UserPrefs.trendingHotwordsRefreshHours) * 3600

        lock.lock()
        if isRefreshing {
            lock.unlock()
            return
        }
        if !force {
            if let updatedAt, now.timeIntervalSince(updatedAt) < ttl {
                lock.unlock()
                return
            }
            if let lastFailureAt, now.timeIntervalSince(lastFailureAt) < Self.failureBackoffSeconds {
                lock.unlock()
                return
            }
        }
        isRefreshing = true
        lastError = nil
        lock.unlock()

        let activeFeedList = feeds ?? Self.activeFeeds(now: now)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let group = DispatchGroup()
            let resultsLock = NSLock()
            var batches: [(source: String, directTerms: Bool, titles: [String])] = []
            var counts: [String: Int] = [:]
            var succeededSources = 0

            for feed in activeFeedList {
                group.enter()
                var req = URLRequest(url: feed.url)
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.timeoutInterval = 10
                req.setValue(feed.customUserAgent ?? Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
                self.session.dataTask(with: req) { data, response, error in
                    defer { group.leave() }
                    guard error == nil,
                          let data,
                          let http = response as? HTTPURLResponse,
                          (200...299).contains(http.statusCode) else {
                        return
                    }
                    let titles = feed.parser(data)
                    guard !titles.isEmpty else { return }
                    resultsLock.lock()
                    batches.append((source: feed.id, directTerms: feed.directTerms, titles: titles))
                    counts[feed.id] = titles.count
                    succeededSources += 1
                    resultsLock.unlock()
                }.resume()
            }

            group.wait()

            let liveOnly = Self.extractTrendingItems(
                from: batches,
                includeBaseline: false,
                limit: Self.maxCachedTerms
            )
            let snap: TrendingHotwordsSnapshot
            if succeededSources > 0 && liveOnly.count >= 10 {
                let merged = Self.extractTrendingItems(
                    from: batches,
                    includeBaseline: true,
                    limit: Self.maxCachedTerms
                )
                let finishedAt = Date()
                self.lock.lock()
                self.applyLocked(items: merged)
                self.updatedAt = finishedAt
                self.sourceCounts = counts
                self.isRefreshing = false
                self.lastError = nil
                self.lastFailureAt = nil
                snap = TrendingHotwordsSnapshot(
                    items: self.items,
                    updatedAt: self.updatedAt,
                    sourceCounts: self.sourceCounts,
                    isRefreshing: false,
                    lastError: nil
                )
                self.lock.unlock()
                self.saveCache(
                    TrendingHotwordsCache(
                        version: Self.cacheVersion,
                        updatedAt: finishedAt,
                        sourceCounts: counts,
                        items: merged
                    )
                )
                DebugLog.log("联网热词刷新完成: \(merged.count) 条 (live=\(liveOnly.count), sources=\(succeededSources)/\(activeFeedList.count))")
            } else {
                self.lock.lock()
                self.isRefreshing = false
                self.lastFailureAt = Date()
                self.lastError = succeededSources == 0 ? "暂无法连接公开热榜" : "解析到的有效热词过少"
                snap = TrendingHotwordsSnapshot(
                    items: self.items,
                    updatedAt: self.updatedAt,
                    sourceCounts: self.sourceCounts,
                    isRefreshing: false,
                    lastError: self.lastError
                )
                self.lock.unlock()
                DebugLog.log("联网热词刷新跳过覆盖: \(snap.lastError ?? "unknown")")
            }

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
                completion?(snap)
            }
        }
    }

    // MARK: - 缓存读写

    private func loadCacheOrBaseline() {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode(TrendingHotwordsCache.self, from: data),
           decoded.version == Self.cacheVersion,
           !decoded.items.isEmpty,
           Date().timeIntervalSince(decoded.updatedAt) <= Self.maxStaleSeconds {
            applyLocked(items: decoded.items)
            updatedAt = decoded.updatedAt
            sourceCounts = decoded.sourceCounts
            return
        }
        applyLocked(items: Self.baselineItems())
    }

    func saveCacheForTesting(_ cache: TrendingHotwordsCache) {
        saveCache(cache)
    }

    private func saveCache(_ cache: TrendingHotwordsCache) {
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(cache)
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            DebugLog.log("联网热词缓存写入失败: \(error.localizedDescription)")
        }
    }

    private func applyLocked(items newItems: [TrendingHotwordItem]) {
        items = newItems
        var scores: [String: Int] = [:]
        var entries: [GbrianName] = []
        entries.reserveCapacity(newItems.count)
        for item in newItems {
            scores[item.term.lowercased()] = item.score
            if let entry = GbrianSync.buildNameEntry(display: item.term) {
                entries.append(entry)
            }
        }
        scoreByKey = scores
        indexedEntries = entries
    }

    private static func baselineItems() -> [TrendingHotwordItem] {
        baselineTerms.map { TrendingHotwordItem(term: $0, score: 15, sources: ["baseline"]) }
    }

    // MARK: - 繁简转换

    static func toSimplifiedChinese(_ text: String) -> String {
        guard text.contains(where: isCJK) else { return text }
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, "Traditional-Simplified" as CFString, false)
        return mutable as String
    }

    // MARK: - 公开源解析（纯函数，便于离线单测）

    static func parseBaiduBoardJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let cards = dataObj["cards"] as? [[String: Any]],
              let firstCard = cards.first,
              let content = firstCard["content"] as? [[String: Any]] else {
            return []
        }
        var words: [String] = []
        for entry in content {
            if let nested = entry["content"] as? [[String: Any]] {
                for item in nested {
                    if let w = (item["word"] as? String) ?? (item["query"] as? String) {
                        let trimmed = w.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { words.append(trimmed) }
                    }
                }
            } else if let w = (entry["word"] as? String) ?? (entry["query"] as? String) {
                let trimmed = w.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { words.append(trimmed) }
            }
        }
        return words
    }

    static func parseBilibiliSearchJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let trending = dataObj["trending"] as? [String: Any],
              let list = trending["list"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item in
            let raw = (item["keyword"] as? String) ?? (item["show_name"] as? String)
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func parseDouyinHotJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["word_list"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item in
            let trimmed = (item["word"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func parseToutiaoHotJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item in
            let trimmed = (item["Title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func parseV2EXHotJSON(_ data: Data) -> [String] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item in
            let trimmed = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func parseHackerNewsJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let hits = root["hits"] as? [[String: Any]] else {
            return []
        }
        return hits.compactMap { item in
            let trimmed = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func parseHuggingFaceTrendingJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["recentlyTrending"] as? [[String: Any]] else {
            return []
        }
        var results: [String] = []
        for entry in list {
            guard let repoData = entry["repoData"] as? [String: Any],
                  let repoID = repoData["id"] as? String else {
                continue
            }
            let base = repoID.split(separator: "/").last.map(String.init) ?? repoID
            let cleaned = stripModelVariantSuffixes(base)
            if cleaned.count >= 2 && cleaned.count <= 24 {
                results.append(cleaned)
            }
            if let family = extractModelFamily(cleaned), family.lowercased() != cleaned.lowercased() {
                results.append(family)
            }
        }
        return results
    }

    static func parseWikimediaTopJSON(_ data: Data, isChinese: Bool) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["items"] as? [[String: Any]],
              let first = items.first,
              let articles = first["articles"] as? [[String: Any]] else {
            return []
        }
        let maxArticles = isChinese ? 350 : 220
        var results: [String] = []
        results.reserveCapacity(maxArticles)

        for entry in articles.prefix(maxArticles) {
            guard let rawArticle = entry["article"] as? String else { continue }
            if rawArticle.contains(":") || rawArticle.hasPrefix(".") || rawArticle == "Main_Page"
                || rawArticle == "首页" || rawArticle == "首頁"
                || rawArticle.hasPrefix("List_of_") || rawArticle.hasPrefix("Deaths_in_")
                || rawArticle.hasPrefix("Killing_of_") || rawArticle.contains("_in_202")
                || rawArticle.hasPrefix("XXXX") {
                continue
            }
            if isChinese, (rawArticle.contains("列表") || rawArticle.contains("年電影") || rawArticle.contains("年电影")
                || rawArticle.contains("年電視劇") || rawArticle.contains("年电视剧")) {
                continue
            }

            var title = rawArticle
            if let parenRange = title.range(of: #"\s*\([^)]*\)$"#, options: .regularExpression) {
                title.removeSubrange(parenRange)
            }
            if let parenUnder = title.range(of: #"_\([^)]*\)$"#, options: .regularExpression) {
                title.removeSubrange(parenUnder)
            }
            title = title.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard title.count >= 2 else { continue }

            if isChinese {
                let simp = toSimplifiedChinese(title)
                if simp.contains("·") {
                    let parts = simp.split(separator: "·").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if let surname = parts.last, surname.count >= 2, surname.count <= 6, surname.allSatisfy({ isCJK($0) }) {
                        results.append(surname)
                    }
                    if simp.count <= 8 {
                        results.append(simp)
                    }
                } else if simp.contains("：") || simp.contains(":") {
                    let parts = simp.split(whereSeparator: { $0 == "：" || $0 == ":" }).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    for part in parts where part.count >= 2 && part.count <= 8 {
                        results.append(part)
                    }
                } else if simp.count >= 2 && simp.count <= 12 {
                    results.append(simp)
                }
            } else {
                // 英文维基只保留干净的 1~2 词专有名词
                let words = title.split(separator: " ")
                guard words.count >= 1, words.count <= 2,
                      title.count >= 3, title.count <= 22,
                      !title.contains(","),
                      let firstChar = title.first, firstChar.isLetter else {
                    continue
                }
                if englishStopwords.contains(title.lowercased()) { continue }
                results.append(title)
            }
        }
        return results
    }

    static func parseGoogleTrendsRSS(_ data: Data, convertSimplified: Bool) -> [String] {
        var results: [String] = []
        for rawTitle in parseRSSTitles(data) {
            let parts = rawTitle.components(separatedBy: " vs ")
            for part in parts {
                var term = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if convertSimplified { term = toSimplifiedChinese(term) }
                if term.count >= 2 && term.count <= 22 {
                    results.append(term)
                }
            }
        }
        return results
    }

    static func parseGoogleNewsRSS(_ data: Data) -> [String] {
        parseRSSTitles(data).compactMap { raw in
            var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = title.range(of: " - ", options: .backwards) {
                title = String(title[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let simp = toSimplifiedChinese(title)
            return simp.isEmpty ? nil : simp
        }
    }

    static func parseBBCChineseRSS(_ data: Data) -> [String] {
        parseRSSTitles(data).map { toSimplifiedChinese($0) }
    }

    static func parseRSSTitles(_ data: Data) -> [String] {
        guard let xml = String(data: data, encoding: .utf8) else { return [] }
        let pattern = #"<item\b[^>]*>[\s\S]*?<title>(?:<!\[CDATA\[)?([\s\S]*?)(?:\]\]>)?</title>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = xml as NSString
        let matches = regex.matches(in: xml, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            let raw = ns.substring(with: match.range(at: 1))
            let decoded = decodeXMLEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            return decoded.isEmpty ? nil : decoded
        }
    }

    // MARK: - 词条清洗、NER 与分桶配额聚合

    static func extractTrendingItems(
        from batches: [(source: String, directTerms: Bool, titles: [String])],
        includeBaseline: Bool = true,
        limit: Int = maxCachedTerms
    ) -> [TrendingHotwordItem] {
        struct Aggregate {
            var display: String
            var baseScore: Int
            var sources: Set<String>
        }
        var map: [String: Aggregate] = [:]

        func record(_ raw: String, source: String, weight: Int) {
            let term = normalizeTerm(raw)
            guard isAcceptableTerm(term) else { return }
            let key = term.lowercased()
            if var existing = map[key] {
                if !existing.sources.contains(source) {
                    existing.sources.insert(source)
                }
                existing.baseScore = max(existing.baseScore, weight)
                if displayScore(term) > displayScore(existing.display) {
                    existing.display = term
                }
                map[key] = existing
            } else {
                map[key] = Aggregate(display: term, baseScore: weight, sources: [source])
            }
        }

        for batch in batches {
            let isHF = batch.source == "huggingface"
            let isWiki = batch.source == "wiki_zh" || batch.source == "wiki_en"
            for (idx, title) in batch.titles.enumerated() {
                let rankBonus = max(0, 12 - idx / (isWiki ? 25 : 3))
                if isHF {
                    record(title, source: batch.source, weight: 40 + rankBonus)
                    continue
                }
                if batch.directTerms {
                    let direct = normalizeTerm(title)
                    let maxLen = isWiki ? (direct.contains(where: isCJK) ? 12 : 22) : 20
                    if direct.count >= 2 && direct.count <= maxLen {
                        if direct.contains(where: isCJK) && direct.contains(" ") { continue }
                        record(direct, source: batch.source, weight: (isWiki ? 40 : 45) + rankBonus)
                    }
                    continue
                }

                // 短词条（如 B站/抖音热搜里的 2~6 字热词）直接收录，并剥离新闻尾部动词
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 2 && trimmed.count <= 6 && !containsSentencePunctuation(trimmed) {
                    var shortTerm = trimmed
                    for suffix in cjkTrailingNoise where shortTerm.hasSuffix(suffix) && shortTerm.count > suffix.count + 1 {
                        shortTerm.removeLast(suffix.count)
                        break
                    }
                    record(shortTerm, source: batch.source, weight: 42 + rankBonus)
                }

                // 1) 书名号/引号/方括号实体
                for entity in extractBracketEntities(from: trimmed) {
                    record(entity, source: batch.source, weight: 46 + rankBonus)
                }
                // 2) 中英数字混合产品/型号（如 尊界V800、天玑7550、哪吒2、沙丘3）
                for token in extractMixedTokens(from: trimmed) {
                    record(token, source: batch.source, weight: 48 + rankBonus)
                }
                // 3) 英文/AI/科技标识符（如 DeepSeek、vibecoding、3FS、REDMI）
                for token in extractLatinTokens(from: trimmed) {
                    record(token, source: batch.source, weight: 44 + rankBonus)
                }
                // 4) macOS NaturalLanguage 命名实体（人名/机构名/地名）
                for entity in extractNamedEntities(from: trimmed) {
                    record(entity, source: batch.source, weight: 38 + rankBonus)
                }
            }
        }

        let allLive: [TrendingHotwordItem] = map.values.map { agg in
            let crossSourceBoost = max(0, agg.sources.count - 1) * 30
            return TrendingHotwordItem(
                term: agg.display,
                score: agg.baseScore + crossSourceBoost,
                sources: agg.sources.sorted()
            )
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.sources.count != rhs.sources.count { return lhs.sources.count > rhs.sources.count }
            return lhs.term.count < rhs.term.count
        }

        // 分桶配额保护，避免国内热搜把海外 / 维基 / 科技词全部挤出
        let quotas: [FeedBucket: Int] = [
            .domestic: 450,
            .overseas: 350,
            .wiki: 400,
            .tech: 200,
        ]
        var bucketCounts: [FeedBucket: Int] = [:]
        var selected: [TrendingHotwordItem] = []
        var selectedKeys = Set<String>()

        for item in allLive {
            let primaryBucket = item.sources.compactMap { bucket(for: $0) }.first ?? .domestic
            let count = bucketCounts[primaryBucket, default: 0]
            let cap = quotas[primaryBucket] ?? 400
            guard count < cap else { continue }
            bucketCounts[primaryBucket] = count + 1
            selected.append(item)
            selectedKeys.insert(item.term.lowercased())
        }

        if includeBaseline {
            for term in baselineTerms {
                let key = term.lowercased()
                if selectedKeys.insert(key).inserted {
                    selected.append(TrendingHotwordItem(term: term, score: 15, sources: ["baseline"]))
                }
            }
        }

        selected.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.sources.count != rhs.sources.count { return lhs.sources.count > rhs.sources.count }
            return lhs.term.count < rhs.term.count
        }
        return Array(selected.prefix(limit))
    }

    private static func extractBracketEntities(from text: String) -> [String] {
        let pattern = #"[《「【“\"']([^》」】”\"'\n]{2,14})[》」】”\"']"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            var inner = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            for suffix in cjkTrailingNoise where inner.hasSuffix(suffix) && inner.count > suffix.count + 1 {
                inner.removeLast(suffix.count)
                break
            }
            return (inner.count >= 2 && inner.count <= 14) ? inner : nil
        }
    }

    private static func extractMixedTokens(from text: String) -> [String] {
        // 严格匹配产品/型号词：
        // 1) 2~3 个汉字 + 含数字的型号/代号（如 尊界V800、天玑7550、索尼A7S4、小米SU7、华为P80）
        // 2) 2~3 个汉字 + 1~2 位独立数字（如 哪吒2、沙丘3、复联5、千问3），禁止截断 200亿 / 3FS 等长串
        let pattern = #"(?<![\p{Han}])[\p{Han}]{2,3}\s?(?:[A-Za-z][A-Za-z0-9\-]{0,6}\d[A-Za-z0-9\-]{0,3}|\d{1,2}(?![0-9A-Za-z年月日元倍个万亿%点岁层天号]))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        var out: [String] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range).replacingOccurrences(of: " ", with: "")
            let cjkPrefix = String(raw.prefix(while: { isCJK($0) }))
            guard cjkPrefix.count >= 2, cjkPrefix.count <= 3 else { continue }
            guard !cjkPrefix.contains(where: { mixedPrefixNoiseChars.contains($0) }) else { continue }
            out.append(raw)
        }
        return out
    }

    private static func extractLatinTokens(from text: String) -> [String] {
        let pattern = #"\b[A-Za-z0-9][A-Za-z0-9.\-]{1,19}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        var out: [String] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
            guard token.count >= 2, token.count <= 20 else { continue }
            guard token.contains(where: \.isLetter) else { continue }
            let lower = token.lowercased()
            if englishStopwords.contains(lower) { continue }
            if lower.hasSuffix("mah") || lower.hasSuffix("ghz") || lower.hasSuffix("mhz")
                || lower.hasSuffix("gb") || lower.hasSuffix("tb") || lower.hasSuffix("mb")
                || lower.hasSuffix("mm") || lower.hasSuffix("cm") || lower.hasSuffix("km")
                || lower.hasSuffix("hz") || lower.hasSuffix("px") || lower.hasSuffix("fps") {
                continue
            }
            if token.count == 2 && !token.allSatisfy({ $0.isUppercase || $0.isNumber }) {
                continue
            }
            out.append(token)
        }
        return out
    }

    private static func extractNamedEntities(from text: String) -> [String] {
        guard text.contains(where: isCJK) else { return [] }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var results: [String] = []
        let options: NLTagger.Options = [.omitWhitespace, .omitPunctuation, .joinNames]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: options) { tag, range in
            if tag == .personalName || tag == .organizationName || tag == .placeName {
                let value = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if value.count >= 2 && value.count <= 10 && value.contains(where: isCJK) {
                    results.append(value)
                }
            }
            return true
        }
        return results
    }

    private static func stripModelVariantSuffixes(_ name: String) -> String {
        var result = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            for suffix in modelVariantSuffixes {
                if result.lowercased().hasSuffix(suffix.lowercased()), result.count > suffix.count + 2 {
                    result.removeLast(suffix.count)
                    changed = true
                    break
                }
            }
        }
        if let range = result.range(of: #"-\d{4}$"#, options: .regularExpression), result.count > 8 {
            result.removeSubrange(range)
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
    }

    private static func extractModelFamily(_ name: String) -> String? {
        guard let first = name.split(separator: "-").first.map(String.init),
              first.count >= 3,
              first.contains(where: \.isLetter) else {
            return nil
        }
        return first
    }

    private static func normalizeTerm(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "“”\"'‘’《》「」【】()（）,:;!?，。：；！？")))
        while s.contains("  ") {
            s = s.replacingOccurrences(of: "  ", with: " ")
        }
        return s
    }

    private static func isAcceptableTerm(_ term: String) -> Bool {
        guard term.count >= 2, term.count <= 22 else { return false }
        if cjkRejectedTerms.contains(term) { return false }
        if englishStopwords.contains(term.lowercased()) { return false }
        if term.allSatisfy({ $0.isNumber || $0.isPunctuation || $0.isWhitespace }) { return false }
        if term.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "/" || $0 == "\\" }) { return false }
        if term.contains(" ") && term.contains(where: isCJK) { return false }
        if containsSentencePunctuation(term) { return false }
        if term.count > 12 && term.contains(where: isCJK) { return false }
        return true
    }

    private static func containsSentencePunctuation(_ s: String) -> Bool {
        s.contains(where: { "，。；！？：,;!?".contains($0) })
    }

    private static func displayScore(_ term: String) -> Int {
        let hasUpper = term.contains(where: \.isUppercase)
        let hasLower = term.contains(where: \.isLowercase)
        if hasUpper && hasLower { return 3 }
        if hasUpper { return 2 }
        return 1
    }

    private static func decodeXMLEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    static func isCJK(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            (0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private static func isPureLatinOrAlnum(_ text: String) -> Bool {
        !text.isEmpty && !text.contains(where: isCJK) && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_") }
    }
}

// MARK: - 离线与在线自测

enum TrendingHotwordsSelfTest {
    struct TestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw TestError(message: message) }
    }

    static func runOffline() throws {
        // 繁简转换
        let simplified = TrendingHotwordsStore.toSimplifiedChinese("復仇者聯盟 · 安德烈亞·基米·安東內利")
        try check(simplified == "复仇者联盟 · 安德烈亚·基米·安东内利", "T->S failed: \(simplified)")

        let baiduPhraseJSON = Data(#"{"data":{"cards":[{"content":[{"content":[{"word":"灵感菇"},{"word":"东北人ABS系统"}]}]}]}}"#.utf8)
        let baiduRealtimeJSON = Data(#"{"data":{"cards":[{"content":[{"content":[{"word":"尊界V800调查结果发布"},{"word":"电影《沙丘3》中国首映礼取消"}]}]}]}}"#.utf8)
        let bilibiliJSON = Data(#"{"data":{"trending":{"list":[{"keyword":"央视披露尊界V800调查细节"},{"keyword":"DeepSeek发布3FS"}]}}}"#.utf8)
        let douyinJSON = Data(#"{"word_list":[{"word":"“尊界V800事件”调查结果发布"},{"word":"2027考研开考"}]}"#.utf8)
        let toutiaoJSON = Data(#"{"data":[{"Title":"人民日报评尊界V800事件"},{"Title":"江淮汽车道歉"}]}"#.utf8)
        let ithomeRSS = Data(#"<rss><channel><title>IT之家</title><item><title><![CDATA[DeepSeek 更新自研分布式文件系统 3FS，首次公开系统论文]]></title></item></channel></rss>"#.utf8)
        let v2exJSON = Data(#"[{"title":"每天看那么多人吹 vibecoding，是无脑吹还是真的很厉害？"}]"#.utf8)
        let hfJSON = Data(#"{"recentlyTrending":[{"repoData":{"id":"deepseek-ai/DeepSeek-V4.1-Flash-1214"}},{"repoData":{"id":"unsloth/Qwen4-35B-A3B-GGUF"}}]}"#.utf8)
        let wikiZhJSON = Data(#"{"items":[{"articles":[{"article":"安德烈亞·基米·安東內利"},{"article":"復仇者聯盟：末日崛起"},{"article":"Main_Page"},{"article":"Wikipedia:首页"},{"article":"2026年電影列表"}]}]}"#.utf8)
        let wikiEnJSON = Data(#"{"items":[{"articles":[{"article":"Howard_Lutnick"},{"article":"Anna's_Archive"},{"article":"List_of_Marvel_Cinematic_Universe_films"},{"article":"Deaths_in_2026"}]}]}"#.utf8)
        let gnewsRSS = Data(#"<rss><channel><item><title>F1新秀安东内利表现亮眼 - 新华网</title></item></channel></rss>"#.utf8)
        let gtrendsRSS = Data(#"<rss><channel><item><title>timberwolves vs lakers</title></item></channel></rss>"#.utf8)
        let hnJSON = Data(#"{"hits":[{"title":"Anthropic's Rattle Language"},{"title":"Gemini Helium"}]}"#.utf8)

        let bPhrase = TrendingHotwordsStore.parseBaiduBoardJSON(baiduPhraseJSON)
        let bReal = TrendingHotwordsStore.parseBaiduBoardJSON(baiduRealtimeJSON)
        let bili = TrendingHotwordsStore.parseBilibiliSearchJSON(bilibiliJSON)
        let douyin = TrendingHotwordsStore.parseDouyinHotJSON(douyinJSON)
        let toutiao = TrendingHotwordsStore.parseToutiaoHotJSON(toutiaoJSON)
        let ithome = TrendingHotwordsStore.parseRSSTitles(ithomeRSS)
        let v2ex = TrendingHotwordsStore.parseV2EXHotJSON(v2exJSON)
        let hf = TrendingHotwordsStore.parseHuggingFaceTrendingJSON(hfJSON)
        let wikiZh = TrendingHotwordsStore.parseWikimediaTopJSON(wikiZhJSON, isChinese: true)
        let wikiEn = TrendingHotwordsStore.parseWikimediaTopJSON(wikiEnJSON, isChinese: false)
        let gnews = TrendingHotwordsStore.parseGoogleNewsRSS(gnewsRSS)
        let gtrends = TrendingHotwordsStore.parseGoogleTrendsRSS(gtrendsRSS, convertSimplified: false)
        let hn = TrendingHotwordsStore.parseHackerNewsJSON(hnJSON)

        try check(bPhrase.contains("灵感菇"), "baidu_phrase parse failed: \(bPhrase)")
        try check(hf.contains("DeepSeek-V4.1-Flash") && hf.contains("Qwen4"), "hf parse failed: \(hf)")
        try check(wikiZh.contains("安东内利") && wikiZh.contains("复仇者联盟") && wikiZh.contains("末日崛起"), "wikiZh parse failed: \(wikiZh)")
        try check(wikiEn.contains("Howard Lutnick") && wikiEn.contains("Anna's Archive") && !wikiEn.contains(where: { $0.hasPrefix("List of") || $0.hasPrefix("Deaths in") }), "wikiEn parse failed: \(wikiEn)")
        try check(gnews == ["F1新秀安东内利表现亮眼"], "gnews strip publisher failed: \(gnews)")
        try check(gtrends == ["timberwolves", "lakers"], "gtrends vs split failed: \(gtrends)")
        try check(hn.count == 2, "hn parse failed: \(hn)")

        let items = TrendingHotwordsStore.extractTrendingItems(
            from: [
                ("baidu_phrase", true, bPhrase),
                ("baidu_realtime", false, bReal),
                ("bilibili", false, bili),
                ("douyin", false, douyin),
                ("toutiao", false, toutiao),
                ("ithome", false, ithome),
                ("v2ex", false, v2ex),
                ("huggingface", false, hf),
                ("wiki_zh", true, wikiZh),
                ("wiki_en", true, wikiEn),
                ("gtrends_us", true, gtrends),
                ("gnews_sports", false, gnews),
                ("hn", false, hn),
            ],
            includeBaseline: true,
            limit: 1500
        )
        let terms = Set(items.map(\.term))
        for expected in ["灵感菇", "尊界V800", "DeepSeek", "3FS", "vibecoding", "Qwen4", "沙丘3", "安东内利", "Antonelli", "复仇者联盟", "末日崛起", "lakers", "timberwolves"] {
            try check(terms.contains(expected), "missing extracted term '\(expected)'")
        }
        for forbidden in ["发布3", "央视披露尊界V800", "汽车交了20", "你登陆B", "喜欢刷X", "新华网", "搭載2", "搭载2"] {
            try check(!terms.contains(forbidden), "noisy fragment leaked: '\(forbidden)'")
        }

        // 缓存写入与回读 + 打字精确匹配校验（含 安东内利 / Antonelli）
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("liquid-trending-selftest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let seedStore = TrendingHotwordsStore(cacheURL: tmpURL)
        seedStore.saveCacheForTesting(TrendingHotwordsCache(
            version: 2,
            updatedAt: Date(),
            sourceCounts: ["test": items.count],
            items: items
        ))

        let prevEnabled = UserPrefs.trendingHotwordsEnabled
        let prevSecure = PrivacyGuard.isSecureInputProvider
        UserPrefs.trendingHotwordsEnabled = true
        PrivacyGuard.isSecureInputProvider = { false }
        defer {
            UserPrefs.trendingHotwordsEnabled = prevEnabled
            PrivacyGuard.isSecureInputProvider = prevSecure
        }

        let reloaded = TrendingHotwordsStore(cacheURL: tmpURL)
        let andong = reloaded.detailedMatches(for: "andongneili")
        try check(andong.first?.term == "安东内利" && andong.first?.exactFullMatch == true, "andongneili exact match failed: \(andong)")
        try check(reloaded.matches(for: "antonelli").contains("Antonelli"), "antonelli match failed: \(reloaded.matches(for: "antonelli"))")
        try check(reloaded.matches(for: "zunjiev800").contains("尊界V800"), "exact mixed match failed")
        try check(reloaded.matches(for: "linggangu").contains("灵感菇"), "exact CJK match failed")
        try check(reloaded.matches(for: "lgg").contains("灵感菇"), "3-letter initials match failed")
        try check(reloaded.matches(for: "deepseek").contains("DeepSeek"), "exact latin match failed")
        try check(reloaded.matches(for: "deepse").contains("DeepSeek"), "prefix latin match failed")
        try check(reloaded.matches(for: "vibec").contains("vibecoding"), "prefix vibe match failed")
        try check(reloaded.matches(for: "zj").isEmpty, "2-letter query must stay empty")

        // 语音后处理同音 + 英文空格匹配校验
        let f1Match = VoicePostProcessor.matchRelevantTerms(
            in: "我看安东内里比赛",
            glossary: [],
            hotwords: ["安东内利", "无关词"],
            limit: 6
        )
        try check(f1Match.contains("安东内利"), "voice F1 homophone match failed: \(f1Match)")

        let latinMatch = VoicePostProcessor.matchRelevantTerms(
            in: "测试 deep seek 和 vibe coding",
            glossary: [],
            hotwords: ["DeepSeek", "vibecoding", "OtherThing"],
            limit: 6
        )
        try check(latinMatch.contains("DeepSeek") && latinMatch.contains("vibecoding"), "voice spaced latin match failed: \(latinMatch)")

        print("PASS: trending-selftest (\(items.count) terms, top=\(items.prefix(6).map(\.term).joined(separator: ", ")))")
    }

    static func runLiveFetch() throws {
        let done = DispatchSemaphore(value: 0)
        var result: TrendingHotwordsSnapshot?
        TrendingHotwordsStore.shared.refreshIfNeeded(force: true) { snap in
            result = snap
            done.signal()
        }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if done.wait(timeout: .now() + 0.05) == .success { break }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        guard let snap = result else {
            throw TestError(message: "live fetch timed out after 20s")
        }
        print("sourceCounts=\(snap.sourceCounts.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }.joined(separator: ", "))")
        print("total=\(snap.items.count) sources=\(snap.sourceCounts.count) error=\(snap.lastError ?? "none")")
        print("top30=\(snap.items.prefix(30).map(\.term).joined(separator: " | "))")
        let wikiSample = snap.items.filter { $0.sources.contains("wiki_zh") || $0.sources.contains("wiki_en") }.prefix(12).map(\.term)
        let overseasSample = snap.items.filter { $0.sources.contains(where: { $0.hasPrefix("gtrends_") || $0.hasPrefix("gnews_") || $0 == "bbc_zh" }) }.prefix(12).map(\.term)
        print("wikiSample=\(wikiSample.joined(separator: " | "))")
        print("overseasSample=\(overseasSample.joined(separator: " | "))")
        let andong = TrendingHotwordsStore.shared.detailedMatches(for: "andongneili")
        print("andongneili=\(andong)")
        try check(snap.items.count >= 500, "expected >= 500 trending terms, got \(snap.items.count)")
        try check(andong.first?.term == "安东内利" && andong.first?.exactFullMatch == true, "andongneili must match 安东内利 exactly")
        print("PASS: trending-fetch-test")
    }
}

// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import JavaScriptCore

/// 抖音 App 那边不要签名的接口（推荐、瀑布流、同城）。
/// 绝不能带账号：2026-12-28 拿真账号试过，网页登录的 sessionid 发给推荐接口一次，抖音当场作废这次登录
enum AppFeed {
    /// 随便生成的一串数字，存着一直用。每次都换的话，抖音每次都当成新机器，给的内容翻来覆去就那些
    private static let device: String = {
        let key = "awe.fall.device", d = UserDefaults.standard
        if let v = d.string(forKey: key) { return v }
        let v = String(Int64.random(in: 1_000_000_000_000_000...8_999_999_999_999_999))
        d.set(v, forKey: key)
        return v
    }()

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 12
        c.httpAdditionalHeaders = ["User-Agent": DouyinWeb.userAgent]
        return URLSession(configuration: c)
    }()

    /// round 从 1 开始，每次加一，拿到的基本都是没见过的
    static func get(_ path: String, round: Int, _ more: [String: String] = [:], agent: String? = nil) async throws -> (Data, URLResponse) {
        var c = URLComponents(string: "https://aweme.snssdk.com" + path)!
        c.queryItems = ["aid": "1128", "app_name": "aweme", "version_code": "416000", "device_platform": "iphone", "os_version": "26.0", "ac": "wifi",
                        "device_id": device, "count": "20", "pull_type": round == 1 ? "0" : "2", "refresh_index": String(round)]
            .merging(more) { $1 }.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: c.url!)
        if let agent { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
        let (data, r) = try await session.data(for: request)
        guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw DYError.blocked("HTTP \((r as? HTTPURLResponse)?.statusCode ?? 0)") }
        return (data, r)
    }

    /// 用网页接口那段脚本把返回整理成作品。一批有七八百 KB，不在主线程上做，免得划着划着掉帧
    static func tidy(_ data: Data, _ body: String) async -> String? {
        let script = "(function (raw) {" + DouyinBridge.requestJS + "\n" + body + "})"
        return await Task.detached(priority: .userInitiated) {
            guard let js = JSContext(virtualMachine: JSVirtualMachine()) else { return nil }
            let out = js.evaluateScript(script)?.call(withArguments: [String(decoding: data, as: UTF8.self)])
            return out?.isString == true ? out?.toString() : nil
        }.value
    }

    /// 一次给得少，并着要几批，按顺序拼起来
    static func batches(_ rounds: ClosedRange<Int>, _ fetch: @escaping @Sendable (Int) async throws -> [DYAweme]) async throws -> [DYAweme] {
        try await withThrowingTaskGroup(of: (Int, [DYAweme]).self) { g in
            for r in rounds { g.addTask { (r, try await fetch(r)) } }
            var got: [Int: [DYAweme]] = [:], failure: Error?
            while let next = await g.nextResult() {
                switch next {
                case .success(let (r, items)): got[r] = items
                case .failure(let e): failure = e
                }
            }
            if got.isEmpty, let failure { throw failure }
            return rounds.flatMap { got[$0] ?? [] }
        }
    }
}

/// 推荐从哪边拿，设置里可以换
public enum FeedSource: String, CaseIterable, Sendable {
    case app, web
    public static var current: FeedSource {
        get { UserDefaults.standard.string(forKey: "feed.source").flatMap(FeedSource.init) ?? .app }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "feed.source") }
    }
}

/// 账号兴趣：从登录态 Web 推荐、喜欢、历史里提取作者 / 话题 / 音乐，给匿名 App 短视频排序
struct RecommendTaste {
    private(set) var authors: [String: Double] = [:]
    private(set) var tags: [String: Double] = [:]
    private(set) var music: [String: Double] = [:]
    var hasSignal: Bool { !authors.isEmpty || !tags.isEmpty || !music.isEmpty }

    init(web: [DYAweme] = [], liked: [DYAweme] = [], history: [DYAweme] = []) {
        add(web, weight: 1.0)
        add(liked, weight: 1.6)
        add(history, weight: 1.3)
    }

    private mutating func add(_ items: [DYAweme], weight: Double) {
        for a in items where a.live == nil && a.isAd != true {
            if let id = Self.authorKey(a.author) {
                let followed = (a.author.follow ?? 0) > 0 ? 1.0 : 0.0
                let liked = (a.userDigged ?? 0) > 0 ? 1.0 : 0.0
                authors[id, default: 0] += weight + followed + liked
            }
            for t in a.hashtagNames ?? [] {
                let k = Self.norm(t)
                if !k.isEmpty { tags[k, default: 0] += weight }
            }
            let m = Self.norm(a.music)
            if !m.isEmpty { music[m, default: 0] += weight }
        }
    }

    private static func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private static func authorKey(_ a: DYAweme.Author) -> String? {
        if let s = a.secUid, !s.isEmpty { return "s:" + s }
        if let u = a.uid, !u.isEmpty { return "u:" + u }
        let n = norm(a.name)
        return n.isEmpty ? nil : "n:" + n
    }

    func score(_ a: DYAweme) -> Double {
        guard hasSignal else { return 0 }
        var score = 0.0
        if let id = Self.authorKey(a.author) {
            if let w = authors[id] { score += 4.0 + min(w, 6.0) }
            if (a.author.follow ?? 0) > 0 { score += 1.2 }
        }
        var tagHit = 0.0
        for t in Set((a.hashtagNames ?? []).map { Self.norm($0) }) where !t.isEmpty {
            if let w = tags[t] { tagHit += 1.5 + min(w, 3.0) }
        }
        score += min(tagHit, 7.0)
        let m = Self.norm(a.music)
        if !m.isEmpty, let w = music[m] { score += 2.0 + min(w, 3.0) }
        return score
    }

    func rank(_ items: [DYAweme]) -> (items: [DYAweme], matched: Int) {
        guard hasSignal else { return (items, 0) }
        let scored = items.enumerated().map { (offset: $0.offset, item: $0.element, score: self.score($0.element)) }
        let matched = scored.filter { $0.score > 0 }.count
        let sorted = scored.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.offset < b.offset
        }.map { $0.item }
        return (sorted, matched)
    }

    /// 只留 3 分钟内的竖屏视频，过滤广告、图文和直播卡片
    static func isShort(_ a: DYAweme) -> Bool {
        guard a.isAd != true, a.live == nil, a.images.isEmpty else { return false }
        return a.duration > 0 && a.duration <= HomeFeed.longest
    }

    /// 网页短内容和 App 短内容混排：网页短内容每三条插一条，其余用 App 排序结果补足
    static func mix(_ app: [DYAweme], web: [DYAweme]) -> [DYAweme] {
        var ids = Set<String>()
        let a = app.filter { ids.insert($0.id).inserted }
        var w: [DYAweme] = []
        for item in web where ids.insert(item.id).inserted { w.append(item) }
        var out = a
        let front = Array(w.prefix(4))
        for (i, item) in front.enumerated() {
            out.insert(item, at: min(out.count, i * 3))
        }
        if w.count > front.count { out.append(contentsOf: w.dropFirst(front.count)) }
        return out
    }
}

/// 推荐：抖音 App 首页那条流，竖屏短视频为主。网页的推荐一半是十分钟以上的横屏长视频。
/// 匿名的，不按账号的喜好推。里面的直播卡片没有拉流地址，不要
enum HomeFeed {
    /// 比这更长的不要
    static let longest = 180.0
    /// 用浏览器的 UA 会返回空的
    private static let agent = "Aweme 41.6.0 rv:416000 (iPhone; iOS 26.0; zh_CN) Cronet"
    @MainActor private static var round = 0

    static func posts() async throws -> [DYAweme] {
        let r = await MainActor.run { round += 1; return round }
        let (data, _) = try await AppFeed.get("/aweme/v1/feed/", round: r, ["type": "0", "version_name": "41.6.0"], agent: agent)
        let body = """
        const list = (parse(raw) || {}).aweme_list || [];
        return JSON.stringify(list.filter(a => a && a.aweme_id && a.video && a.aweme_type !== 101 && !a.is_ads && !a.raw_ad_data).map(mapA));
        """
        guard let json = await AppFeed.tidy(data, body) else { throw DYError.bad("推荐没有返回内容") }
        let all = try JSONDecoder().decode([DYAweme].self, from: Data(json.utf8))
        let items = all.filter { $0.duration <= longest }
        DYLiveModel.log("DDHOME round=\(r) 作品=\(all.count) 留下=\(items.count) \(data.count / 1024)KB")
        return items
    }
}

/// 同城：按城市代码给作品
enum NearbyFeed {
    @MainActor private static var round = 0

    static func posts(city: String) async throws -> [DYAweme] {
        let rounds = await MainActor.run { round += 2; return (round - 1)...round }
        return try await AppFeed.batches(rounds) { r in
            let (data, _) = try await AppFeed.get("/aweme/v1/nearby/feed/", round: r, ["city": city, "feed_style": "0"])
            // 字段和网页接口一样，用同一段脚本整理。直播和广告不要
            let body = """
            const list = (parse(raw) || {}).aweme_list || [];
            return JSON.stringify(list.filter(a => a && a.aweme_id && a.video && a.aweme_type !== 101 && !a.is_ads && !a.raw_ad_data).map(mapA));
            """
            guard let json = await AppFeed.tidy(data, body) else { throw DYError.bad("同城没有返回内容") }
            let items = try JSONDecoder().decode([DYAweme].self, from: Data(json.utf8))
            DYLiveModel.log("DDNEARBY round=\(r) city=\(city) 作品=\(items.count) \(data.count / 1024)KB")
            return items
        }
    }
}

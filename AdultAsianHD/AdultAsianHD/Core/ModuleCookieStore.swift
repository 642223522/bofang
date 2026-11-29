import Foundation

/// 模块 Cookie 仓（item 10，策略 A：只有 DoH 用这个仓；URLSession 路径不动）。
///
/// 背景：DoHFallbackClient.perform() 的 cookie jar + expiredKeys 是每次请求
/// 的局部变量（perform 内新建，请求结束即丢）。跨请求没有持久化——模块在
/// 列表页拿到的 cf_clearance/session，下一次 loadResource / 播放时 DoH
/// 路上是拿不到的，只能靠模块自己把 Cookie 塞进每条线的 header。
/// 这个仓把 Set-Cookie 按 scope（moduleId）持久下来，DoH 请求在 perform()
/// 入口按调用方 scope 播种，下跳重定向的种子里就带上了。
///
/// 设计（按归档方案，2026-11-28 run #34  deferred 时定稿）：
/// - (cookie, hostOnly) 成对存：host-only 与否只能从原始 Set-Cookie 行有无
///   Domain 属性看（HTTPCookie 本身不区分），perform() 的 Set-Cookie 循环
///   已算好，调 note(cookie:hostOnly:scope:) 时直接传进来，不再重解析。
/// - 播种按名合并进种子：store → 种子字典 → 每跳 jar / expiredNames；
///   同名时调用方请求头里的显式 Cookie 优先（模块点的线、现铸的头是当次
///   的决断，仓里的是历史值，不盖它）；仓只补头里没有的那个名。
/// - 过期键也按 scope 分：服务端 Max-Age=0 / 过期时间删掉的 cookie，
///   其 (name, domain, path) 范围键记在该 scope 下；播种时按
///   expiredKeyAppliesToSeed 同款域逻辑（精确域，或 domain-scope 且种子域
///   在其范围内）过滤，删掉的不会被播种复活。域级删除键能删掉同名同 path 的
///   host-only 旧值（见 isExpired 的域逻辑）；host-only 删除键只删精确域。
/// - 上限 50/scope，LRU 淘汰（淘汰最久没用过的；常用 session 不会被一波
///   一次性 Set-Cookie 顶掉——FIFO 会。满了不是静默丢：淘汰的是最旧的，
///   且 DEBUG 下打一条日志）。
/// - URLSession 路径（分支 3）本轮不动：它有自己的共享 cookie 仓，
///   与这个仓互不相通（见下面两个未决点）。
///
/// 未决点（归档设计留下的两个，保守处理，已明确标出，不静默猜）：
/// ① WKHTTPCookieStore 与本仓是否同步：否。证据：WKHTTPCookieStore 只在
///    CloudflareWarmup（预热 WebView 的 clearance）与 HLSJS/DASH 播放器
///    的 WebView 里出现，与 DoH 客户端没有任何共享通道；WebView 里过掉的
///    挑战 clearance 今天也不会流到 DoH 路上（现状如此，不回归）。同步
///    需要一座桥（读 WebView store → 写本仓，按域映射），是独立 feature，
///    不在本轮做。
/// ② 跨 scope 同名 cookie 冲突：按 scope 完全隔离。A 模块的 (host, name)
///    与 B 模块的 (host, name) 是两条互不相见的记录；播种只读调用方自己
///    的 scope，两个模块同时播也绝不串味（这是本仓存在的意义）。
/// 仓是 app 会话级单例：play()/stop() 不清（clearance 要活过切集/切片；
/// 淘汰只靠 LRU + 50 上限 + 服务端过期删除）。
final class ModuleCookieStore: @unchecked Sendable {
    static let shared = ModuleCookieStore()

    /// 每个 scope 最多存多少条 cookie。
    static let maxCookiesPerScope = 50

    private struct StoredCookie {
        let cookie: HTTPCookie
        let hostOnly: Bool
    }

    /// 服务端删掉的 cookie 的范围键（与 DoHFallbackClient.ExpiredCookieKey
    /// 同款语义：domain 已归一化；hostOnly=true 只匹配精确 host，
    /// false 匹配该域及其子域；path 精确相等）。
    private struct ExpiredKey: Hashable {
        let name: String
        let domain: String
        let hostOnly: Bool
        let path: String
    }

    private let lock = NSLock()
    /// scope → 身份键 → cookie。身份键 = name|归一化 domain|hostOnly|path。
    private var cookiesByScope: [String: [String: StoredCookie]] = [:]
    /// scope → 身份键的 LRU 顺序（最旧在前、最近用过在后）。
    private var lruOrderByScope: [String: [String]] = [:]
    /// scope → 过期范围键集合。
    private var expiredKeysByScope: [String: Set<ExpiredKey>] = [:]

    private init() {}

    private static func identityKey(name: String, domain: String, hostOnly: Bool, path: String) -> String {
        "\(name)|\(normalizedDomain(domain))|\(hostOnly ? 1 : 0)|\(path)"
    }

    private static func normalizedDomain(_ domain: String) -> String {
        var d = domain.lowercased()
        if d.hasPrefix(".") { d.removeFirst() }
        return d
    }

    /// 把该 scope 的仓 cookie 播进请求的 Cookie 头（加法；请求头里已有的
    /// 同名 cookie 优先，仓不盖它）。scope 为 nil/空、或仓里没有该 URL
    /// 适用的 cookie 时原样返回请求。
    func seed(into request: URLRequest, scope: String?) -> URLRequest {
        guard let scope, !scope.isEmpty, let url = request.url else { return request }
        lock.lock()
        let entries = cookiesByScope[scope] ?? [:]
        let order = lruOrderByScope[scope] ?? []
        let expired = expiredKeysByScope[scope] ?? []
        lock.unlock()
        guard !entries.isEmpty else { return request }
        // 请求头里已有的名（赢）：逐对拆出来，仓里同名的一律不补。
        var existingNames = Set<String>()
        var headerPairs: [(name: String, value: String)] = []
        if let cookieHeader = request.value(forHTTPHeaderField: "Cookie") {
            for pair in cookieHeader.split(separator: ";") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2 else { continue }
                let name = kv[0].trimmingCharacters(in: .whitespaces)
                let value = kv[1].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                existingNames.insert(name)
                headerPairs.append((name, value))
            }
        }
        var added: [(name: String, value: String)] = []
        var touchedKeys: [String] = []
        for key in order {
            guard let entry = entries[key] else { continue }
            let cookie = entry.cookie
            if existingNames.contains(cookie.name) { continue }
            if !DoHFallbackClient.cookieMatches(cookie: cookie, hostOnly: entry.hostOnly, url: url) { continue }
            if Self.isExpired(name: cookie.name, domain: cookie.domain, hostOnly: entry.hostOnly, path: cookie.path, expired: expired) { continue }
            added.append((cookie.name, cookie.value))
            existingNames.insert(cookie.name)
            touchedKeys.append(key)
        }
        guard !added.isEmpty else { return request }
        // LRU：被播种即被使用，移到最近端（锁外批量做，一次锁）。
        touch(scope: scope, keys: touchedKeys)
        var out = request
        let pairs = headerPairs + added
        out.setValue(pairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        return out
    }

    /// 记一条已解析的 Set-Cookie（perform() 的循环里已解析好、hostOnly 已算好）。
    /// 新鲜 → 写入/覆盖 + 撤销同身份的过期键；过期 → 从仓里删 + 记过期键。
    /// scope 为 nil/空时不记（调用方没传 scope，如探针）。
    func note(cookie: HTTPCookie, hostOnly: Bool, scope: String?) {
        guard let scope, !scope.isEmpty else { return }
        let key = Self.identityKey(name: cookie.name, domain: cookie.domain, hostOnly: hostOnly, path: cookie.path)
        let expiredKey = ExpiredKey(name: cookie.name, domain: Self.normalizedDomain(cookie.domain), hostOnly: hostOnly, path: cookie.path)
        lock.lock()
        defer { lock.unlock() }
        if let exp = cookie.expiresDate, exp <= Date() {
            cookiesByScope[scope]?.removeValue(forKey: key)
            lruOrderByScope[scope]?.removeAll { $0 == key }
            expiredKeysByScope[scope, default: []].insert(expiredKey)
            return
        }
        cookiesByScope[scope, default: [:]][key] = StoredCookie(cookie: cookie, hostOnly: hostOnly)
        expiredKeysByScope[scope]?.remove(expiredKey)
        // LRU：移到最近端；超上限淘汰最旧的。
        var order = lruOrderByScope[scope, default: []]
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > Self.maxCookiesPerScope, let oldest = order.first {
            order.removeFirst()
            cookiesByScope[scope]?.removeValue(forKey: oldest)
#if DEBUG
            print("[ModuleCookieStore] LRU 淘汰 scope=\(scope) 的一条 cookie（上限 \(Self.maxCookiesPerScope)）")
#endif
        }
        lruOrderByScope[scope] = order
    }

    /// 该 scope 存了几条（诊断用）。
    func count(scope: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cookiesByScope[scope]?.count ?? 0
    }

    /// 该 URL 适用的仓 cookie 名（诊断用，只给名、不给值）。
    func cookieNames(for url: URL, scope: String) -> [String] {
        lock.lock()
        let entries = cookiesByScope[scope] ?? [:]
        let order = lruOrderByScope[scope] ?? []
        lock.unlock()
        return order.compactMap { entries[$0] }
            .filter { DoHFallbackClient.cookieMatches(cookie: $0.cookie, hostOnly: $0.hostOnly, url: url) }
            .map { $0.cookie.name }
    }

    /// 过期键是否删这条仓 cookie（与 DoHFallbackClient.expiredKeyAppliesToSeed
    /// 同款域逻辑：精确域相等，或过期键是 domain-scope 且该 cookie 的域在
    /// 其范围内；path 精确相等）。
    private static func isExpired(name: String, domain: String, hostOnly: Bool, path: String, expired: Set<ExpiredKey>) -> Bool {
        let domain = normalizedDomain(domain)
        for key in expired where key.name == name && key.path == path {
            if domain == key.domain { return true }
            if !key.hostOnly && domain.hasSuffix("." + key.domain) { return true }
        }
        return false
    }

    private func touch(scope: String, keys: [String]) {
        guard !keys.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var order = lruOrderByScope[scope] else { return }
        for key in keys {
            order.removeAll { $0 == key }
            order.append(key)
        }
        lruOrderByScope[scope] = order
    }
}

import Foundation
import UIKit
import WebKit

// MARK: - WebView 取页通道（item 13，javhdporn 三家 AI 收敛设计）
//
// 问题：纯 URLSession 过不了 JS 挑战（Cloudflare / 自研 JS 墙）的站——
// 挑战要在真浏览器里跑，cookie/指纹/挑战状态都落在浏览器上下文里。
// 解法：每站一个单例持久化 WKWebView 通道，挑战过了以后所有请求都在
// 同一个浏览器上下文里跑；模块调 Widget.webFetch（见 WidgetHost）取页。
//
// 关键设计（2026-11-29 三家 AI 共识 + Claude 补的 7 条）：
//   ① 单例 + 持久化存储：每 host 一个 HostChannel，WKWebsiteDataStore.default()
//      （绝不用 nonPersistent——2026-11-28 研究结论；item 17 已把播放 WebView
//      也显式钉成 .default()）；WebView 挂在 keyWindow 层级里（1×1，不抢焦点）。
//   ② 固定 UA：customUserAgent = NetConstants.iPhoneUserAgent（与暖机/播放一致），
//      通道里所有请求同 UA——原生快路径也用同一 UA（Claude 补 ①：
//      cf_clearance + 同 IP 同 UA 进 URLSession 是可选快路径，先验过再上）。
//   ③ 挑战判定认响应头：WordPressHTTP.isChallenge（cf-mitigated: challenge，
//      或 403/503 + HTML + cf-ray/server），不嗅探 "Just a moment" 文本。
//   ④ 提前刷新：cf_clearance 约 80% 寿命时主动刷新——复用 item 17 的
//      CloudflareWarmup.hasFreshClearance（24 分钟 ≈ 30 分钟的 80%）。
//   ⑤ 内容进程被杀：webViewWebContentProcessDidTerminate → 重建 WebView、
//      generation +1、未完成的导航失败；幂等 GET 自动重放一次。
//   ⑥ 跨子域/CDN 的 in-page fetch 会被 CORS 拦：同源走页内 fetch，
//      跨源走 navigate-and-read 兜底（整页导航后读 DOM，读完再导航回首页
//      恢复同源上下文）；非 GET 跨源不支持（导航只能 GET）。
//   ⑦ 并发压到 2 + 抖动：每 host 最多 2 个在途取页，起步 0–300ms 随机抖动；
//      同一 GET（同 URL+头）single-flight 合并成一次。
//   ⑧ 恢复失败进 unavailable + 冷却熔断：通道级失败（WebView 重建失败、
//      进程被杀后重放仍失败）后 60 秒内直接报 unavailable，不再烧请求；
//      HTTP 状态（404/403/503 等）是正常结果，不触发熔断。
//
// 不做默认通道：只给过不了 JS 挑战的站用（javhdporn 候选），模块主动调
// Widget.webFetch 才走这里；普通模块继续走 Widget.http（DoH/URLSession）。
// 8MB 上限：通道只取页面/JSON，不取媒体；超限报 tooLarge（不在内存里硬扛）。

/// WebView 取页的错误（报给模块的都是可理解的中文原因）。
enum WebFetchError: Error, LocalizedError {
    /// 通道在冷却中（恢复失败后的 60 秒熔断窗）。
    case unavailable(host: String, retryAfter: TimeInterval)
    /// 总超时（默认 30 秒）。
    case timeout
    /// 响应仍是挑战页（暖机/刷新没能解开，或挑战已过期）。
    case challengeFailed
    /// 响应体超过通道上限（8MB；页面/JSON 不该这么大）。
    case tooLarge
    /// 跨源非 GET：navigate-and-read 只能 GET，页内 fetch 又会被 CORS 拦。
    case corsBlocked(String)
    /// 底层错误（导航失败、JS 异常、网络失败等）。
    case underlying(Error)

    var errorDescription: String? {
        switch self {
        case .unavailable(let host, let retryAfter):
            return "取页通道暂不可用（\(host)，\(Int(ceil(retryAfter))) 秒后重试）"
        case .timeout:
            return "取页超时"
        case .challengeFailed:
            return "仍是验证页（挑战未通过）"
        case .tooLarge:
            return "响应体超过 8MB 上限"
        case .corsBlocked(let detail):
            return "跨源请求被拦截：\(detail)"
        case .underlying(let error):
            return error.localizedDescription
        }
    }
}

/// WebView 取页的结果（与 Widget.http.get 的返回形状对齐）。
struct WebFetchResult {
    /// HTTP 状态码（navigate-and-read 时为最后一次主框响应码）。
    var status: Int
    /// 响应体（页内 fetch 是 arrayBuffer 的原字节；导航读是整页 HTML 的 UTF-8）。
    var data: Data
    /// 响应头（键小写；navigate-and-read 时为最后一次主框响应头）。
    var headers: [String: String]
    /// 最终 URL（跟随重定向后）。
    var finalURL: String
}

// MARK: - 对外入口

/// WebView 取页通道管理器（@MainActor：所有 WebView 操作都在主线程）。
/// 每 host 一个 HostChannel，最多留 4 个（LRU 淘汰，淘汰时 teardown）。
@MainActor
final class WebViewFetchChannel {
    static let shared = WebViewFetchChannel()

    /// 同时活着的 host 通道上限（每个通道一个 WKWebView，吃内存，压到 4）。
    private static let maxChannels = 4

    private var channels: [String: HostChannel] = [:]
    /// LRU 顺序：越靠后越新。
    private var channelOrder: [String] = []

    private init() {}

    /// 经 WebView 取一页（模块调 Widget.webFetch 的后端）。
    /// - Parameters:
    ///   - url: 目标 URL（必须 http/https）。
    ///   - method: GET/POST 等（跨源时只支持 GET）。
    ///   - headers: 请求头（Cookie 不从这里进——通道自己的浏览器仓管 cookie）。
    ///   - body: POST 等的请求体（nil = 无体）。
    ///   - timeout: 总超时（默认 30 秒，含暖机、快路径、WebView 两路）。
    func fetch(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 30
    ) async throws -> WebFetchResult {
        guard let host = url.host?.lowercased(), !host.isEmpty,
              url.scheme == "https" || url.scheme == "http" else {
            throw URLError(.badURL)
        }
        return try await channel(for: host).fetch(
            url: url, method: method.uppercased(), headers: headers, body: body, timeout: timeout
        )
    }

    private func channel(for host: String) -> HostChannel {
        if let existing = channels[host] {
            channelOrder.removeAll { $0 == host }
            channelOrder.append(host)
            return existing
        }
        let channel = HostChannel(host: host)
        channels[host] = channel
        channelOrder.append(host)
        while channelOrder.count > Self.maxChannels {
            let oldest = channelOrder.removeFirst()
            channels[oldest]?.teardown()
            channels.removeValue(forKey: oldest)
        }
        return channel
    }
}

// MARK: - 单站通道

/// 一站的取页通道：一个持久化 WKWebView + generation 计数 + 并发门。
/// 注意：整个类只在 MainActor 上访问（WebView 只能主线程碰）。
@MainActor
private final class HostChannel {
    /// 通道响应体上限（页面/JSON 专用，8MB；超了报 tooLarge，不在内存里硬扛）。
    static let maxBodyBytes = 8 * 1024 * 1024
    /// 每 host 最多同时 2 个在途取页（Claude：并发压到 2–3）。
    static let maxConcurrentFetches = 2
    /// 起步抖动上限（0–300ms，避免多模块同时取页撞在一起）。
    static let maxStartJitterMs = 300
    /// 恢复失败后的冷却时长（60 秒熔断窗）。
    static let cooldownSeconds: TimeInterval = 60
    /// 暖机等待上限（挑战解开一般几秒；30 秒没解开就按原样取，失败再报）。
    static let warmupTimeoutSeconds: TimeInterval = 30
    /// 页内 fetch 分块取回的块大小（192KB 二进制 → 约 256KB base64/次）。
    static let fetchChunkBytes = 192 * 1024

    let host: String
    private var webView: WKWebView!
    private var delegate: ChannelDelegate!
    /// generation：内容进程被杀重建 WebView 时 +1；在途取页发现 generation
    /// 变了就知道自己的 WebView 已死，幂等 GET 自动重放一次。
    private var generation = 0
    /// single-flight：在途的同 GET（同 URL+方法+头+体）合并成一次。
    private var inFlight: [String: (id: UUID, task: Task<WebFetchResult, Error>)] = [:]
    /// 熔断截止时间（通道级失败后 60 秒内直接报 unavailable）。
    private var unavailableUntil: Date?
    /// 并发门：在途取页数 + 等候队列（见 acquireFetchSlot 的注释）。
    private var runningFetches = 0
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []
    /// 导航互斥锁：navigate-and-read 会改 WebView 的当前页，同一 host
    /// 一次只许一个导航（否则两个取页互相把对方的页顶掉）。
    private var navLocked = false
    private var navWaiters: [CheckedContinuation<Void, Never>] = []
    /// 待完成的导航（delegate 在 didFinish/didFail 里完成它；盒子装的是
    /// throwing continuation——withCheckedThrowingContinuation 的 cont
    /// 不能直接存成 Never 版，所以用 NavigationBox 转一手）。
    private var pendingNavigation: NavigationBox?
    /// 最近一次主框响应的状态码/响应头（delegate 在 decidePolicyFor 里记）。
    private var lastResponseStatus: Int?
    private var lastResponseHeaders: [String: String] = [:]
    /// 最近一次主框响应是不是挑战（delegate 记；取页前/后判定用）。
    private var lastResponseWasChallenge = false

    init(host: String) {
        self.host = host
        self.delegate = ChannelDelegate(channel: self)
        self.webView = makeWebView()
        attachToWindow()
    }

    // MARK: 入口

    func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval
    ) async throws -> WebFetchResult {
        // ⑧ 熔断：通道级失败后的冷却窗内直接报，不再烧请求。
        if let until = unavailableUntil, Date() < until {
            throw WebFetchError.unavailable(host: host, retryAfter: until.timeIntervalSinceNow)
        }
        // ⑦ single-flight：同一 GET 合并（POST/带体不合并——体不同结果可能不同）。
        let key = singleFlightKey(url: url, method: method, headers: headers, body: body)
        if method == "GET", let existing = inFlight[key] {
            return try await existing.task.value
        }
        let task = Task { [weak self] () async throws -> WebFetchResult in
            guard let self else { throw CancellationError() }
            return try await self.runFetch(url: url, method: method, headers: headers, body: body, timeout: timeout)
        }
        if method == "GET" {
            let id = UUID()
            inFlight[key] = (id: id, task: task)
            // 任务完成（无论成败）后摘掉登记——只摘自己这一条（id 对上才摘，
            // 防止后来的同 key 任务被前一个的清理误删）。
            Task { @MainActor [weak self] in
                _ = try? await task.value
                self?.removeInFlight(key: key, id: id)
            }
        }
        return try await task.value
    }

    private func removeInFlight(key: String, id: UUID) {
        if inFlight[key]?.id == id { inFlight.removeValue(forKey: key) }
    }

    /// 实际取页：抖动 → 并发门 → 带总超时取一次 → 进程被杀且是 GET 则重放一次。
    private func runFetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval
    ) async throws -> WebFetchResult {
        // ⑦ 抖动：起步 0–300ms 随机，避免多取页同时撞上。
        try await Task.sleep(nanoseconds: UInt64.random(in: 0...UInt64(Self.maxStartJitterMs)) * 1_000_000)
        try Task.checkCancellation()
        // 每次取页前重挂一次窗口：init 时若还没有 keyWindow（后台建通道），
        // WebView 会一直没挂上，JS/挑战会被节流；attachToWindow 有 superview
        // 守卫，已挂上时是空操作。
        attachToWindow()
        await acquireFetchSlot()
        // acquire 成功必有一次 release：defer 在 checkCancellation 之前装好，
        // 取消进来时 defer 也会跑，不漏 slot。
        defer { releaseFetchSlot() }
        try Task.checkCancellation()
        let gen = generation
        do {
            return try await withTimeout(seconds: timeout) {
                try await self.fetchOnce(url: url, method: method, headers: headers, body: body)
            }
        } catch {
            // ⑤ 进程被杀：generation 变了，且是幂等 GET → 自动重放一次。
            //     非 GET 不重放（可能已产生副作用，模块自己决定重试）。
            if generation != gen, method == "GET" {
                do {
                    return try await withTimeout(seconds: timeout) {
                        try await self.fetchOnce(url: url, method: method, headers: headers, body: body)
                    }
                } catch {
                    // ⑧ 重放仍失败 → 通道级失败，60 秒熔断。
                    markUnavailable()
                    throw error
                }
            }
            throw error
        }
    }

    /// 取一次：先保 clearance → 原生快路径（验过才用）→ WebView 路。
    private func fetchOnce(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?
    ) async throws -> WebFetchResult {
        // ④ 先保 clearance（新鲜的直接过；过期/没有就暖机——复用 item 17 的逻辑）。
        await ensureClearanceIfNeeded()
        // ② 可选快路径：GET + 有新鲜 clearance → 原生取一次；验过（不是挑战）
        //     才用，任何失败/挑战都静默落到 WebView 路，不抛错。
        if method == "GET", body == nil {
            if let fast = try? await tryNativeFastPath(url: url, headers: headers) {
                return fast
            }
        }
        // ⑥ 同源走页内 fetch；跨源走 navigate-and-read 兜底。
        if isSameOrigin(url) {
            return try await fetchInPage(url: url, method: method, headers: headers, body: body)
        } else {
            guard method == "GET" else {
                throw WebFetchError.corsBlocked("跨源 \(method) 不支持（导航只能 GET，页内 fetch 会被 CORS 拦）")
            }
            return try await fetchByNavigation(url: url)
        }
    }

    // MARK: clearance（复用 item 17）

    /// 保 clearance：新鲜的直接过；否则暖机。
    /// 暖机分两条：预热名单内的站走 CloudflareWarmup（单独暖机视图 + 同步），
    /// 名单外的站通道自己暖（首页导航 + 标题/clearance 轮询）。
    private func ensureClearanceIfNeeded() async {
        if await CloudflareWarmup.shared.hasFreshClearance(for: host, in: webView) { return }
        if CloudflareWarmup.needsWarmup(host: host) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                CloudflareWarmup.shared.ensureClearance(
                    for: host, webView: webView, container: webView.window
                ) { cont.resume() }
            }
            return
        }
        await warmSelf()
    }

    /// 通道自己暖：导航到首页，轮询 30 秒等挑战解开（标题不再是挑战页 且
    /// cf_clearance 已落仓）。超时也不报错——后面的取页按原样跑，失败再报
    /// challengeFailed（暖机是优化，不是正确性关口）。
    private func warmSelf() async {
        guard let home = homeURL() else { return }
        try? await navigate(to: home, timeout: Self.warmupTimeoutSeconds)
        let deadline = Date().addingTimeInterval(Self.warmupTimeoutSeconds)
        while Date() < deadline {
            let hasClearance = await CloudflareWarmup.shared.hasValidClearance(for: host, in: webView)
            let title: String = (try? await evaluateJS("document.title") as? String) ?? ""
            let titleIsChallenge = title.contains("Just a moment")
                || title.contains("Attention Required")
            if hasClearance && !titleIsChallenge {
                CloudflareWarmup.noteClearanceObserved(for: host)
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
        }
    }

    // MARK: 原生快路径（Claude 补 ①：先验过再上）

    /// 原生快路径：cf_clearance + 同 UA 进 URLSession 取一次。
    /// 只有同时满足才返回结果：2xx/3xx/404 等正常状态、不是挑战页；
    /// 任何异常（网络错、挑战头、挑战 HTML）都返回 nil，走 WebView 路。
    private func tryNativeFastPath(url: URL, headers: [String: String]) async throws -> WebFetchResult? {
        // 没新鲜 clearance 不走快路径（裸 URLSession 撞挑战只会烧一次挑战计数）。
        guard await CloudflareWarmup.shared.hasFreshClearance(for: host, in: webView) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(NetConstants.iPhoneUserAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // cookie：从通道 WebView 的默认仓里取当前 host 的 cf_clearance 等，
        // 只带当前 host 的（不跨 host 串 cookie；Secure 的只走 https）。
        let cookies = await cookiesForHost(host, scheme: url.scheme)
        let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await DiagnosticHTTPClient.shared.data(
            for: request, source: "webfetch-fast", timeout: 10, tier: .moduleText
        )
        // 验：挑战头直接拒；HTML 体含挑战标记也拒（挑战页可能是 200）。
        if WordPressHTTP.isChallenge(response: response) { return nil }
        if data.count > Self.maxBodyBytes { return nil }
        let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
        if contentType.lowercased().contains("text/html"),
           looksLikeChallengeHTML(data) {
            return nil
        }
        let httpResponse = response as? HTTPURLResponse
        return WebFetchResult(
            status: httpResponse?.statusCode ?? 200,
            data: data,
            headers: httpResponse?.lowercasedHeaders ?? [:],
            finalURL: response.url?.absoluteString ?? url.absoluteString
        )
    }

    // MARK: 页内 fetch（同源）

    /// 同源页内 fetch：JS fetch + arrayBuffer，超 8MB 先拒，分块 base64 取回。
    private func fetchInPage(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?
    ) async throws -> WebFetchResult {
        let urlJSON = jsonString(url.absoluteString)
        let methodJSON = jsonString(method)
        let headersJSON = jsonString(headers)
        let bodyB64 = body.map { $0.base64EncodedString() } ?? ""
        // body 是 base64 字符串，JS 里 atob 解回字节（fetch 的 body 要 Uint8Array）。
        let js = """
        (async function(){
          var init = { method: \(methodJSON), headers: \(headersJSON), credentials: 'include' };
          if (\(bodyB64.isEmpty ? "false" : "true")) {
            init.body = Uint8Array.from(atob("\(bodyB64)"), function(c){ return c.charCodeAt(0); });
          }
          var r = await fetch(\(urlJSON), init);
          var buf = await r.arrayBuffer();
          window.__xspFetchBuf = buf;
          var hdrs = {};
          r.headers.forEach(function(v, k){ hdrs[k] = v; });
          return JSON.stringify({ status: r.status, url: r.url, headers: hdrs, bytes: buf.byteLength });
        })()
        """
        let meta = try await evaluateJSON(js)
        guard let status = meta["status"] as? Int,
              let bytes = meta["bytes"] as? Int else {
            throw WebFetchError.underlying(NSError(
                domain: "WebViewFetchChannel", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "页内取页未返回结果"]
            ))
        }
        guard bytes <= Self.maxBodyBytes else { throw WebFetchError.tooLarge }
        // 挑战判定：响应头 cf-mitigated 含 challenge → 挑战页。
        let respHeaders = (meta["headers"] as? [String: Any] ?? [:])
            .compactMapValues { $0 as? String }
        if respHeaders["cf-mitigated"]?.lowercased().contains("challenge") == true {
            throw WebFetchError.challengeFailed
        }
        // 分块取回（每块 192KB 二进制 → base64）。
        var data = Data()
        data.reserveCapacity(bytes)
        let chunkCount = (bytes + Self.fetchChunkBytes - 1) / Self.fetchChunkBytes
        for i in 0..<chunkCount {
            let chunkJS = """
            (function(){
              var buf = window.__xspFetchBuf;
              if (!buf) return '';
              var n = \(Self.fetchChunkBytes);
              var bytes = new Uint8Array(buf, \(i) * n, Math.min(n, buf.byteLength - \(i) * n));
              var s = '';
              for (var j = 0; j < bytes.length; j += 8192) {
                s += String.fromCharCode.apply(null, bytes.subarray(j, Math.min(j + 8192, bytes.length)));
              }
              return btoa(s);
            })()
            """
            guard let b64 = try await evaluateJS(chunkJS) as? String,
                  let chunk = Data(base64Encoded: b64) else {
                throw WebFetchError.underlying(NSError(
                    domain: "WebViewFetchChannel", code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "分块取回失败（第 \(i + 1)/\(chunkCount) 块）"]
                ))
            }
            data.append(chunk)
            // 挑战 HTML 嗅探（挑战页可能是 200 且没给 cf-mitigated 头时才走到
            // 这里；首块已含前 16KB，够嗅探了，不用等整包拉完）。
            if i == 0, isHTMLResponse(headers: respHeaders), looksLikeChallengeHTML(data) {
                throw WebFetchError.challengeFailed
            }
        }
        let finalURL = (meta["url"] as? String) ?? url.absoluteString
        return WebFetchResult(
            status: status, data: data,
            headers: respHeaders.mapKeys { $0.lowercased() },
            finalURL: finalURL
        )
    }

    // MARK: navigate-and-read（跨源兜底）

    /// 跨源兜底：整页导航到目标 URL，读整页 HTML，读完导航回首页恢复
    /// 同源上下文（下一次页内 fetch 才能继续同源）。
    private func fetchByNavigation(url: URL) async throws -> WebFetchResult {
        try await navigate(to: url, timeout: 30)
        // 挑战判定：主框响应头 + 标题双认（头优先，标题兜底）。
        if lastResponseWasChallenge {
            try? await navigateHomeBestEffort()
            throw WebFetchError.challengeFailed
        }
        let title: String = (try? await evaluateJS("document.title") as? String) ?? ""
        if title.contains("Just a moment") || title.contains("Attention Required") {
            try? await navigateHomeBestEffort()
            throw WebFetchError.challengeFailed
        }
        guard let html = try await evaluateJS("document.documentElement.outerHTML") as? String else {
            try? await navigateHomeBestEffort()
            throw WebFetchError.underlying(NSError(
                domain: "WebViewFetchChannel", code: -4,
                userInfo: [NSLocalizedDescriptionKey: "读页失败"]
            ))
        }
        let data = Data(html.utf8)
        guard data.count <= Self.maxBodyBytes else {
            try? await navigateHomeBestEffort()
            throw WebFetchError.tooLarge
        }
        let status = lastResponseStatus ?? 200
        let headers = lastResponseHeaders
        // 读完导航回首页（恢复同源上下文；失败也不报错——下次取页前
        // ensureClearance/同源判定会自己处理）。
        try? await navigateHomeBestEffort()
        return WebFetchResult(
            status: status, data: data,
            headers: headers.mapKeys { $0.lowercased() },
            finalURL: url.absoluteString
        )
    }

    /// 导航回首页（best-effort：失败就忽略，不让它污染本次结果）。
    private func navigateHomeBestEffort() async throws {
        guard let home = homeURL() else { return }
        try await navigate(to: home, timeout: 15)
    }

    // MARK: 导航（delegate 完成 continuation）

    /// 导航到 URL，等 didFinish/didFail（或超时）。失败直接抛
    /// WebFetchError.underlying（调用方不用再判 outcome）。
    /// 一次只许一个导航（nav 互斥锁）；超时/取消时停掉这次加载并摘掉
    /// 待完成的 continuation（锁的持有者一定会回来——delegate 回调或
    /// 超时取消都会让 navigate 返回，defer 一定会放锁；所以
    /// handleProcessTerminated 里绝不碰锁）。
    private func navigate(to url: URL, timeout: TimeInterval) async throws {
        await lockNavigation()
        defer { unlockNavigation() }
        try Task.checkCancellation()
        let outcome = try await withTimeout(seconds: timeout) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NavigationOutcome, Error>) in
                    self.pendingNavigation = NavigationBox(cont)
                    self.webView.load(URLRequest(url: url))
                }
            } onCancel: {
                Task { @MainActor in
                    // 超时/取消：停掉这次加载，摘掉待完成的盒子（delegate
                    // 之后再回调 didFail 时 pendingNavigation 已是 nil，
                    // completeNavigation 是 no-op，不会误完成别人的导航）。
                    self.webView.stopLoading()
                    self.pendingNavigation = nil
                }
            }
        }
        guard case .finished = outcome else {
            if case .failed(let error) = outcome {
                throw WebFetchError.underlying(error)
            }
            throw WebFetchError.underlying(NSError(
                domain: "WebViewFetchChannel", code: -3,
                userInfo: [NSLocalizedDescriptionKey: "导航失败"]
            ))
        }
    }

    // MARK: 并发门 / 导航锁

    /// 取页并发门（max 2）。队首等候者由 release/pump 恢复；恢复后
    /// acquire 返回、defer 装好、checkCancellation 再抛——slot 不漏。
    /// 关键不变量：队列非空时 running 一定 == max（pump 在 release 里
    /// 同步跑，没有“有空位却没人被恢复”的窗口）；running < max 时新来
    /// 的取页直接拿 slot，不进队——所以已取消的队首永远不会卡住后来者。
    private func acquireFetchSlot() async {
        if runningFetches < Self.maxConcurrentFetches {
            runningFetches += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            fetchWaiters.append(cont)
        }
    }

    private func releaseFetchSlot() {
        runningFetches = max(0, runningFetches - 1)
        pumpFetchQueue()
    }

    private func pumpFetchQueue() {
        while runningFetches < Self.maxConcurrentFetches, !fetchWaiters.isEmpty {
            runningFetches += 1
            fetchWaiters.removeFirst().resume()
        }
    }

    /// 导航互斥锁（一次一个导航；锁让渡给队首，队首醒来后 defer 解锁）。
    private func lockNavigation() async {
        if !navLocked {
            navLocked = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            navWaiters.append(cont)
        }
    }

    private func unlockNavigation() {
        if let waiter = navWaiters.first {
            navWaiters.removeFirst()
            waiter.resume() // 锁让渡给它，navLocked 保持 true
        } else {
            navLocked = false
        }
    }

    // MARK: WebView 生命周期

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        // ① 持久化默认数据仓（绝不用 nonPersistent——研究结论；item 17 同款）。
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        // ② 固定 UA（与暖机/播放/原生快路径同一 UA）。
        webView.customUserAgent = NetConstants.iPhoneUserAgent
        webView.navigationDelegate = delegate
        return webView
    }

    /// 挂在 keyWindow 层级里（1×1，不可见但不脱离窗口——脱离窗口会
    /// 节流 JS/挑战。研究结论 + Claude 补 ⑤）。
    private func attachToWindow() {
        guard webView.superview == nil else { return }
        if let window = Self.keyWindow() {
            window.addSubview(webView)
        }
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
    }

    /// 内容进程被杀：重建 WebView、generation +1、未完成的导航失败、
    /// 挂在窗口里。在途取页会看到 generation 变了（GET 自动重放一次）。
    /// 注意：导航锁绝不在这里碰——持有它的 navigate 一定会回来（它在等
    /// 的 pendingNavigation 在这里被失败完成，它的 defer 会放锁）。
    func handleProcessTerminated() {
        generation += 1
        // 未完成的导航失败（delegate 的 didFail 不一定会再调）。
        if let pending = pendingNavigation {
            pendingNavigation = nil
            pending.cont.resume(returning: .failed(NSError(
                domain: WKErrorDomain, code: WKError.webContentProcessTerminated.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "内容进程被杀"]
            )))
        }
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        webView = makeWebView()
        attachToWindow()
        // 导航状态清零（新 WebView 没有上一次的响应）。
        lastResponseStatus = nil
        lastResponseHeaders = [:]
        lastResponseWasChallenge = false
    }

    /// 淘汰/销毁：从窗口摘掉，delegate 断开。
    func teardown() {
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        webView.stopLoading()
        inFlight.values.forEach { $0.task.cancel() }
        inFlight.removeAll()
    }

    /// 通道级失败 → 60 秒熔断。
    private func markUnavailable() {
        unavailableUntil = Date().addingTimeInterval(Self.cooldownSeconds)
    }

    // MARK: 小工具

    private func homeURL() -> URL? {
        URL(string: "https://\(host)/")
    }

    /// 同源判定（scheme + host + port 都一样才算同源；页内 fetch 只同源）。
    private func isSameOrigin(_ url: URL) -> Bool {
        guard let home = homeURL() else { return false }
        return url.scheme?.lowercased() == home.scheme?.lowercased()
            && url.host?.lowercased() == home.host?.lowercased()
            && (url.port ?? defaultPort(for: url.scheme)) == (home.port ?? defaultPort(for: home.scheme))
    }

    private func defaultPort(for scheme: String?) -> Int {
        scheme?.lowercased() == "http" ? 80 : 443
    }

    /// 从通道 WebView 的默认仓里取当前 host 的 cookie（getAllCookies 是
    /// 回调式，CloudflareWarmup:301 同款；按 domain/过期/Secure 过滤，
    /// 只带当前 host 的，不跨 host 串）。
    private func cookiesForHost(_ host: String, scheme: String?) async -> [HTTPCookie] {
        let all = await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        let lowerHost = host.lowercased()
        return all.filter { cookie in
            if let expires = cookie.expiresDate, expires <= Date() { return false }
            if cookie.isSecure && scheme?.lowercased() == "http" { return false }
            let domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                return lowerHost == bare || lowerHost.hasSuffix(domain)
            }
            return lowerHost == domain
        }
    }

    /// single-flight 的 key（GET 才用）：URL + 方法 + 头 + 体哈希。
    private func singleFlightKey(url: URL, method: String, headers: [String: String], body: Data?) -> String {
        var parts = [method, url.absoluteString]
        for key in headers.keys.sorted() {
            parts.append("\(key.lowercased())=\(headers[key] ?? "")")
        }
        if let body { parts.append("body=\(body.count):\(body.prefix(64).base64EncodedString())") }
        return parts.joined(separator: "|")
    }

    /// 总超时：工作任务 vs 睡眠任务竞速；超时抛 WebFetchError.timeout。
    private func withTimeout<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(seconds, 0.1) * 1_000_000_000))
                throw WebFetchError.timeout
            }
            guard let result = try await group.next() else { throw WebFetchError.timeout }
            group.cancelAll()
            return result
        }
    }

    /// evaluateJavaScript 的 async 包装（进程被杀时回调带 WKError）。
    private func evaluateJS(_ script: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any?, Error>) in
            webView.evaluateJavaScript(script) { result, error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume(returning: result) }
            }
        }
    }

    /// evaluateJavaScript + JSON 解析（页内 fetch 的元信息）。
    private func evaluateJSON(_ script: String) async throws -> [String: Any] {
        guard let text = try await evaluateJS(script) as? String,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let dict = json as? [String: Any] else {
            throw WebFetchError.underlying(NSError(
                domain: "WebViewFetchChannel", code: -5,
                userInfo: [NSLocalizedDescriptionKey: "页内取页结果解析失败"]
            ))
        }
        return dict
    }

    /// 把 Swift 值转成 JS 字面量（JSON 字符串；URL/方法/头都走这里拼进 JS，
    /// 不直接插值——URL 里有引号也不会破 JS 语法）。
    private func jsonString(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return text
    }

    /// HTML 体是否像挑战页（200 挑战页没给 cf-mitigated 头时的兜底嗅探）。
    private func looksLikeChallengeHTML(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let head = Data(data.prefix(16 * 1024))
        guard let text = String(data: head, encoding: .utf8) else { return false }
        return text.contains("Just a moment")
            || text.contains("Attention Required")
            || text.contains("challenge-platform")
            || text.contains("cf-turnstile")
    }

    private func isHTMLResponse(headers: [String: String]) -> Bool {
        (headers["content-type"] ?? "").lowercased().contains("text/html")
    }

    // MARK: delegate 回调入口（ChannelDelegate 调）

    /// 主框响应：记状态码/响应头/是不是挑战。
    func noteMainFrameResponse(status: Int?, headers: [String: String], isChallenge: Bool) {
        lastResponseStatus = status
        lastResponseHeaders = headers
        lastResponseWasChallenge = isChallenge
    }

    /// 导航完成（didFinish）。
    func completeNavigation(_ outcome: NavigationOutcome) {
        guard let box = pendingNavigation else { return }
        pendingNavigation = nil
        box.cont.resume(returning: outcome)
    }
}

/// 导航 continuation 的盒子（withCheckedThrowingContinuation 的 cont 是
/// CheckedContinuation<NavigationOutcome, Error>，不能直接存成 Never 版）。
private final class NavigationBox {
    let cont: CheckedContinuation<NavigationOutcome, Error>
    init(_ cont: CheckedContinuation<NavigationOutcome, Error>) { self.cont = cont }
}

/// 导航结果（delegate 完成 continuation 时用）。
private enum NavigationOutcome {
    case finished
    case failed(Error)
}

/// 通道的 navigationDelegate（单独的 NSObject：HostChannel 是 @MainActor 类，
/// delegate 回调走它转交；Swift 5.0 模式下直接调通道方法，与 WebViewPlayer
/// 里 probe 的写法同款）。
private final class ChannelDelegate: NSObject, WKNavigationDelegate {
    private weak var channel: HostChannel?

    init(channel: HostChannel) {
        self.channel = channel
    }

    /// 主框响应：③ 挑战判定认 cf-mitigated 头（WordPressHTTP.isChallenge），
    /// 状态码/响应头记下来给 navigate-and-read 用。decisionHandler 先放行。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        defer { decisionHandler(.allow) }
        guard navigationResponse.isForMainFrame else { return }
        let response = navigationResponse.response
        let httpResponse = response as? HTTPURLResponse
        let headers = httpResponse?.lowercasedHeaders ?? [:]
        channel?.noteMainFrameResponse(
            status: httpResponse?.statusCode,
            headers: headers,
            isChallenge: WordPressHTTP.isChallenge(response: response)
        )
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        channel?.completeNavigation(.finished)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        channel?.completeNavigation(.failed(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        channel?.completeNavigation(.failed(error))
    }

    /// ⑤ 内容进程被杀：重建 WebView + generation +1（通道里处理）。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        channel?.handleProcessTerminated()
    }
}

// MARK: - 小扩展

private extension Dictionary where Key == String, Value == String {
    func mapKeys(_ transform: (String) -> String) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(count)
        for (key, value) in self { out[transform(key)] = value }
        return out
    }
}

private extension HTTPURLResponse {
    /// 响应头（键全部小写；取页结果里统一小写键）。
    var lowercasedHeaders: [String: String] {
        var out: [String: String] = [:]
        for (key, value) in allHeaderFields {
            if let key = key as? String, let value = value as? String {
                out[key.lowercased()] = value
            }
        }
        return out
    }
}

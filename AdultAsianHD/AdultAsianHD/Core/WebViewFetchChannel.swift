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
/// 每 host 一个 HostChannel，同时最多留 2 个（LRU 淘汰，淘汰时 teardown；
/// v3：WebView 上下文一次性的、同时最多 1–2 个活着，不搞每 host 持久 WebView）。
@MainActor
final class WebViewFetchChannel {
    static let shared = WebViewFetchChannel()

    /// 同时活着的 host 通道上限（每个通道一个 WKWebView，吃内存，压到 2）。
    private static let maxChannels = 2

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
    ///   - skipNativeFastPath: true = 跳过原生快路径，只走 WebView 路
    ///     （C7：B canary 用——canary 的目的就是区分 N 与 B，快路径通了
    ///     会把“原生通了”当成“浏览器通了”）。
    func fetch(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 30,
        skipNativeFastPath: Bool = false
    ) async throws -> WebFetchResult {
        guard let host = url.host?.lowercased(), !host.isEmpty,
              url.scheme == "https" || url.scheme == "http" else {
            throw URLError(.badURL)
        }
        return try await channel(for: host).fetch(
            url: url, method: method.uppercased(), headers: headers, body: body, timeout: timeout,
            skipNativeFastPath: skipNativeFastPath
        )
    }

    /// 通关导航（CFSessionCoordinator 调）：该 host 的通道导航到 warmupURL
    /// 真实页面，等挑战解开（cf_clearance 落仓 + 标题不再是挑战页）。
    /// 约 interactiveAfter 秒未通就亮出交互式 WebView 让用户点 Turnstile
    /// （用户 2026-11-30 定了：就按 v3 这套，12 秒没通亮全屏可交互 WebView，
    /// 用户自己点一下过 Turnstile——这就是 Turnstile 的解法，别砍）；
    /// 总上限 timeout。返回是否通关。只在前台调（调用方保证）。
    func clearChallenge(warmupURL: URL, timeout: TimeInterval = 60, interactiveAfter: TimeInterval = 12) async -> Bool {
        guard let host = warmupURL.host?.lowercased(), !host.isEmpty,
              warmupURL.scheme == "https" || warmupURL.scheme == "http" else {
            return false
        }
        return await channel(for: host).clearChallenge(warmupURL: warmupURL, timeout: timeout, interactiveAfter: interactiveAfter)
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
            // 只驱逐 idle 通道：正在通关的通道不能拆（拆了通关就断了，
            // 还会把协调器的单飞任务挂在已拆的通道上）。没有 idle 的可驱逐时，
            // 宁可暂时多留一个通道，也不杀正在通关的（下次 channel(for:) 再驱逐）。
            guard let victim = channelOrder.first(where: { $0 != host && channels[$0]?.isClearing == false }) else { break }
            channelOrder.removeAll { $0 == victim }
            channels[victim]?.teardown()
            channels.removeValue(forKey: victim)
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
    /// single-flight 等候计数（F8）：同 key 有几个调用方在等共享任务；
    /// 最后一个等候者取消时才取消共享任务（还有人在等就继续跑）。
    private var inFlightWaiters: [String: Int] = [:]
    /// 熔断截止时间（通道级失败后 60 秒内直接报 unavailable）。
    private var unavailableUntil: Date?
    /// 通道已拆（F6）：teardown 后为 true，后续取页直接报 unavailable，
    /// 不再用已拆的 WebView；等候队列被 teardown 放行后也撞这道检查退出。
    private var isClosed = false
    /// 并发门：在途取页数 + 等候队列（见 acquireFetchSlot 的注释）。
    private var runningFetches = 0
    private var fetchWaiters: [FetchWaiter] = []
    /// 导航互斥锁：navigate-and-read 会改 WebView 的当前页，同一 host
    /// 一次只许一个导航（否则两个取页互相把对方的页顶掉）。
    private var navLocked = false
    private var navWaiters: [NavWaiter] = []
    /// 待完成的导航（delegate 在 didFinish/didFail 里完成它；盒子装的是
    /// throwing continuation——withCheckedThrowingContinuation 的 cont
    /// 不能直接存成 Never 版，所以用 NavigationBox 转一手）。
    private var pendingNavigation: NavigationBox?
    /// 待完成导航对应的 WKNavigation（F4：webView.load 的返回值；delegate
    /// 回调带的对象与它不是同一只时，是超时后迟到的旧回调，直接丢弃）。
    private var pendingNavigationID: WKNavigation?
    /// 最近一次主框响应的状态码/响应头（delegate 在 decidePolicyFor 里记）。
    private var lastResponseStatus: Int?
    private var lastResponseHeaders: [String: String] = [:]
    /// 最近一次主框响应的最终 URL（F16：跟随重定向后；navigate-and-read
    /// 的 finalURL 取它，不取请求的 URL）。
    private var lastResponseURL: String?
    /// 最近一次主框响应是不是挑战（delegate 记；取页前/后判定用）。
    private var lastResponseWasChallenge = false
    /// 交互式验证的 overlay（通关导航约 12 秒未通时亮出，让用户点 Turnstile；
    /// nil = 没在交互验证）。WebView 亮出时全屏放进它，收起时恢复 1×1。
    private var challengeOverlay: UIView?
    /// 用户在交互式验证里点了“关闭”（本次通关算失败，轮询直接返回 false）。
    private var challengeDismissed = false
    /// 正在通关导航（clearChallenge 进行中）：LRU 驱逐跳过这种通道，
    /// 别把进行中的通关拆了（见 WebViewFetchChannel.channel(for:)）。
    private(set) var isClearing = false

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
        timeout: TimeInterval,
        skipNativeFastPath: Bool = false
    ) async throws -> WebFetchResult {
        // ⑧ 熔断：通道级失败后的冷却窗内直接报，不再烧请求。
        if let until = unavailableUntil, Date() < until {
            throw WebFetchError.unavailable(host: host, retryAfter: until.timeIntervalSinceNow)
        }
        // F6：通道已拆（LRU 淘汰/teardown 后）直接报，不再用已拆的 WebView。
        if isClosed {
            throw WebFetchError.unavailable(host: host, retryAfter: 0)
        }
        // ⑦ single-flight：同一 GET 合并（POST/带体不合并——体不同结果可能不同）。
        // skipNativeFastPath 也进 key（C7）：canary（跳快路径）不能和普通取页
        // 合并成一个任务，否则 canary 拿到的可能是快路径的结果。
        let key = singleFlightKey(url: url, method: method, headers: headers, body: body, skipNativeFastPath: skipNativeFastPath)
        if method == "GET", let existing = inFlight[key] {
            // F8：后来者只记一个等候数，不另起任务；取消时按等候数决定
            // 是否取消共享任务（见 awaitSingleFlight）。
            inFlightWaiters[key, default: 0] += 1
            return try await awaitSingleFlight(key: key, task: existing.task)
        }
        let task = Task { [weak self] () async throws -> WebFetchResult in
            guard let self else { throw CancellationError() }
            return try await self.runFetch(url: url, method: method, headers: headers, body: body, timeout: timeout, skipNativeFastPath: skipNativeFastPath)
        }
        if method == "GET" {
            let id = UUID()
            inFlight[key] = (id: id, task: task)
            inFlightWaiters[key] = 1
            // 任务完成（无论成败）后摘掉登记——只摘自己这一条（id 对上才摘，
            // 防止后来的同 key 任务被前一个的清理误删）。
            Task { @MainActor [weak self] in
                _ = try? await task.value
                self?.removeInFlight(key: key, id: id)
            }
            return try await awaitSingleFlight(key: key, task: task)
        }
        return try await task.value
    }

    private func removeInFlight(key: String, id: UUID) {
        if inFlight[key]?.id == id {
            inFlight.removeValue(forKey: key)
            inFlightWaiters.removeValue(forKey: key)
        }
    }

    /// 等一个 single-flight 共享任务（F8）：调用方取消时只减等候计数，
    /// 最后一个等候者离开才取消共享任务（还有人在等就继续跑，不烧第二次）。
    /// 共享任务完成后，已取消的等候者仍会收到结果——await 返回后补一次
    /// checkCancellation，让它按取消退出而不是拿着结果继续走。
    private func awaitSingleFlight(key: String, task: Task<WebFetchResult, Error>) async throws -> WebFetchResult {
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor in
                self.singleFlightWaiterCancelled(key: key)
            }
        }
        try Task.checkCancellation()
        return result
    }

    /// single-flight 等候者取消：计数减一；归零时共享任务没人要了，取消它
    ///（它内部的 runFetch/withTimeout 会响应取消；清理 Task 随后摘登记）。
    private func singleFlightWaiterCancelled(key: String) {
        guard let count = inFlightWaiters[key] else { return }
        if count <= 1 {
            inFlightWaiters.removeValue(forKey: key)
            inFlight[key]?.task.cancel()
        } else {
            inFlightWaiters[key] = count - 1
        }
    }

    /// 实际取页：抖动 → 并发门 → 带总超时取一次 → 进程被杀且是 GET 则重放一次。
    private func runFetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        skipNativeFastPath: Bool = false
    ) async throws -> WebFetchResult {
        // ⑦ 抖动：起步 0–300ms 随机，避免多取页同时撞上。
        try await Task.sleep(nanoseconds: UInt64.random(in: 0...UInt64(Self.maxStartJitterMs)) * 1_000_000)
        try Task.checkCancellation()
        // 每次取页前重挂一次窗口：init 时若还没有 keyWindow（后台建通道），
        // WebView 会一直没挂上，JS/挑战会被节流；attachToWindow 有 superview
        // 守卫，已挂上时是空操作。
        attachToWindow()
        try await acquireFetchSlot()
        // acquire 成功必有一次 release：defer 在 checkCancellation 之前装好，
        // 取消进来时 defer 也会跑，不漏 slot。
        defer { releaseFetchSlot() }
        try Task.checkCancellation()
        // F6：teardown 放行等候者后走到这里——通道已拆，直接退出，不用 WebView。
        guard !isClosed else { throw CancellationError() }
        let gen = generation
        do {
            return try await withTimeout(seconds: timeout) {
                try await self.fetchOnce(url: url, method: method, headers: headers, body: body, timeout: timeout, skipNativeFastPath: skipNativeFastPath)
            }
        } catch {
            // ⑤ 进程被杀：generation 变了，且是幂等 GET → 自动重放一次。
            //     非 GET 不重放（可能已产生副作用，模块自己决定重试）。
            if generation != gen, method == "GET" {
                do {
                    return try await withTimeout(seconds: timeout) {
                        try await self.fetchOnce(url: url, method: method, headers: headers, body: body, timeout: timeout, skipNativeFastPath: skipNativeFastPath)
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
    /// timeout 一路传给页内 fetch（F5：页内 AbortController 的时限）。
    /// `skipNativeFastPath` 为 true 时跳过原生快路径，只走 WebView 路（C7）。
    private func fetchOnce(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        skipNativeFastPath: Bool = false
    ) async throws -> WebFetchResult {
        // ④ 先保 clearance（新鲜的直接过；过期/没有就暖机——复用 item 17 的逻辑）。
        await ensureClearanceIfNeeded()
        // ② 可选快路径：GET + 有新鲜 clearance → 原生取一次；验过（不是挑战）
        //     才用，任何失败/挑战都静默落到 WebView 路，不抛错。
        //     canary 不走这条（C7：快路径是原生，快路径通了不能证明浏览器通）。
        if method == "GET", body == nil, !skipNativeFastPath {
            if let fast = try? await tryNativeFastPath(url: url, headers: headers) {
                return fast
            }
        }
        // ⑥ 同源走页内 fetch；跨源走 navigate-and-read 兜底。
        if isSameOrigin(url) {
            return try await fetchInPage(url: url, method: method, headers: headers, body: body, timeout: timeout)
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

    /// 通关导航（CFSessionCoordinator 调，v3）：导航到 warmupURL 真实页面，
    /// 轮询 clearance + 非挑战标题。约 interactiveAfter 秒未通就亮出交互式
    /// WebView（overlay + 关闭按钮）让用户点 Turnstile；用户点关闭、
    /// 任务取消或总上限 timeout 到 → 返回 false。通关返回 true。
    /// 暖机/通关失败不抛错（返回 false，让协调器按失败处理，不在这里循环）。
    /// 超时账从进函数就开始算（导航与轮询并行、共用一个绝对 deadline，
    /// 60 秒上限就是 60 秒）；overlay 在 interactiveAfter 准时亮，
    /// 不等导航 didFinish（2026-12-30，见函数内并行导航注释）。
    /// 成功判定是语言无关的：仓里有有效 cf_clearance，且挑战 DOM 标记消失
    /// （#challenge-form / _cf_chl_opt / _cf_chl_ctx）；只认英文标题会漏
    /// 本地化挑战页（zh-Hant 等），只认“有未过期 cookie”会把 stale cookie
    /// 当通关。`Attention Required` 是封禁页标题，不是挑战——见到了直接
    /// 判失败，别烧满 60 秒。
    /// 注意：没要求“cf_clearance 值必须变了”——值没变也可能是真通关
    /// （原生 UA 和 WebView UA 不同时，旧 cookie 对 WebView 仍有效，
    /// 页能正常打开；硬要求值变会把这种真通关判成失败）。
    func clearChallenge(warmupURL: URL, timeout: TimeInterval, interactiveAfter: TimeInterval) async -> Bool {
        if isClosed { return false }
        // 与 runFetch 同款：通关前重挂窗口。通道若在无 keyWindow 时建成，
        // WebView 一直没挂上，挑战 JS 会被节流，12 秒交互层亮出前全是白等；
        // attachToWindow 有 superview 守卫，已挂上时是空操作。
        attachToWindow()
        isClearing = true
        defer { isClearing = false }
        challengeDismissed = false
        // 超时账从这里开始算（导航 + 轮询共用一个绝对 deadline）。
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let interactiveDeadline = start.addingTimeInterval(interactiveAfter)
        // 导航与轮询并行（2026-12-30 交互窗口修复）：旧写法先 await
        // navigate 等 didFinish（上限 30 秒）才开始轮询——挑战页长轮询
        // 不 didFinish、或通关后 JS 跳转换了 WKNavigation（didFinish
        // 被 F4 的 ID 比对丢弃）时，overlay 要等满 30 秒才亮，用户
        // 点击窗口被导航等待吃掉。现在导航跑在独立任务里，轮询立刻
        // 开始，overlay 在 interactiveAfter（约 12 秒）准时亮。
        // 导航任务拿满剩余时间（不再单独 cap 30 秒）：它全程持有导航
        // 锁，别的导航不能在通关中途把 WebView 的页顶掉；轮询结束
        // （通关/关闭/取消/到 deadline）时统一取消它并等它收尾放锁。
        // 防误判通关：轮询在导航完成前看到的可能是导航前的旧页面
        // （旧页无挑战标记 + 仓里有未过期 clearance = 假通关），也
        // 可能是同通道另一个并发导航刚换上的页。导航前给当前页注入
        // 一次性 token，轮询脚本回报 token 还在不在 + 页面
        // performance.timeOrigin：token 不在、href 是目标 host（或其
        // 子/父域，www↔apex 跳转）、且 timeOrigin 不早于本次 load
        // 开始时刻（250ms 容差给时间戳粒度）= 本次导航的新页 DOM，
        // 才认 clearance + 无挑战标记。token 注入失败时只认导航完成
        // 后的判定（旧行为），overlay 时机不受影响。
        let pageToken = UUID().uuidString
        let tokenArmed = (try? await evaluateJS(
            "window.__xspClearToken = \(jsonString(pageToken)); true"
        )) != nil
        let navState = ClearChallengeNavState()
        let navTimeout = max(0, deadline.timeIntervalSinceNow)
        let navTask = Task { @MainActor [weak self] in
            guard let self else { navState.finished = true; return }
            _ = try? await self.navigate(to: warmupURL, timeout: navTimeout) {
                navState.loadStartedAt = Date()
            }
            navState.finished = true
        }
        var overlayShown = false
        var cleared = false
        defer {
            if overlayShown { hideChallengeOverlay() }
        }
        while Date() < deadline {
            // 通道被 LRU 淘汰（teardown）→ 轮询立刻停，别对着已拆的
            // WebView 继续 poll 到 deadline。
            if Task.isCancelled || challengeDismissed || isClosed { break }
            // C8：切到后台就停——12 秒等待里用户切后台时不能再弹 overlay，
            // 也不再对着后台的 WebView 轮询（defer 会收掉已亮的 overlay）。
            if UIApplication.shared.applicationState == .background { break }
            // 一次脚本拿全轮询要的页面状态（标题/标记/token/href）；
            // 脚本失败（DOM 还没建好/进程被杀）本轮不判任何结论，
            // 更不许把“查不到标记”当“没有标记”误判通关。
            if let page = await clearChallengePageState(token: pageToken) {
                let isNewPage = navState.finished
                    || (tokenArmed && !page.tokenPresent
                        && Self.hostMatches(page.href, channelHost: host)
                        && navState.loadStartedAt.map {
                            page.timeOriginMs >= $0.timeIntervalSince1970 * 1000 - 250
                        } == true)
                if isNewPage {
                    if page.isBlockPage { break }
                    let hasClearance = await CloudflareWarmup.shared.hasValidClearance(for: host, in: webView)
                    if hasClearance, !page.hasChallengeMarkers {
                        CloudflareWarmup.noteClearanceObserved(for: host)
                        cleared = true
                        break
                    }
                }
            }
            if !overlayShown, Date() >= interactiveDeadline {
                // 只有真正装上了 overlay 才置 true（keyWindow 为 nil 时
                // 没装上，下轮继续试，别一次失败就永远不再弹）。
                overlayShown = showChallengeOverlay()
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // 统一收尾：取消导航任务（stopLoading + 放导航锁）并等它真正
        // 结束再返回——不留还在跑的导航顶掉下一次取页的页面。
        // 通关后页面可能还在加载真实内容，停掉不影响已落仓的
        // clearance；重放/B 取页不靠这个页面。await 的是无结构任务，
        // 本任务已取消时它也会等导航任务收尾（取消已让它快速结算）。
        navTask.cancel()
        _ = await navTask.value
        return cleared
    }

    /// clearChallenge 轮询的页面状态（一次 evaluate 拿全）。
    private struct ClearChallengePageState {
        var tokenPresent: Bool
        var isBlockPage: Bool
        var hasChallengeMarkers: Bool
        var href: String
        /// performance.timeOrigin（epoch 毫秒）：这份 DOM 的创建时间，
        /// 与本次 load 开始时刻比，区分新页与并发导航换上的页。
        var timeOriginMs: Double
    }

    /// 读当前页状态；脚本失败/解析失败返回 nil（本轮不判结论）。
    /// 标记判定与旧 hasChallengeMarkers 同一套（语言无关：挑战表单、
    /// 挑战 JS 对象、英文挑战标题）；封禁标题与旧 isBlockPage 同款。
    private func clearChallengePageState(token: String) async -> ClearChallengePageState? {
        let script = """
        (function(){var t=document.title||'';return JSON.stringify({token:window.__xspClearToken===\(jsonString(token)),block:t.indexOf('Attention Required')!==-1,markers:(t.indexOf('Just a moment')!==-1||!!document.querySelector('#challenge-form')||typeof window._cf_chl_opt!=='undefined'||typeof window._cf_chl_ctx!=='undefined'),href:location.href,origin:performance.timeOrigin});})()
        """
        guard let raw = try? await evaluateJS(script) as? String,
              let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokenPresent = dict["token"] as? Bool,
              let isBlockPage = dict["block"] as? Bool,
              let markers = dict["markers"] as? Bool,
              let href = dict["href"] as? String,
              let origin = dict["origin"] as? Double else {
            return nil
        }
        return ClearChallengePageState(
            tokenPresent: tokenPresent,
            isBlockPage: isBlockPage,
            hasChallengeMarkers: markers,
            href: href,
            timeOriginMs: origin
        )
    }

    /// 当前 href 是不是目标 host 的页（同 host，或子域/父域——
    /// www↔apex 这类站内跳转不该把真通关挡在门外；无关 host 不认）。
    private static func hostMatches(_ href: String, channelHost: String) -> Bool {
        guard let hrefHost = URL(string: href)?.host?.lowercased(), !hrefHost.isEmpty else {
            return false
        }
        return hrefHost == channelHost
            || hrefHost.hasSuffix("." + channelHost)
            || channelHost.hasSuffix("." + hrefHost)
    }

    /// 亮出交互式验证：全屏 overlay（WebView 全屏放进它）+ 提示条 + 关闭按钮。
    /// 提示条不拦截手势（UILabel 默认不接收触摸）；关闭按钮点后本次通关算失败。
    /// 返回是否真的装上了 overlay（keyWindow 为 nil 时装不上，返回 false，
    /// 调用方下轮继续试——别一次失败就永远不再弹）。
    /// 后台不亮 overlay（C8：轮询里已查前台，这里再守一道——后台 keyWindow
    /// 可能为 nil，但时序上仍可能拿到窗口，别在后台弹全屏验证）。
    @discardableResult
    private func showChallengeOverlay() -> Bool {
        guard challengeOverlay == nil,
              UIApplication.shared.applicationState != .background,
              let window = Self.keyWindow() else { return false }
        let overlay = UIView(frame: window.bounds)
        overlay.backgroundColor = .systemBackground
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // WebView 全屏放进 overlay（原来 1×1，收起时恢复 1×1）。
        webView.removeFromSuperview()
        webView.frame = overlay.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addSubview(webView)
        // 提示条（WebViewPlayer 同款文案）。
        let hint = UILabel(frame: CGRect(x: 0, y: window.safeAreaInsets.top + 8, width: overlay.bounds.width, height: 28))
        hint.text = "正在验证，如出现勾选框请点击完成"
        hint.textAlignment = .center
        hint.font = .systemFont(ofSize: 13)
        hint.textColor = .secondaryLabel
        hint.autoresizingMask = [.flexibleWidth, .flexibleBottomMargin]
        overlay.addSubview(hint)
        // 关闭按钮（右上）。
        let closeButton = UIButton(type: .system)
        closeButton.setTitle("关闭", for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        closeButton.backgroundColor = .secondarySystemBackground
        closeButton.layer.cornerRadius = 8
        let buttonWidth: CGFloat = 64, buttonHeight: CGFloat = 32
        closeButton.frame = CGRect(
            x: overlay.bounds.width - buttonWidth - 12,
            y: window.safeAreaInsets.top + 44,
            width: buttonWidth, height: buttonHeight
        )
        closeButton.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
        closeButton.addAction(UIAction { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.challengeDismissed = true
                self?.hideChallengeOverlay()
            }
        }, for: .touchUpInside)
        overlay.addSubview(closeButton)
        window.addSubview(overlay)
        challengeOverlay = overlay
        return true
    }

    /// 收起交互式验证：overlay 摘掉，WebView 恢复 1×1 挂窗口（不脱离窗口，
    /// 挑战状态不断）。
    private func hideChallengeOverlay() {
        guard let overlay = challengeOverlay else { return }
        challengeOverlay = nil
        overlay.removeFromSuperview()
        webView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        webView.autoresizingMask = []
        attachToWindow()
    }

    /// WebView 重挂：交互式验证进行中时挂回 overlay 里，否则 1×1 挂窗口。
    /// 内容进程被杀重建 WebView 时调（handleProcessTerminated）。
    private func reattachWebView() {
        if let overlay = challengeOverlay {
            webView.frame = overlay.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.insertSubview(webView, at: 0)
        } else {
            attachToWindow()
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
        // cookie：从通道 WebView 的默认仓里取目标 URL 能用的 cf_clearance 等
        //（按 domain/过期/Secure/路径过滤，只带当前 host 的，不跨 host 串）。
        // F15 合同：调用方自带的 Cookie 头优先——同名 cookie 只留调用方那份，
        // 其余名字补通道仓里的；两边都没有就不发 Cookie 头。注意 headers
        // 循环里已经 set 过一次调用方的 Cookie，这里是合并后的最终值。
        let callerCookie = headers.first { $0.key.lowercased() == "cookie" }?.value ?? ""
        let callerNames = Set(
            callerCookie.split(separator: ";").compactMap { part -> String? in
                guard let name = part.split(separator: "=", maxSplits: 1).first else { return nil }
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty ? nil : trimmed
            }
        )
        let cookies = await cookiesForHost(for: url)
        var cookieParts = cookies
            .filter { !callerNames.contains($0.name) }
            .map { "\($0.name)=\($0.value)" }
        if !callerCookie.isEmpty { cookieParts.append(callerCookie) }
        let cookieHeader = cookieParts.joined(separator: "; ")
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
    /// 外层管取消与缓冲清理：取消时先 abort 页内请求（C-P1b，见 abortPageFetch），
    /// 再删缓冲；成功路径由 impl 自己删，失败路径这里 fire-and-forget
    /// 删（原任务可能已取消，新起一个任务删，不等结果），取消路径由 abortPageFetch 清理。
    private func fetchInPage(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval
    ) async throws -> WebFetchResult {
        let bufferID = UUID().uuidString
        do {
            return try await withTaskCancellationHandler {
                try await fetchInPageImpl(
                    url: url, method: method, headers: headers, body: body,
                    bufferID: bufferID, timeout: timeout
                )
            } onCancel: {
                // C-P1b：只结算 Swift 等候不够——页内 fetch 还在跑，失败路径
                // 的删缓冲可能赶在它写回之前，白删。先 abort 再删：abort 让
                // 挂起的 fetch 结算（reject），结算后不会再写缓冲。
                Task { @MainActor [weak self] in
                    await self?.abortPageFetch(bufferID: bufferID)
                }
            }
        } catch {
            // F3：失败也要删页内缓冲，不然它一直占着内存等下次同 id
            // 碰巧复用（id 是 UUID 不会复用，但不删就是一次泄漏）。
            // 6.2（Gemini 审 6.1 的第二条）：取消时不删——onCancel 的
            // abortPageFetch 已在同一任务里按 abort→删的顺序清理；这里再起
            // 一个无序任务删，可能赶在 abort 之前、而页内 fetch 随后写回缓冲，
            // 漏一个 ≤8MB 的缓冲条目。非取消错误才走这里删（那时 fetch 已结算，
            // 不会再写缓冲）。
            if !(error is CancellationError) {
                Task { @MainActor [weak self] in
                    try? await self?.evaluateJS("delete window.__xspFetchBuffers[\(jsonString(bufferID))]")
                }
            }
            throw error
        }
    }

    /// 取消页内 fetch（C-P1b）：先 abort 对应 ID 的 controller，再删缓冲——
    /// 两步顺序跑在同一任务里，abort 已确认落到页内才删；abort 后的 fetch
    /// 只会 reject，不会再写缓冲。controller 登记已被脚本 finally 摘掉
    /// 或根本不存在时 abort 是空操作；删缓冲是幂等的。
    private func abortPageFetch(bufferID: String) async {
        let idJSON = jsonString(bufferID)
        try? await evaluateJS("""
        (function(){
          var cs = window.__xspFetchControllers; if (cs) { var c = cs[\(idJSON)]; if (c) { try { c.abort(); } catch(e){} } }
        })()
        """)
        try? await evaluateJS("delete window.__xspFetchBuffers[\(idJSON)]")
    }

    /// 同源页内 fetch 的实现（见 fetchInPage 的外层注释）。
    private func fetchInPageImpl(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        bufferID: String,
        timeout: TimeInterval
    ) async throws -> WebFetchResult {
        let urlJSON = jsonString(url.absoluteString)
        let methodJSON = jsonString(method)
        let headersJSON = jsonString(headers)
        let bufferIDJSON = jsonString(bufferID)
        let bodyB64 = body.map { $0.base64EncodedString() } ?? ""
        // F2：callAsyncJavaScript 把脚本当 async 函数体跑，会 await 它返回
        // 的 promise 再结算——evaluateJavaScript 不等 promise，旧的 async
        // IIFE 在这里永远返回 undefined，页内 fetch 全失败。
        // F5：AbortController 按本次总超时 abort fetch，让挂起的页内请求
        // 自己结算，不只靠外层 withTimeout 的门。
        // F3：缓冲按请求 id 存在 window.__xspFetchBuffers[id] 里——通道
        // 允许 2 个并发取页，全局单缓冲会被后到的请求覆盖（旧
        // window.__xspFetchBuf 已删）。
        // C-P1b：controller 按请求 id 登记在 window.__xspFetchControllers
        // 里——Swift 侧取消时 abort 它（见 fetchInPage 的 onCancel），不只
        // 结算 Swift 等候；finally 里摘登记。写缓冲前查 signal.aborted——
        // abort 后 arrayBuffer 仍可能 resolve，拦住它才不会在清理后又写回缓冲。
        let js = """
        window.__xspFetchBuffers = window.__xspFetchBuffers || {};
        window.__xspFetchControllers = window.__xspFetchControllers || {};
        var init = { method: \(methodJSON), headers: \(headersJSON), credentials: 'include' };
        if (\(bodyB64.isEmpty ? "false" : "true")) {
          init.body = Uint8Array.from(atob("\(bodyB64)"), function(c){ return c.charCodeAt(0); });
        }
        var __xspAbort = new AbortController();
        window.__xspFetchControllers[\(bufferIDJSON)] = __xspAbort;
        init.signal = __xspAbort.signal;
        var __xspTimer = setTimeout(function(){ __xspAbort.abort(); }, \(Int(max(timeout, 1) * 1000)));
        try {
          var r = await fetch(\(urlJSON), init);
          var buf = await r.arrayBuffer();
          if (__xspAbort.signal.aborted) { throw new DOMException('fetch aborted', 'AbortError'); }
          window.__xspFetchBuffers[\(bufferIDJSON)] = buf;
          var hdrs = {};
          r.headers.forEach(function(v, k){ hdrs[k] = v; });
          return JSON.stringify({ status: r.status, url: r.url, headers: hdrs, bytes: buf.byteLength });
        } finally {
          clearTimeout(__xspTimer);
          delete window.__xspFetchControllers[\(bufferIDJSON)];
        }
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
              var bufs = window.__xspFetchBuffers;
              if (!bufs) return '';
              var buf = bufs[\(bufferIDJSON)];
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
        // F3：取完删掉本请求的页内缓冲（成功路径；失败路径由外层删）。
        try? await evaluateJS("delete window.__xspFetchBuffers[\(bufferIDJSON)]")
        // 分块取回的字节数必须与元信息一致——缓冲丢了会返回空块，短了
        // 不能悄悄当成完整数据交给模块。
        guard data.count == bytes else {
            throw WebFetchError.underlying(NSError(
                domain: "WebViewFetchChannel", code: -7,
                userInfo: [NSLocalizedDescriptionKey: "分块取回字节数不符（取到 \(data.count)/应有 \(bytes)）"]
            ))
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
    /// 限制（F16）：这不是等价的 HTTP 取页——请求头不会带上这次导航
    ///（WKWebView 普通 load 不发自定义头，只有通道自己的 UA/cookie），
    /// 返回的也不是原始响应体，而是整页 HTML；只适用于 HTML 文档取回，
    /// 非 HTML 内容类型直接拒掉。finalURL 取最后一次主框响应的 URL
    ///（跟随重定向后的），不是请求的 URL。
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
        // F16：只取 HTML 文档——跨源兜底返回的是整页 HTML，非 HTML
        //（JSON/图片/二进制）没有等价的取回方式，直接拒掉。
        let contentType = (lastResponseHeaders["content-type"] ?? "").lowercased()
        if !contentType.isEmpty, !contentType.contains("text/html") {
            try? await navigateHomeBestEffort()
            throw WebFetchError.underlying(NSError(
                domain: "WebViewFetchChannel", code: -6,
                userInfo: [NSLocalizedDescriptionKey: "跨源兜底只取 HTML 文档（内容类型 \(contentType)）"]
            ))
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
            finalURL: lastResponseURL ?? url.absoluteString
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
    /// `onLoadStarted`（2026-12-30 clearChallenge 并行轮询用）：拿到
    /// 导航锁、真正调 webView.load 之前同步回调一次——调用方据此
    /// 区分“当前 DOM 是这次导航的新页”还是“别的导航/旧页”
    ///（见 clearChallenge 的 timeOrigin 判定）。其余调用方不传。
    private func navigate(to url: URL, timeout: TimeInterval, onLoadStarted: (@MainActor () -> Void)? = nil) async throws {
        try await lockNavigation()
        defer { unlockNavigation() }
        try Task.checkCancellation()
        // F6：teardown 放行等候者后走到这里——通道已拆，直接退出。
        guard !isClosed else { throw CancellationError() }
        let outcome = try await withTimeout(seconds: timeout) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NavigationOutcome, Error>) in
                    self.pendingNavigation = NavigationBox(cont)
                    onLoadStarted?()
                    // F4：记下 load 返回的 WKNavigation，delegate 回调带的对象
                    // 与它不是同一只时，是超时后迟到的旧回调，直接丢弃。
                    self.pendingNavigationID = self.webView.load(URLRequest(url: url))
                }
            } onCancel: {
                Task { @MainActor in
                    // 超时/取消：停掉这次加载，把待完成的盒子一次性取走并
                    // 以 CancellationError 结算（F4：旧代码只清 nil 不 resume，
                    // 挂起的任务就泄漏了）。delegate 回调与取消竞争同一只盒子
                    //（都在 MainActor 上取），只可能有一方 resume。
                    self.webView.stopLoading()
                    if let box = self.pendingNavigation {
                        self.pendingNavigation = nil
                        self.pendingNavigationID = nil
                        box.cont.resume(throwing: CancellationError())
                    }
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
    /// F7：等候可取消——取消时把自己从队列摘掉并 resume(false)，等候任务
    /// 醒来抛 CancellationError；已拿到 slot 的任务取消时由 runFetch 的
    /// defer 放 slot（acquire 返回后才查取消，不在这里漏）。
    private func acquireFetchSlot() async throws {
        try Task.checkCancellation()
        if runningFetches < Self.maxConcurrentFetches {
            runningFetches += 1
            return
        }
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                fetchWaiters.append(FetchWaiter(id: id, cont: cont))
            }
        } onCancel: {
            Task { @MainActor in
                if let idx = self.fetchWaiters.firstIndex(where: { $0.id == id }) {
                    self.fetchWaiters.remove(at: idx).cont.resume(returning: false)
                }
            }
        }
        guard granted else { throw CancellationError() }
    }

    private func releaseFetchSlot() {
        runningFetches = max(0, runningFetches - 1)
        pumpFetchQueue()
    }

    private func pumpFetchQueue() {
        while runningFetches < Self.maxConcurrentFetches, !fetchWaiters.isEmpty {
            runningFetches += 1
            fetchWaiters.removeFirst().cont.resume(returning: true)
        }
    }

    /// 导航互斥锁（一次一个导航；锁让渡给队首，队首醒来后 defer 解锁）。
    /// F7：与取页门同款，取消时摘队 resume(false)，不占锁。
    private func lockNavigation() async throws {
        try Task.checkCancellation()
        if !navLocked {
            navLocked = true
            return
        }
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                navWaiters.append(NavWaiter(id: id, cont: cont))
            }
        } onCancel: {
            Task { @MainActor in
                if let idx = self.navWaiters.firstIndex(where: { $0.id == id }) {
                    self.navWaiters.remove(at: idx).cont.resume(returning: false)
                }
            }
        }
        guard granted else { throw CancellationError() }
    }

    private func unlockNavigation() {
        if let waiter = navWaiters.first {
            navWaiters.removeFirst()
            waiter.cont.resume(returning: true) // 锁让渡给它，navLocked 保持 true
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
            pendingNavigationID = nil
            pending.cont.resume(returning: .failed(NSError(
                domain: WKErrorDomain, code: WKError.webContentProcessTerminated.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "内容进程被杀"]
            )))
        }
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        webView = makeWebView()
        reattachWebView()
        // 导航状态清零（新 WebView 没有上一次的响应）。
        lastResponseStatus = nil
        lastResponseHeaders = [:]
        lastResponseURL = nil
        lastResponseWasChallenge = false
    }

    /// 淘汰/销毁：从窗口摘掉，delegate 断开。
    /// F6：旧代码只取消 inFlight 任务，导航/等候队列的 continuation 永远
    /// 挂起。 teardown 现在：标记 closed（后续取页直接报 unavailable），
    /// 把待完成导航以 CancellationError 结算，把两个等候队列全部放行
    ///（Never continuation 只能 resume；fetch 等候者用 false 唤醒——取消
    /// 路径，不装 slot 释放 defer，见 C-P1a；导航等候者用 true 唤醒——锁
    /// 让渡给它，醒来后撞上 isClosed 检查退出，见 navigate），再取消
    /// 在途任务。重复 teardown 是空操作。
    func teardown() {
        guard !isClosed else { return }
        isClosed = true
        if let pending = pendingNavigation {
            pendingNavigation = nil
            pendingNavigationID = nil
            pending.cont.resume(throwing: CancellationError())
        }
        let fWaiters = fetchWaiters
        fetchWaiters.removeAll()
        // C-P1a：fetch 等候者用 false 唤醒（取消路径）——true 意味着“拿到
        // 了 slot”，但 teardown 没给他们加过 runningFetches；醒来后
        // runFetch 的 defer 会把没拥有过的 slot 释放掉，计数失真。
        // false 让他们在 acquireFetchSlot 里直接抛取消，不装 defer。
        fWaiters.forEach { $0.cont.resume(returning: false) }
        let nWaiters = navWaiters
        navWaiters.removeAll()
        nWaiters.forEach { $0.cont.resume(returning: true) }
        webView.navigationDelegate = nil
        // 交互式验证进行中被淘汰：overlay 一起摘掉，别留全屏空壳。
        if let overlay = challengeOverlay {
            challengeOverlay = nil
            overlay.removeFromSuperview()
        }
        webView.removeFromSuperview()
        webView.stopLoading()
        inFlight.values.forEach { $0.task.cancel() }
        inFlight.removeAll()
        inFlightWaiters.removeAll()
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

    /// 从通道 WebView 的默认仓里取目标 URL 能用的 cookie（getAllCookies 是
    /// 回调式，CloudflareWarmup:301 同款；按 domain/过期/Secure/路径过滤，
    /// 只带当前 host 的，不跨 host 串——F14：路径也要认，/private 的 cookie
    /// 不许发到 /public）。
    private func cookiesForHost(for url: URL) async -> [HTTPCookie] {
        let all = await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return [] }
        let scheme = url.scheme?.lowercased()
        let requestPath = url.path.isEmpty ? "/" : url.path
        return all.filter { cookie in
            if let expires = cookie.expiresDate, expires <= Date() { return false }
            if cookie.isSecure && scheme == "http" { return false }
            let domain = cookie.domain.lowercased()
            let domainOK: Bool
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                domainOK = host == bare || host.hasSuffix(domain)
            } else {
                domainOK = host == domain
            }
            guard domainOK else { return false }
            // F14：RFC 6265 §5.1.4 路径匹配（空 path 按 "/" 算）。
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            return cookiePathMatches(cookiePath: cookiePath, requestPath: requestPath)
        }
    }

    /// RFC 6265 §5.1.4：请求路径等于 cookie 路径，或 cookie 路径是请求
    /// 路径的目录前缀（后跟 "/"），或 cookie 路径以 "/" 结尾且是前缀。
    private func cookiePathMatches(cookiePath: String, requestPath: String) -> Bool {
        if requestPath == cookiePath { return true }
        if cookiePath.hasSuffix("/"), requestPath.hasPrefix(cookiePath) { return true }
        if requestPath.hasPrefix(cookiePath + "/") { return true }
        return false
    }

    /// single-flight 的 key（GET 才用）：URL + 方法 + 头 + 体哈希。
    private func singleFlightKey(url: URL, method: String, headers: [String: String], body: Data?, skipNativeFastPath: Bool = false) -> String {
        var parts = [method, url.absoluteString]
        if skipNativeFastPath { parts.append("skipFastPath=1") }
        for key in headers.keys.sorted() {
            parts.append("\(key.lowercased())=\(headers[key] ?? "")")
        }
        if let body { parts.append("body=\(body.count):\(body.prefix(64).base64EncodedString())") }
        return parts.joined(separator: "|")
    }

    /// 总超时：一次性门（F5）——deadline 任务与工作任务竞速结算同一个
    /// continuation，先到者赢，输的一方直接丢弃。旧的 TaskGroup 版在 group
    /// 退出时要等挂起的子任务（evaluateJS 的 continuation 没有取消处理、
    /// WebKit 不回调就永远挂起），调用方会被拖过 deadline 很久。
    /// 取消同样走这扇门：调用方取消时门立刻以 CancellationError 结算，
    /// 不等底层操作。调用点签名不变（withTimeout(seconds:operation:)）。
    /// 门状态是文件作用域的泛型 TimeoutGateState<T>（C-P0a：Swift 不允许
    /// 在泛型函数内嵌套声明 nominal type）——只在 MainActor 上碰
    ///（HostChannel 全类 @MainActor，两个 Task 也都钉在 MainActor 上），
    /// 不用另加锁。
    /// 注意：没有加 `T: Sendable`——navigate() 的 T 是 NavigationOutcome，
    /// 含 Error（非 Sendable），加了约束那处调用点直接编译错。
    private func withTimeout<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let state = TimeoutGateState<T>()
        @MainActor func settle(_ result: Result<T, Error>) {
            guard !state.done else { return }
            state.done = true
            let cont = state.cont
            state.cont = nil
            state.timerTask?.cancel()
            switch result {
            case .success(let value): cont?.resume(returning: value)
            case .failure(let error): cont?.resume(throwing: error)
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                state.cont = cont
                state.opTask = Task { @MainActor in
                    do {
                        settle(.success(try await operation()))
                    } catch {
                        settle(.failure(error))
                    }
                }
                state.timerTask = Task { @MainActor in
                    // C-P2b：sleep 被取消就直接停，不跑超时分支——try? 会吞掉
                    // 取消错误，继续往下 settle 超时就会和调用方取消竞态
                    //（谁先跑，谁决定调用方看到 CancellationError 还是超时）。
                    do {
                        try await Task.sleep(nanoseconds: UInt64(max(seconds, 0.1) * 1_000_000_000))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    settle(.failure(WebFetchError.timeout))
                    state.opTask?.cancel()
                }
            }
        } onCancel: {
            Task { @MainActor in
                settle(.failure(CancellationError()))
                state.opTask?.cancel()
                state.timerTask?.cancel()
            }
        }
    }

    /// evaluateJavaScript 的 async 包装（进程被杀时回调带 WKError）。
    /// 取消可结算（F5）：取消时以 CancellationError 结算，迟到的 WebKit
    /// 回调由 OneShot 丢弃，不会 double-resume；调用前先查一次取消，
    /// 堵住“进函数时已取消、onCancel 在盒子建好前就跑了”的洞。
    private func evaluateJS(_ script: String) async throws -> Any? {
        try Task.checkCancellation()
        var box: OneShot<Any?>?
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any?, Error>) in
                let b = OneShot(cont)
                box = b
                webView.evaluateJavaScript(script) { result, error in
                    Task { @MainActor in
                        if let error { b.resume(throwing: error) }
                        else { b.resume(returning: result) }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                box?.resume(throwing: CancellationError())
            }
        }
    }

    /// callAsyncJavaScript 的 async 包装（F2）：与 evaluateJS 一样回调，
    /// 但会 await 脚本返回的 promise 再结算（页内 fetch 的 async 脚本
    /// 必须走这里；脚本按 async 函数体写，可用顶层 await/return）。
    private func evaluateAsyncJS(_ script: String) async throws -> Any? {
        try Task.checkCancellation()
        var box: OneShot<Any?>?
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any?, Error>) in
                let b = OneShot(cont)
                box = b
                // C-P0b：completion-handler 重载是
                // callAsyncJavaScript(_:arguments:in:in:completionHandler:)——
                // 两个 in: 分别是 frame（WKFrameInfo?）与 contentWorld；
                // 旧写法 in: .page 是把 .page 传给 frame，还缺 contentWorld。
                // 已按 WebKit 头文件 WKWebView.h 唯一声明
                // callAsyncJavaScript:arguments:inFrame:inContentWorld:
                // completionHandler: 核对过。
                webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
                    Task { @MainActor in
                        switch result {
                        case .success(let value): b.resume(returning: value)
                        case .failure(let error): b.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                box?.resume(throwing: CancellationError())
            }
        }
    }

    /// evaluateJavaScript + JSON 解析（页内 fetch 的元信息）——必须走
    /// callAsyncJavaScript（F2：evaluateJavaScript 不等 promise）。
    private func evaluateJSON(_ script: String) async throws -> [String: Any] {
        guard let text = try await evaluateAsyncJS(script) as? String,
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

    /// 主框响应：记状态码/响应头/最终 URL/是不是挑战。
    func noteMainFrameResponse(status: Int?, headers: [String: String], isChallenge: Bool, finalURL: String?) {
        lastResponseStatus = status
        lastResponseHeaders = headers
        lastResponseWasChallenge = isChallenge
        lastResponseURL = finalURL
    }

    /// 导航完成（didFinish）。navigation 是 delegate 回调带的对象；
    /// 与 pendingNavigationID 不是同一只时，是超时后迟到的旧回调，直接丢弃（F4）。
    /// navigation 为 nil 时无法比对，按当前这次认（不挂起）——目前唯一
    /// 调用方是 ChannelDelegate，始终传 delegate 带来的 navigation；nil
    /// 只留给防御性调用。C-P2c：非 nil 回调必须有匹配的非 nil pending ID，
    /// load 返回 nil 时也不能让旧回调认领新的 pending 导航。
    func completeNavigation(_ outcome: NavigationOutcome, navigation: WKNavigation? = nil) {
        if let navigation {
            guard let pending = pendingNavigationID, navigation === pending else { return }
        }
        guard let box = pendingNavigation else { return }
        pendingNavigation = nil
        pendingNavigationID = nil
        box.cont.resume(returning: outcome)
    }
}

/// 并发门等候者（F7）：cont 带 Bool——true = 拿到 slot，false = 取消前
/// 被摘掉。取消与放行在 MainActor 上竞争，恰好一方 resume，不会 double-resume。
private struct FetchWaiter {
    let id: UUID
    let cont: CheckedContinuation<Bool, Never>
}

/// 导航锁等候者（F7）：与 FetchWaiter 同款，true = 锁让渡给你。
private struct NavWaiter {
    let id: UUID
    let cont: CheckedContinuation<Bool, Never>
}

/// withTimeout 的门状态（C-P0a）：必须是文件作用域的泛型类型——Swift
/// 不允许在泛型函数内嵌套声明 nominal type（原来嵌在 withTimeout<T> 里
/// 的 GateState 编不过）。只在 MainActor 上碰（HostChannel 全类 @MainActor，
/// withTimeout 内的 settle 与两个 Task 都钉在 MainActor 上），不用另加锁。
private final class TimeoutGateState<T>: @unchecked Sendable {
    var done = false
    var cont: CheckedContinuation<T, Error>?
    var opTask: Task<Void, Never>?
    var timerTask: Task<Void, Never>?
}

/// WebKit 回调的一次性盒子（F5）：取消/超时/回调三方竞争，只认第一次
/// resume；迟到的回调直接丢弃，不会 double-resume（checked continuation
/// 会 trap）。只在 MainActor 上碰。
@MainActor
private final class OneShot<T> {
    private var cont: CheckedContinuation<T, Error>?
    private var done = false
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
    func resume(returning value: T) {
        guard !done, let cont else { return }
        done = true
        self.cont = nil
        cont.resume(returning: value)
    }
    func resume(throwing error: Error) {
        guard !done, let cont else { return }
        done = true
        self.cont = nil
        cont.resume(throwing: error)
    }
}

/// 导航 continuation 的盒子（withCheckedThrowingContinuation 的 cont 是
/// CheckedContinuation<NavigationOutcome, Error>，不能直接存成 Never 版）。
private final class NavigationBox {
    let cont: CheckedContinuation<NavigationOutcome, Error>
    init(_ cont: CheckedContinuation<NavigationOutcome, Error>) { self.cont = cont }
}

/// clearChallenge 并行导航任务的完成标记（2026-12-30）：导航任务与
/// 轮询都在 MainActor 上，标记只在 MainActor 上读写，不用加锁。
@MainActor
private final class ClearChallengeNavState {
    var finished = false
    /// 本次 load 真正开始的时刻（navigate 的 onLoadStarted 回调记）。
    var loadStartedAt: Date?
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
            isChallenge: WordPressHTTP.isChallenge(response: response),
            finalURL: response.url?.absoluteString
        )
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        channel?.completeNavigation(.finished, navigation: navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        channel?.completeNavigation(.failed(error), navigation: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        channel?.completeNavigation(.failed(error), navigation: navigation)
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

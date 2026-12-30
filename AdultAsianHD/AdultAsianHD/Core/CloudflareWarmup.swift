import Foundation
import UIKit
import WebKit

/// Cloudflare 预热（onlybokep 系嵌页专用）：干净 WKWebView 先打开目标域，
/// 让 CF 的 JS 跑完并下发 cf_clearance cookie，再同步进播放 WebView 的
/// cookie store；之后播放 WebView 加载嵌页时带上有效 clearance，直接过，
/// 不用用户再点勾选框。
/// 关键点：
/// - 预热 WebView 用 .nonPersistent() 数据 store（干净，不污染正常浏览，
///   也不让上次的 CF 状态影响这次结果）；播放 WebView 自己的 store 是
///   .default()（持久化，见 WebViewPlayer.viewDidLoad 的显式赋值）——
///   clearance 同步进去之后才留得住（2026-11-29 核实：播放侧配置里没有
///   websiteDataStore 赋值，默认就是 .default()；这里显式写死防以后改错）；
/// - 不自动点勾选框（headless 点击会被 CF 标记）；只检测/同步 cookie，
///   交互式挑战暖不出来时照常加载，兜底是用户在播放页手动过验证；
/// - cookie 轮询用 Task sleep，不用 Timer.scheduledTimer（后台队列上
///   建的 Timer 没有 run loop，永远不会触发）；
/// - 最多 3 次尝试；预热串行跑，一次只跑一个（item 17⑦，防跟视频抢网）；
/// - 有效期按 Challenge Passage 30 分钟算，不按 cookie 的 1 年 expiresDate
///   （item 17②：边缘认的是站方 Challenge Passage，默认 30 分钟）；
///   24 分钟（80% 寿命）时主动刷新（item 17④），别等失败再恢复。
@MainActor
final class CloudflareWarmup {
    static let shared = CloudflareWarmup()

    /// 需要预热的域名（+ 子域匹配）：dood/playmogo 嵌页家族与 onlybokep。
    static let warmupHosts: [String] = [
        "playmogo.com", "doodstream.com", "dood.to", "dood.watch",
        "doodstream.co", "doodstream.io", "onlybokep.cam",
    ]

    private final class WarmupSession {
        let id = UUID()
        let webView: WKWebView
        var cancelled = false
        init(webView: WKWebView) { self.webView = webView }
    }

    private var activeSessions: [WarmupSession] = []
    private let maxAttempts = 3
    private let perAttemptWait: TimeInterval = 10
    private let pollInterval: UInt64 = 500_000_000 // 0.5s

    /// Challenge Passage 窗口（item 17②）：边缘实际认的 clearance 寿命，
    /// 默认 30 分钟（站方可在 15–45 分钟之间设，我们读不到，用 30 分钟默认值）；
    /// cookie 本身的 expiresDate（常标 1 年）不作数。
    static let challengePassageSeconds: TimeInterval = 30 * 60
    /// 主动刷新点（item 17④）：约 80% 寿命（24 分钟）时重新预热，别等失败再恢复。
    static let proactiveRefreshSeconds: TimeInterval = challengePassageSeconds * 0.8
    /// 某 host 的 cf_clearance 上次被确认存在的时间（UserDefaults，按 host 存；
    /// 删了重装会清掉——正好和数据仓一起归零，冷启动重新暖）：
    /// HTTPCookie 没有“写入时间”，光看 expiresDate 算不出 Challenge Passage
    /// 剩多久，只能自己记。
    private static func clearanceSeenAtKey(for host: String) -> String {
        "xspCFClearanceSeenAt." + host.lowercased()
    }
    private static func clearanceSeenAt(for host: String) -> Date? {
        let t = XiaoShiPinEnv.defaults.double(forKey: clearanceSeenAtKey(for: host))
        guard t > 0 else { return nil }
        return Date(timeIntervalSince1970: t)
    }
    /// item 13 通道用：通道自己暖机成功后登记 seenAt（与 syncClearance
    /// 的登记同一口径；hasFreshClearance 的 80% 寿命判定就认它）。
    static func noteClearanceObserved(for host: String) {
        recordClearanceSeen(for: host)
    }

    private static func recordClearanceSeen(for host: String) {
        XiaoShiPinEnv.defaults.set(Date().timeIntervalSince1970, forKey: clearanceSeenAtKey(for: host))
    }

    /// 预热串行队列（item 17⑦）：一次只跑一个预热，多 host 排队——
    /// 并行预热会跟视频抢网。排队请求只记弱引用，WebView 没了就跳过、不卡队。
    private struct WarmupRequest {
        let host: String
        weak var webView: WKWebView?
        weak var container: UIView?
        let completion: () -> Void
    }
    private var warmupQueue: [WarmupRequest] = []
    private var warmupRunning = false

    private init() {}

    static func needsWarmup(host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return warmupHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// 播放 WebView 的 cookie store 里有没有有效的 cf_clearance（未过期）。
    func hasValidClearance(for host: String, in webView: WKWebView) async -> Bool {
        let cookies = await allCookies(in: webView.configuration.websiteDataStore)
        return cookies.contains { cookie in
            cookie.name == "cf_clearance"
                && domainMatches(cookie.domain, host: host)
                && (cookie.expiresDate == nil || cookie.expiresDate! > Date())
        }
    }

    /// 播放 WebView 里的 cf_clearance 是不是还在 Challenge Passage 窗口内
    ///（item 17②④）：cookie 存在且未过期，且上次确认存在至今不到 24 分钟
    ///（80% 寿命——到了 24 分钟就主动刷新，不等 30 分钟过期）。
    /// 没记过确认时间（比如 clearance 是别处种进来的、不知道多大年纪）时
    /// 按不新鲜算——宁可多暖一次，不拿过期 clearance 去撞挑战页。
    func hasFreshClearance(for host: String, in webView: WKWebView) async -> Bool {
        guard await hasValidClearance(for: host, in: webView) else { return false }
        guard let seenAt = Self.clearanceSeenAt(for: host) else { return false }
        return Date().timeIntervalSince(seenAt) < Self.proactiveRefreshSeconds
    }

    /// 确保播放 WebView 有 cf_clearance：新鲜（24 分钟内确认过）就直接完成；
    /// 否则排队预热（串行，一次一个；最多 3 次），暖完或暖失败都调 completion
    ///（调用方照常加载，兜底是用户手动过验证）。container 为空时预热 WebView
    /// 不挂视图树（尽力而为）；给了就全尺寸插到最底层（在屏、不隐藏，CF 才认）。
    /// 预热跑完记一条诊断（run #20 F1）：拿没拿到 clearance、几次、几秒，
    /// 检测页能看到预热到底暖没暖出来；已有 clearance 的快路径不记
    ///（每次加载都记会刷屏，那行没新信息）。
    /// 注意：快路径的判定在轮到本请求时才做（不在入队时）——排队期间前一个
    /// 预热可能已经给同一个 host 种好了 clearance。
    func ensureClearance(for host: String, webView: WKWebView?, container: UIView?, completion: @escaping () -> Void) {
        guard let webView else { completion(); return }
        guard Self.needsWarmup(host: host) else { completion(); return }
        warmupQueue.append(WarmupRequest(host: host, webView: webView, container: container, completion: completion))
        drainWarmupQueue()
    }

    /// 预热串行队列的出队口：一次只跑一个；队头的 WebView 没了就跳过、不卡队。
    /// warmupRunning 在这里同步置 true（Task 还没跑起来之前就得占住，
    /// 不然同一 runloop 里的两次 ensureClearance 会各起一个 Task 并行跑）。
    private func drainWarmupQueue() {
        guard !warmupRunning, let req = warmupQueue.first else { return }
        warmupQueue.removeFirst()
        guard let webView = req.webView else {
            req.completion()
            drainWarmupQueue()
            return
        }
        warmupRunning = true
        Task { [weak self, weak webView] in
            guard let self else {
                // self 是进程级单例，正常走不到这里；走到了 completion 照调，
                // 队列已死也不再有人等它。
                req.completion()
                return
            }
            // F10：清理 defer 在 self 解包后立刻建立（旧代码的 defer 在
            // guard let webView 之后，webView 没了就直接 return、warmupRunning
            // 永远滞留 true，后面排队的预热全部饿死）。
            defer {
                self.warmupRunning = false
                self.drainWarmupQueue()
            }
            guard let webView else {
                req.completion()
                return
            }
            if await self.hasFreshClearance(for: req.host, in: webView) {
                req.completion()
                return
            }
            let outcome = await self.runWarmup(host: req.host, playbackWebView: webView, container: req.container)
            // P1-8：被取消的会话不是 WAF 拦截——不记 .waf / 403 诊断，
            // 否则检测页会把一次主动取消误报成一次 CF 拦截。
            if outcome.cancelled {
                req.completion()
                return
            }
            let event = NetworkDiagEvent(
                id: UUID(),
                at: Date(),
                source: "warmup",
                method: "GET",
                host: req.host,
                sanitizedPath: "/",
                networkClass: PlaybackLedger.networkClass,
                phase: outcome.cleared ? .ok : .waf,
                statusCode: outcome.cleared ? 200 : 403,
                errorDomain: nil,
                errorCode: nil,
                errorSummary: outcome.cleared
                    ? "预热拿到 cf_clearance（\(outcome.attempts) 次，\(String(format: "%.1f", outcome.seconds)) 秒）"
                    : "预热没拿到 cf_clearance（\(outcome.attempts) 次，\(String(format: "%.1f", outcome.seconds)) 秒）",
                remoteAddress: nil,
                protocolName: nil,
                reusedConnection: false,
                proxyConnection: false,
                dnsMs: nil,
                tcpMs: nil,
                tlsMs: nil,
                ttfbMs: nil,
                totalMs: Int(outcome.seconds * 1000)
            )
            NetworkDiagnostics.record(event)
            req.completion()
        }
    }

    /// 预热并返回结果：cleared=有没有拿到并同步 cf_clearance，
    /// attempts=实际跑了几次，seconds=总耗时秒数，
    /// cancelled=是不是中途被取消（取消不算预热失败，不记 .waf / 403）。
    private func runWarmup(host: String, playbackWebView: WKWebView, container: UIView?) async -> (cleared: Bool, attempts: Int, seconds: Double, cancelled: Bool) {
        let started = Date()
        let elapsed: () -> Double = { Date().timeIntervalSince(started) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // 预热限流（item 17⑦）：内容规则拦图片/媒体，只放行 HTML + 挑战 JS——
        // 预热拉的是目标站首页全量资源，跟播放加载并行跑会抢网。WKWebView 本身
        // 没有限速开关，拦资源类型就是限流；规则编不出时照常暖（规则是优化，
        // 不是正确性前提）。挑战 JS 是 script 类型，不受这条规则影响。
        if let rules = await Self.warmupContentRules() {
            config.userContentController.add(rules)
        }
        let warmView = WKWebView(frame: container?.bounds ?? .zero, configuration: config)
        warmView.customUserAgent = NetConstants.iPhoneUserAgent
        if let container {
            warmView.translatesAutoresizingMaskIntoConstraints = false
            // 插到最底层：全尺寸在屏（不隐藏、不移出视图树），但不挡播放层。
            container.insertSubview(warmView, at: 0)
            NSLayoutConstraint.activate([
                warmView.topAnchor.constraint(equalTo: container.topAnchor),
                warmView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                warmView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                warmView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
        }
        let session = WarmupSession(webView: warmView)
        track(session)
        defer {
            untrack(session.id)
            // P1-8：defer 里必须停掉预热 WebView 的加载——只 removeFromSuperview
            // 不 stopLoading 的话，返回后它还在后台继续跑 CF 挑战、占着会话。
            warmView.stopLoading()
            warmView.removeFromSuperview()
        }
        guard let url = URL(string: "https://\(host)/") else { return (false, 0, elapsed(), false) }
        for attempt in 1...maxAttempts {
            if Task.isCancelled || session.cancelled { return (false, attempt - 1, elapsed(), true) }
            warmView.load(URLRequest(url: url, timeoutInterval: 15))
            // 轮询等 cf_clearance 出现（Task sleep，不用 Timer）。
            let deadline = Date().addingTimeInterval(perAttemptWait)
            while Date() < deadline {
                if Task.isCancelled || session.cancelled { return (false, attempt - 1, elapsed(), true) }
                try? await Task.sleep(nanoseconds: pollInterval)
                if await hasValidClearance(for: host, in: warmView) {
                    await syncClearance(from: warmView, to: playbackWebView, host: host)
                    return (true, attempt, elapsed(), false)
                }
            }
        }
        return (false, maxAttempts, elapsed(), false)
    }

    /// 把预热 WebView 里的 cf_clearance 同步进播放 WebView 的 cookie store。
    /// 只同步 cf_clearance，不动别的 cookie。同步成功后记确认时间
    ///（item 17②：Challenge Passage 30 分钟窗口从这一刻算）。
    private func syncClearance(from warmView: WKWebView, to playbackWebView: WKWebView, host: String) async {
        let source = warmView.configuration.websiteDataStore
        let target = playbackWebView.configuration.websiteDataStore
        let cookies = await allCookies(in: source)
        var copied = false
        for cookie in cookies where cookie.name == "cf_clearance" && domainMatches(cookie.domain, host: host) {
            await setCookie(cookie, in: target)
            copied = true
        }
        if copied {
            Self.recordClearanceSeen(for: host)
        }
    }

    /// 预热限流规则（item 17⑦）：拦图片/媒体，只放行 HTML + 挑战 JS。
    /// 编译一次、复用；编不出返回 nil（调用方照常暖）。注意：规则列表按
    /// identifier 缓存，JSON 与 identifier 都固定，改规则要换 identifier。
    private static var warmupRuleList: WKContentRuleList?
    private static func warmupContentRules() async -> WKContentRuleList? {
        if let list = warmupRuleList { return list }
        let json = """
        [{"trigger":{"url-filter":".*","resource-type":["image","media"]},"action":{"type":"block"}}]
        """
        let list = await withCheckedContinuation { (cont: CheckedContinuation<WKContentRuleList?, Never>) in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "xsp-warmup-block-media", encodedContentRuleList: json) { compiled, _ in
                cont.resume(returning: compiled)
            }
        }
        if let list { warmupRuleList = list }
        return list
    }

    // MARK: - 会话登记（只保留最近 3 个）

    private func track(_ session: WarmupSession) {
        activeSessions.append(session)
        // 超了取消最旧的（它的轮询循环看到 cancelled 就收尾、摘掉 webview）。
        // 注意是一次只清一个最旧的，不是 removeFirst(9) 那种粗暴清空。
        while activeSessions.count > 3 {
            let oldest = activeSessions.removeFirst()
            oldest.cancelled = true
            oldest.webView.stopLoading()
            oldest.webView.removeFromSuperview()
        }
    }

    private func untrack(_ id: UUID) {
        activeSessions.removeAll { $0.id == id }
    }

    // MARK: - Cookie store（completion-handler 版，不依赖 async 桥接）

    private func allCookies(in store: WKWebsiteDataStore) async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            store.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
    }

    private func setCookie(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.httpCookieStore.setCookie(cookie) { cont.resume() }
        }
    }

    /// cookie 域名（常带前导点，如 .playmogo.com）与目标 host 匹配：
    /// 相等，或 host 是它的子域。
    private func domainMatches(_ cookieDomain: String, host: String) -> Bool {
        let cd = cookieDomain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let h = host.lowercased()
        return h == cd || h.hasSuffix("." + cd)
    }
}

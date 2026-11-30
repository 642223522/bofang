import Foundation
import UIKit
import WebKit

/// CF 会话协调器（定稿 v3 的落地：三通道 N/B/P 的调度中心；2026-11-30 修 round
/// 按 Claude NOT SHIPPABLE + ChatGPT DON'T SHIP 两份评审重做）。
///
/// 位置：`WidgetHost.fetchHTTP`（模块 GET/POST 的非 WP 统一入口）与
/// 原生 `DiagnosticHTTPClient.data` 之间。顺路一律原样返回，不改行为；
/// 只有分类器认出“挑战”时才介入：通关导航 → 原生重放验证 → 学到的模式
/// 决定以后走 N 还是 B；两条都不通就 degraded，取流报 needs user、播放走 P。
///
/// 保证：
/// - 绝不循环：每请求最多一次重放（GET/HEAD 自动重放——重放的响应就是
///   canary，分类它，.ok 直接带回，不再发第二次；POST 只有带
///   `cf-mitigated: challenge` 才重放一次，否则抛 RetryAfterClearance
///   让模块/UI 重新发起）；同 host 的通关只跑一份（单飞 Task，身份校验删登记）。
/// - 通关目标就是被挑战的 URL 本身（GET/HEAD）；POST 才清同 host 的
///   warmup 页或站首页——绝不清别的 host 的页；warmupURL 只有与被挑战
///   host 同站时才用。
/// - 凭证不跨 host：canary 只发最小头集（钉死的 UA、Accept-Language、
///   按 URL 选出的浏览器白名单 cookie），绝不复制原请求的
///   Authorization/Cookie/Host/Origin/自定义头；模块 cookie 进浏览器仓
///   是临时的（fetch 完恢复原状——快照既有 cookie 再写回，不删别人的），
///   且白名单名（cf_clearance 等）不许镜像；镜像段全局串行（可重入门），
///   两个并发 B 操作不在共享仓里互相盖、互相删。
/// - 绝不后台弹 UI：B 通道和通关导航只在前台；后台挑战直接抛
///   RetryAfterClearance，推迟到前台；后台且 clearance 需重验时也不悄悄走 N。
/// - 绝不删 cookie：网络代 bump 只把 clearance 标记成未验证，canary 重验；
///   浏览器步骤后只拷回白名单（cf_clearance、__cf_bm、cf_chl_*），且按
///   请求 URL 全校验 domain/path/Secure；原生 jar 的轮换值也并进来
///   （请求一旦显式带 Cookie 头，URLSession 不再自动附加 jar 的 cookie，
///   不并就丢了）。
/// - 总开关：UserDefaults `xspCFCoordinatorDisabled = true` 时协调器
///   全程直通原生（出问题一键回到今天的行为）。
///
/// WP 桥（WordPressHTTP.fetch）不走这里：WP 站不是 CF 墙目标，
/// 它的挑战本来就是“直接抛”，别碰。
enum CFSessionError: Error, LocalizedError {
    /// 通关后需要模块/UI 重新发起（POST 没带 cf-mitigated 挑战头、
    /// 或后台挑战推迟到前台）。消息带 `__CF_RETRY_AFTER_CLEARANCE__`
    /// 前缀，模块可用它识别（GET/HEAD 由协调器自动重放，不走这条）。
    case retryAfterClearance(host: String, reason: String)
    /// 通关失败 / 挑战风暴 / degraded：需要用户手动过验证或换网络，
    /// 模块/UI 收到后显示提示，别再自动重试。
    case needsUser(host: String, reason: String)
    /// 浏览器通道不可用（后台、或 WebView 通道起不来）。
    case browserUnavailable(reason: String)
    /// B 通道返回的体超过 2MB 上限（B 只取文本/JSON、playlist、key，不取大文件）。
    case browserTooLarge(bytes: Int)
    /// 429 退避期内：该 host 的 GET/HEAD 短路，别再烧请求。
    case rateLimited(host: String, retryAfter: TimeInterval)

    var errorDescription: String? {
        switch self {
        case .retryAfterClearance(let host, let reason):
            return "__CF_RETRY_AFTER_CLEARANCE__\(host)：\(reason)"
        case .needsUser(let host, let reason):
            return "该站需要手动过验证（\(host)：\(reason)）"
        case .browserUnavailable(let reason):
            return "浏览器通道不可用：\(reason)"
        case .browserTooLarge(let bytes):
            return "浏览器通道返回的响应过大（\(bytes) 字节，限 2MB）"
        case .rateLimited(let host, let retryAfter):
            return "该站请求太频繁（\(host)，\(Int(retryAfter)) 秒后再试）"
        }
    }
}

/// 通关 + 验证的一次结果（同 host 单飞，调用方共用）。
private enum CFRevalidationOutcome {
    /// 原生重放通了：这个 host 原生复用行得通。带回重放的响应本身
    /// （GET/HEAD 的重放就是 canary，.ok 就直接用，不再发第二次）。
    case nativeOK(Data?, URLResponse?)
    /// 原生不通、浏览器通了：以后直接走 B。
    case browserOnly
    /// POST 已通关、mode 没存：模块重发才是真 canary，调用方抛
    /// RetryAfterClearance 让模块/UI 重新发起。
    case clearedForReissue
    /// 通关失败 / B 也不通：别再烧请求（degraded 只在 B 也判了封禁/挑战时记）。
    case failed
}

/// 每 host 的会话状态。
/// 分发键今天就是 host（host-global——同站多模块共用一个会话；key 里记的
/// origin/顶层站/UA 档/网络代是创建时的快照，供诊断和以后多档/多站扩展，
/// 不参与分发；网络代真正起作用的是 verifiedGeneration——旧代的重验
/// 不许给新代背书，见 markVerified/noteClearanceObtained）。
private struct CFHostSession {
    var key: CFSessionKey
    /// 上次通关/验证成功的时间（24 分钟后算过期，主动刷新）。
    var lastClearanceAt: Date?
    /// 当前网络代下 clearance 是否已验证（网络代 bump 后置 false，canary 重验）。
    var verified: Bool
    /// 通关拿到 clearance 的时间（POST 重发时判断“刚通关过又被挑战”用；
    /// 只记时间，不记 mode——POST 的 mode 要等模块重发那次实测）。
    var clearanceObtainedAt: Date?
    /// clearance 被验证通过时的网络代（-1 = 从没验证过）。
    var verifiedGeneration: Int
}

struct CFSessionKey: Hashable {
    var origin: String
    var topLevelSite: String
    var userAgentProfile: String
    var networkGeneration: Int
}

/// canary 的三态结果：只有明确“通了”才 pass；挑战/封禁分别报；
/// 限流/瞬时失败/传输失败都算 failed（不写任何模式——网络断了不是墙的问题）。
private enum CanaryResult {
    case pass
    case challenged
    case forbidden
    case failed
}

final class CFSessionCoordinator: @unchecked Sendable {
    static let shared = CFSessionCoordinator()

    /// B 通道响应上限（v3：文本/JSON 约 1–2MB；WebViewFetchChannel 自身
    /// 8MB 兜底，这里按 v3 收紧到 2MB）。
    static let browserMaxBytes = 2 * 1024 * 1024
    /// clearance 主动刷新间隔（24 分钟，与 CloudflareWarmup 同步）。
    static let clearanceStaleSeconds: TimeInterval = 24 * 60
    /// 通关导航约 12 秒未通，就亮出 WebView 让用户点 Turnstile。
    static let interactiveAfter: TimeInterval = 12
    /// 通关导航总上限。
    static let clearingTimeout: TimeInterval = 60
    /// 总开关（出问题一键直通原生）。
    static let disabledDefaultsKey = "xspCFCoordinatorDisabled"

    /// 浏览器步骤后只拷回白名单（cf_clearance、__cf_bm、cf_chl_*）。
    static let cookieAllowlist = ["cf_clearance", "__cf_bm"]
    static let cookieAllowlistPrefix = "cf_chl_"

    private let lock = NSLock()
    private var networkGeneration: Int
    private var sessions: [String: CFHostSession] = [:]
    /// 同 host 单飞的通关任务（id 身份校验删登记——waiter 无条件删会
    /// 删掉别人刚建的新任务，见 revalidateShared）。
    private var revalidations: [String: (id: UUID, task: Task<CFRevalidationOutcome, Error>)] = [:]
    /// 单飞等候计数（最后一个等候者取消时才取消共享任务）。
    private var revalidationWaiters: [String: Int] = [:]
    /// 429 退避：host → 退避截止时间（Retry-After，上限 60 秒）。
    private var backoffUntil: [String: Date] = [:]
    /// 前台缓存（applicationState 只能主线程读，见 isForeground 注释）。
    private var foregroundCached: Bool = true
    private var foregroundObservers: [NSObjectProtocol] = []
    private let learned = CFLearnedModeStore.shared
    /// B 通道镜像段的串行门（C1 修 round 2：两个并发 B 操作共用默认 WK 仓，
    /// 镜像段不串行会在仓里互相盖 cookie、互相删——见 CFBrowserMirrorGate）。
    private let mirrorGate = CFBrowserMirrorGate()
    /// 模块 id → 模块声明的 warmupURL（buildHost 时注册；模块没声明就空）。
    private var warmupURLs: [String: String] = [:]
    /// 模块 id → 模块 site 的 host（会话键的顶层站；没声明就按请求 host）。
    private var moduleSites: [String: String] = [:]

    private init() {
        networkGeneration = CFLearnedModeStore.shared.currentNetworkGeneration
        // 前台状态用通知缓存（applicationState 只能主线程读，协调器在
        // 任意 executor 上跑，直接读是 Main Thread Checker 违规）：
        // 初始值先按 true（绝大多数调用都在前台），再在主线程同步一次真实值。
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.locked { self.foregroundCached = UIApplication.shared.applicationState != .background }
        }
        let center = NotificationCenter.default
        foregroundObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.locked { self.foregroundCached = false }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.locked { self.foregroundCached = true }
            }
        ]
    }

    // MARK: - 模块注册（WidgetHost.buildHost 调）

    /// 每次注册都 assign-or-remove 两条记录（只写非空值会留 stale：
    /// 模块重建时去掉了 warmupURL/site，旧值还挂着，新模块就导航到
    /// 过时的通关页、拿过时的顶层站）。
    func registerModule(_ moduleID: String, site: String?, warmupURL: String?) {
        lock.lock(); defer { lock.unlock() }
        if let warmupURL, !warmupURL.isEmpty { warmupURLs[moduleID] = warmupURL }
        else { warmupURLs.removeValue(forKey: moduleID) }
        if let site, let host = URL(string: site)?.host, !host.isEmpty {
            moduleSites[moduleID] = host.lowercased()
        } else {
            moduleSites.removeValue(forKey: moduleID)
        }
    }

    func warmupURL(forModule moduleID: String?) -> URL? {
        guard let moduleID else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let raw = warmupURLs[moduleID] else { return nil }
        return URL(string: raw)
    }

    func topLevelSite(forModule moduleID: String?) -> String? {
        guard let moduleID else { return nil }
        lock.lock(); defer { lock.unlock() }
        return moduleSites[moduleID]
    }

    // MARK: - 网络代

    /// NWPathMonitor 变化时调（DiagnosticHTTPClient.handleNetworkTransition）：
    /// 网络代 bump（写回学习库，冷启动接着数），clearance 标记未验证，
    /// canary 重验——**不删 cookie**。
    func noteNetworkChange() {
        lock.lock()
        networkGeneration += 1
        let generation = networkGeneration
        for host in sessions.keys {
            sessions[host]?.verified = false
        }
        // 持久化也在同一把锁里做（C2 修 round 2）：锁外写时，两次并发换网
        // 可能把旧代后写、盖掉新代，学习库读到的网络代就乱了。
        // 锁顺序固定为协调器锁 → 学习库锁（学习库从不反向拿协调器锁），
        // 不会死锁。
        learned.setNetworkGeneration(generation)
        lock.unlock()
    }

    private func currentGeneration() -> Int {
        locked { networkGeneration }
    }

    // MARK: - 播放层查询

    func mode(for host: String) -> CFLearnedMode {
        HostClassifier.shared.cfMode(for: host)
    }

    func mode(for host: String, firstPathSegment: String?) -> CFLearnedMode {
        HostClassifier.shared.cfMode(for: host, firstPathSegment: firstPathSegment)
    }

    /// 播放层问：这个 URL 是不是该直接进 WebView 播（browser_required /
    /// degraded——原生已知不通，别先用原生解流烧时间；有嵌页就 P 通道）。
    /// host + 首段路径一起查（列表页好、播放页被挑战是常事，模式按端点学）。
    func shouldPreferWebViewPlayback(urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        switch mode(for: host, firstPathSegment: Self.firstPathSegment(of: url)) {
        case .browserRequired, .degraded: return true
        case .unknown, .nativeOK: return false
        }
    }

    /// URL 的首段路径（"/embed/e/xxx" → "embed"；"/" → nil）。
    /// browserRequired 按 host + 首段记，见 CFLearnedModeStore.mode。
    static func firstPathSegment(of url: URL) -> String? {
        guard let first = url.path.split(separator: "/").first else { return nil }
        return String(first)
    }

    // MARK: - 取流统一入口

    /// `WidgetHost.fetchHTTP` 的 CF 协调包装。
    /// `nativeFetch` 是原生 N 通道调用（DiagnosticHTTPClient.data 的闭包，
    /// @Sendable——单飞 Task 要捕获它；WidgetHost 的闭包只捕获 timeout /
    /// cookieScope，都是 Sendable）；协调器只在“挑战”时介入，顺路一律原样返回。
    func execute(
        request: URLRequest,
        topLevelSite: String?,
        warmupURL: URL?,
        nativeFetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        guard !Self.isDisabled else {
            return try await nativeFetch(request)
        }
        guard let url = request.url,
              let host = url.host?.lowercased(), !host.isEmpty else {
            return try await nativeFetch(request)
        }
        let method = request.httpMethod ?? "GET"
        let isGETLike = method.uppercased() == "GET" || method.uppercased() == "HEAD"
        let segment = Self.firstPathSegment(of: url)
        let mode = self.mode(for: host, firstPathSegment: segment)
        let isDegraded = (mode == .degraded)
        if mode == .nativeOK {
            // 会话不存在也建一个（nativeOK 的 host 才需要会话记 verified；
            // unknown 的 host 不建，sessions 不无限长）。
            _ = session(for: host, topLevelSite: topLevelSite)
        }

        // 429 退避期内：GET/HEAD 不再烧任何通道（G1 修 round 2：这段检查
        // 以前在 browserRequired 分支后面，刚 429 的站直接走 B、不遵守退避，
        // 持续冲浏览器通道）。POST 不短路，模块现铸的 POST 让它自己决定；
        // 退避只记 60 秒，见 recordBackoff。
        if isGETLike, let until = locked({ backoffUntil[host] }), Date() < until {
            throw CFSessionError.rateLimited(host: host, retryAfter: until.timeIntervalSinceNow)
        }

        // browser_required：直接走 B（前台才行；后台推迟到前台）。
        if mode == .browserRequired {
            return try await executeViaBrowser(request: request, host: host, topLevelSite: topLevelSite, warmupURL: warmupURL, nativeFetch: nativeFetch)
        }

        // native_ok 且 clearance 需重验、但 app 在后台：别悄悄走 N——
        // “当前网络代下已验证”在后台是无效状态，直接推迟到前台。
        if mode == .nativeOK, !isForeground, needsRevalidation(host: host) {
            throw CFSessionError.retryAfterClearance(host: host, reason: "后台需重新验证，请到前台重试")
        }

        // native_ok 且 clearance 过期/网络代换了：先 canary 重验。
        // 只给 POST 做（GET/HEAD 的原请求自己就是探针，不多发一次）；
        // canary-only：不通关、不弹 UI、不抛——失败只把 verified 置 false，
        // 原请求照常走，真正的挑战来了走下面的反应路径。
        if mode == .nativeOK, isForeground, needsRevalidation(host: host), !isGETLike {
            // C2：网络代在 await 之前抓——canary 在途换网时，事后读到的
            // currentGeneration() 是新代，旧网的 canary 结果会被当成新网的。
            let generationBeforeCanary = currentGeneration()
            if await runProactiveCanary(host: host, nativeFetch: nativeFetch) {
                markVerified(host: host, mode: .nativeOK, generation: generationBeforeCanary, firstPathSegment: segment)
            } else {
                locked { sessions[host]?.verified = false }
            }
        }

        // N 通道首试（已知模式的 host：浏览器白名单 cookie + 原生 jar 轮换值
        // 拷回请求头——通关成果别只留在浏览器里；UA 也钉死，见 prepareNativeRequest）。
        // C2：网络代同样在 await 之前抓（同上，首试在途换网不能拿旧网结果背书新网）。
        let generationBeforeFetch = currentGeneration()
        let firstRequest = await prepareNativeRequest(request, host: host, forceCookies: false)
        let (data, response) = try await nativeFetch(firstRequest)
        let bodyHead = Data(data.prefix(16 * 1024))
        let result = ChallengeClassifier.classify(response: response, bodyHead: bodyHead, method: method)
        // N 原路返回 .ok = 原生复用实测通过（nativeOK 的 host）：记 verified，
        // 24 分钟内不再 canary。
        if result == .ok, mode == .nativeOK {
            markVerified(host: host, mode: .nativeOK, generation: generationBeforeFetch, firstPathSegment: segment)
        }
        if case .rateLimited(let retryAfter) = result {
            recordBackoff(host: host, retryAfter: retryAfter)
        }

        switch result {
        case .ok, .transient, .rateLimited:
            // 顺路 / 瞬时失败 / 限流：原样返回，不升级、不循环。
            return (data, response)
        case .forbidden:
            // 封禁：原样返回；但 degraded 的 host 试 N 只是给健康端点留活路，
            // 封禁了就别再往下走了，直接报 needs user。
            if isDegraded {
                throw CFSessionError.needsUser(host: host, reason: "该站近期原生和浏览器都过不去")
            }
            return (data, response)
        case .challenge, .probableChallenge:
            break // 下面进通关流程
        }

        // degraded：N+B 都不通的结论还在有效期——挑战来了也不再通关
        // （刚失败过，通关大概率还是失败），直接报 needs user。
        // 一个坏端点不许把健康端点也拖死：上面 N 首试已经给了健康端点活路。
        if isDegraded {
            throw CFSessionError.needsUser(host: host, reason: "该站近期原生和浏览器都过不去")
        }

        // 挑战：后台推迟到前台（绝不在后台开浏览器通道、绝不弹 UI）。
        guard isForeground else {
            throw CFSessionError.retryAfterClearance(host: host, reason: "后台挑战推迟到前台")
        }
        // 挑战风暴冷却：两次通关失败后 5 分钟内直接报 needs user，别反复弹。
        if learned.isInChallengeCooldown(for: host) {
            throw CFSessionError.needsUser(host: host, reason: "短时间内多次通关失败，请稍后再试")
        }

        // POST 重放规则（直接从响应头算，不依赖分类器的枚举——.challenge
        // 今天只认 cf-mitigated，但重放条件必须钉在头上，别让正文弱信号
        // 把一次现铸 POST 推进重放）：GET/HEAD 恒可重放；POST 只有
        // cf-mitigated: challenge 才重放一次，否则通关后抛 RetryAfterClearance。
        let headerConfirmed = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "cf-mitigated")?.lowercased().contains("challenge") ?? false
        let mayReplayNatively = isGETLike || headerConfirmed

        // 通关 + 验证（同 host 单飞）。
        let outcome = try await revalidateShared(
            host: host, topLevelSite: topLevelSite, warmupURL: warmupURL,
            originalRequest: request,
            mayReplayNatively: mayReplayNatively, nativeFetch: nativeFetch
        )
        switch outcome {
        case .nativeOK(let replayData, let replayResponse):
            // 重放的响应就是验证结果：.ok 直接带回，不再发第二次。
            if let replayData, let replayResponse {
                return (replayData, replayResponse)
            }
            throw CFSessionError.retryAfterClearance(host: host, reason: "通关后请重新发起")
        case .browserOnly:
            // B 通道只在可重放时才自动走（GET/HEAD，或带 cf-mitigated 的 POST）；
            // 不可重放的 POST 别在这里替模块重发，抛 RetryAfterClearance
            // 让模块自己重新发起——那次是新的请求，走 B 是正常分发，不是重放。
            if mayReplayNatively {
                return try await executeViaBrowser(request: request, host: host, topLevelSite: topLevelSite, warmupURL: warmupURL, nativeFetch: nativeFetch)
            }
            throw CFSessionError.retryAfterClearance(host: host, reason: "已通关，请重新发起")
        case .clearedForReissue:
            throw CFSessionError.retryAfterClearance(host: host, reason: "POST 已通关，请重新发起")
        case .failed:
            if learned.noteChallengeFailure(for: host) {
                throw CFSessionError.needsUser(host: host, reason: "短时间内多次通关失败，请稍后再试")
            }
            throw CFSessionError.retryAfterClearance(host: host, reason: "通关失败，请稍后重试")
        }
    }

    // MARK: - B 通道

    /// B 通道：浏览器 fetch（同源或明确许可 CORS；文本/JSON 约 2MB 上限；
    /// 可取 playlist 和 key，**不取分段**——分段走 AVPlayer，不走这里）。
    /// 调用方只经过 fetchHTTP（模块文本/JSON 请求），天然满足“不取分段”。
    /// `allowRevalidate`：B 里也被挑战时只重验一次、只重试一次（再挑战
    /// 就报 needsUser，别循环）；重试那次传 false。
    /// 镜像 cookie 的存活期是整个 B 操作（含 B 被挑战后的重验 + 重试），
    /// 完了（无论成败）才删——重验的通关导航可能也要带模块的 session。
    private func executeViaBrowser(
        request: URLRequest,
        host: String,
        topLevelSite: String?,
        warmupURL: URL?,
        nativeFetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        allowRevalidate: Bool = true,
        mirrorToken: UUID? = nil
    ) async throws -> (Data, URLResponse) {
        guard isForeground else {
            throw CFSessionError.retryAfterClearance(host: host, reason: "后台不走浏览器通道")
        }
        guard let url = request.url else { throw URLError(.badURL) }
        // C1：镜像段串行化——整个 mirror→fetch→restore 持门，两个并发 B 操作
        // 不会在共享 WK 仓里互相盖 cookie、互相删。token 由外层调用生成、
        // 嵌套调用共用（B 里被挑战 → 通关 → 再走 B），同 token 重入不排队；
        // acquire 抛错 = 没拿到门，不用还。
        let token = mirrorToken ?? UUID()
        try await mirrorGate.acquire(token: token)
        // 进浏览器前：把该 URL 能用的 cookie 镜像进浏览器 store（模块给的
        // cookie 别丢）。镜像是临时的：整个 B 操作完（无论成败）恢复原状，
        // 不留在共享仓里（见 mirrorCookiesIntoBrowser / restoreMirroredCookies）。
        let mirrored = await mirrorCookiesIntoBrowser(for: url, request: request)
        do {
            let output = try await executeViaBrowserInner(
                request: request, host: host, url: url,
                topLevelSite: topLevelSite, warmupURL: warmupURL,
                nativeFetch: nativeFetch, allowRevalidate: allowRevalidate,
                mirrorToken: token
            )
            await restoreMirroredCookies(mirrored)
            mirrorGate.release(token: token)
            return output
        } catch {
            // 镜像的清理不能漏（抛错的路也恢复）；清理本身不吞原错误。
            await restoreMirroredCookies(mirrored)
            mirrorGate.release(token: token)
            throw error
        }
    }

    /// B 通道的实际取数（executeViaBrowser 的内层；镜像的生死由外层管）。
    /// `mirrorToken`：外层持门用的 token，嵌套再走 B 时原样带下去（同 token
    /// 重入，不排队——见 executeViaBrowser 的 C1 注释）。
    private func executeViaBrowserInner(
        request: URLRequest,
        host: String,
        url: URL,
        topLevelSite: String?,
        warmupURL: URL?,
        nativeFetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
        allowRevalidate: Bool,
        mirrorToken: UUID
    ) async throws -> (Data, URLResponse) {
        let result = try await WebViewFetchChannel.shared.fetch(
            url: url,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody,
            timeout: request.timeoutInterval > 0 ? request.timeoutInterval : 30
        )
        if result.data.count > Self.browserMaxBytes {
            throw CFSessionError.browserTooLarge(bytes: result.data.count)
        }
        // B 里也可能再被挑战（通关没保住）：别当成功返回。
        let bClass = ChallengeClassifier.classify(
            response: HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers),
            bodyHead: Data(result.data.prefix(16 * 1024)),
            method: request.httpMethod ?? "GET"
        )
        if bClass == .challenge || bClass == .probableChallenge {
            // B 里也被挑战：clearance 过期了。只重验一次、只重试一次。
            if allowRevalidate {
                let bHeaderConfirmed = (HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers)?
                    .value(forHTTPHeaderField: "cf-mitigated")?.lowercased().contains("challenge")) ?? false
                let isGETLike = (request.httpMethod ?? "GET").uppercased() == "GET"
                    || (request.httpMethod ?? "GET").uppercased() == "HEAD"
                let outcome = try await revalidateShared(
                    host: host, topLevelSite: topLevelSite, warmupURL: warmupURL,
                    originalRequest: request,
                    mayReplayNatively: isGETLike || bHeaderConfirmed,
                    mirrorToken: mirrorToken, nativeFetch: nativeFetch
                )
                switch outcome {
                case .nativeOK(let d, let r):
                    if let d, let r { return (d, r) }
                    throw CFSessionError.retryAfterClearance(host: host, reason: "浏览器通道被挑战，已通关，请重新发起")
                case .browserOnly:
                    return try await executeViaBrowser(request: request, host: host, topLevelSite: topLevelSite, warmupURL: warmupURL, nativeFetch: nativeFetch, allowRevalidate: false, mirrorToken: mirrorToken)
                case .clearedForReissue:
                    throw CFSessionError.retryAfterClearance(host: host, reason: "浏览器通道被挑战，已通关，请重新发起")
                case .failed:
                    throw CFSessionError.needsUser(host: host, reason: "浏览器通道也被挑战挡住了")
                }
            }
            throw CFSessionError.needsUser(host: host, reason: "浏览器通道也被挑战挡住了")
        }
        // finalURL 只认 http(s)：空串回原 url（URL(string: "") 不是 nil，
        // 是空 URL，?? 兜不住——Gemini 审出的真问题，已修）；相对路径按原
        // url 解析；about:blank/blob:/data: 不当 response URL。
        let finalURL: URL
        if result.finalURL.isEmpty {
            finalURL = url
        } else if let parsed = URL(string: result.finalURL, relativeTo: url)?.absoluteURL,
                  let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            finalURL = parsed
        } else {
            finalURL = url
        }
        guard let httpResponse = HTTPURLResponse(url: finalURL, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers) else {
            throw CFSessionError.browserUnavailable(reason: "无法构造响应")
        }
        return (result.data, httpResponse)
    }

    // MARK: - 通关 + 验证（单飞）

    /// 同 host 的通关只跑一份：在途的共用一个 Task；没在途的建一个。
    /// 登记带 id：清理只摘 id 对得上的那一份（waiter 无条件删会删掉别人
    /// 刚建的新任务）；等候计数归零时才取消共享任务（还有人在等就继续跑）。
    /// 等候者取消不直接 `await task.value`（它不响应等待者取消）——
    /// 用 withTaskCancellationHandler 包起来。
    private func revalidateShared(
        host: String,
        topLevelSite: String?,
        warmupURL: URL?,
        originalRequest: URLRequest,
        mayReplayNatively: Bool,
        mirrorToken: UUID? = nil,
        nativeFetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> CFRevalidationOutcome {
        // 重验开始时抓网络代，全程带下去（旧代的重验不许给新代背书）。
        let generation = currentGeneration()
        let (id, task): (UUID, Task<CFRevalidationOutcome, Error>) = locked {
            if let existing = revalidations[host] {
                revalidationWaiters[host, default: 0] += 1
                return existing
            }
            let id = UUID()
            let created = Task<CFRevalidationOutcome, Error> {
                try await self.revalidate(
                    host: host, topLevelSite: topLevelSite, warmupURL: warmupURL,
                    originalRequest: originalRequest,
                    mayReplayNatively: mayReplayNatively, generation: generation,
                    mirrorToken: mirrorToken,
                    nativeFetch: nativeFetch
                )
            }
            revalidations[host] = (id: id, task: created)
            revalidationWaiters[host] = 1
            // 任务完成（无论成败）后摘掉登记——只摘自己这一条（id 对上才摘，
            // 防止后来的同 host 任务被前一个的清理误删）。WebViewFetchChannel
            // 的 single-flight 同款做法。
            Task { [weak self] in
                _ = try? await created.value
                guard let self else { return }
                self.locked {
                    if self.revalidations[host]?.id == id {
                        self.revalidations.removeValue(forKey: host)
                        self.revalidationWaiters.removeValue(forKey: host)
                    }
                }
            }
            return (id, created)
        }
        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                self.revalidationWaiterCancelled(host: host, id: id)
            }
            // 已取消的等候者仍会收到结果——await 返回后补一次检查，
            // 让它按取消退出而不是拿着结果继续走。
            try Task.checkCancellation()
            return outcome
        } catch {
            throw error
        }
    }

    /// single-flight 等候者取消：计数减一；归零时共享任务没人要了，取消它
    ///（它内部的 clearChallenge/轮询会响应取消；清理 Task 随后摘登记）。
    /// 只取消 id 对得上的那一份——别把后来新建的任务误杀了。
    private func revalidationWaiterCancelled(host: String, id: UUID) {
        locked {
            // C3：先验 id 再动计数——旧任务的迟到取消处理跑到新任务的
            // 计数上时（A 完成摘登记、B 已建计数 1），无条件减计数会把 B
            // 的计数清零，B 的真正等候者之后取消就没人处理了。
            guard revalidations[host]?.id == id else { return }
            guard let count = revalidationWaiters[host] else { return }
            if count <= 1 {
                revalidationWaiters.removeValue(forKey: host)
                revalidations[host]?.task.cancel()
            } else {
                revalidationWaiters[host] = count - 1
            }
        }
    }

    /// 通关 + 验证全流程（只在单飞 Task 里跑）。
    ///
    /// 反应路径（原请求已经被挑战过——原请求就是已失败的探针，不再发首 canary）：
    /// 1) 通关导航：GET/HEAD 清被挑战的 URL 本身；POST 清同 host 的 warmup 页
    ///    （没声明就站首页）——绝不清别的 host 的页。
    /// 2) 可重放（GET/HEAD，或带 cf-mitigated 的 POST）：通关后原生重放原请求，
    ///    这次重放就是 canary——分类它，.ok 直接带回响应，不再发第二次；
    ///    还被挑战/封禁 → B canary；限流/瞬时失败 → failed（什么都不存）。
    /// 3) 不可重放的 POST：通关已做、clearance 已记，mode 不存；
    ///    模块重发才是真 canary（.clearedForReissue）。
    /// 4) B canary 三态：通了 = browserRequired；挑战/封禁 = degraded；
    ///    传输失败 = failed（什么都不存——网络断了不是墙的问题）。
    /// 5) POST 且 clearance 刚拿过（24 分钟内）又被挑战：通关帮不上这条线，
    ///    跳过通关，直接 B canary 探一次（通了学 browserRequired，下一轮
    ///    重发直接走 B；不通按三态处理）——别让模块在“通关→重发→挑战”
    ///    里死循环。
    private func revalidate(
        host: String,
        topLevelSite: String?,
        warmupURL: URL?,
        originalRequest: URLRequest,
        mayReplayNatively: Bool,
        generation: Int,
        mirrorToken: UUID? = nil,
        nativeFetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> CFRevalidationOutcome {
        _ = session(for: host, topLevelSite: topLevelSite)
        guard let originalURL = originalRequest.url else { throw URLError(.badURL) }
        let segment = Self.firstPathSegment(of: originalURL)
        let isGETLike = (originalRequest.httpMethod ?? "GET").uppercased() == "GET"
            || (originalRequest.httpMethod ?? "GET").uppercased() == "HEAD"

        // 通关目标：GET/HEAD 直接清被挑战的 URL 本身；POST 清同 host 的
        // warmup 页（模块声明的、且与被挑战 host 同站——跨 host 的 warmup
        // 不用，凭据不能发到别的 host 上）；都没声明就站首页。
        let clearTarget: URL
        if isGETLike {
            clearTarget = originalURL
        } else if let warmupURL, warmupURL.host?.lowercased() == host {
            clearTarget = warmupURL
        } else {
            clearTarget = URL(string: "https://\(host)/")!
        }

        // POST 且 clearance 刚拿过又被挑战：通关帮不上这条线，跳过通关。
        let clearanceFresh: Bool = locked {
            guard let at = sessions[host]?.clearanceObtainedAt else { return false }
            return Date().timeIntervalSince(at) < Self.clearanceStaleSeconds
        }
        let cleared: Bool
        if !mayReplayNatively && clearanceFresh {
            cleared = true // 跳过导航；下面不重放、不记 mode，只探 B
        } else {
            cleared = await WebViewFetchChannel.shared.clearChallenge(
                warmupURL: clearTarget,
                timeout: Self.clearingTimeout,
                interactiveAfter: Self.interactiveAfter
            )
        }
        guard cleared else {
            // 通关没成：不记 degraded（degraded 只留给“N+B 都不通”）；
            // 风暴计数在 execute 的 .failed 分支里记，两次失败后进冷却。
            return .failed
        }
        // 通关成功：记一次 clearance（网络代快照进 session；mode 不在这里记，
        // 只有重放/canary 验证过才记）。
        noteClearanceObtained(host: host, generation: generation)

        if mayReplayNatively {
            // 通关后原生重放原请求——这次重放就是 canary，分类它。
            let replayRequest = await prepareNativeRequest(originalRequest, host: host, forceCookies: true)
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await nativeFetch(replayRequest)
            } catch {
                // 重放网络失败：原样抛真实错误（别拿“浏览器通道不可用”掩盖——
                // 网络断了，通关也帮不上忙）。
                throw error
            }
            let result = ChallengeClassifier.classify(
                response: response, bodyHead: Data(data.prefix(16 * 1024)),
                method: originalRequest.httpMethod ?? "GET"
            )
            switch result {
            case .ok:
                markVerified(host: host, mode: .nativeOK, generation: generation, firstPathSegment: segment)
                return .nativeOK(data, response)
            case .challenge, .probableChallenge, .forbidden:
                break // 进 B canary
            case .rateLimited(let retryAfter):
                recordBackoff(host: host, retryAfter: retryAfter)
                // 重放没证明 clearance 可用：verified 复位，别让下次
                // 以为“刚验证过”跳过 canary、直接走 N 再被挑战一次。
                locked { sessions[host]?.verified = false }
                return .failed
            case .transient:
                locked { sessions[host]?.verified = false }
                return .failed
            }
            // N 不通 → B canary（同一个 URL）。
            switch await runBrowserCanary(url: originalURL, mirrorToken: mirrorToken) {
            case .pass:
                markVerified(host: host, mode: .browserRequired, generation: generation, firstPathSegment: segment)
                return .browserOnly
            case .challenged, .forbidden:
                // C4：degraded 是站级结论，按 host 写（段写会让别的端点
                // 看不到、也让段 browserRequired 盖掉它）。
                learned.setMode(.degraded, for: host, firstPathSegment: nil)
                return .failed
            case .failed:
                return .failed
            }
        } else {
            // 不可重放的 POST：通关已做、clearance 已记，mode 不存；
            // 模块重发才是真 canary。
            if clearanceFresh {
                // 刚通关过又被挑战：B canary 探一次。通了就学 browserRequired
                //（下一轮重发直接走 B）；挑战/封禁不记 degraded（G2：这里探的
                // 是 warmup/首页 GET，不是被挑战的 POST 端点——记 degraded 会
                // 误降级 GET 还可用的站）；传输失败不记。
                switch await runBrowserCanary(url: clearTarget, mirrorToken: mirrorToken) {
                case .pass:
                    markVerified(host: host, mode: .browserRequired, generation: generation, firstPathSegment: segment)
                    return .browserOnly
                case .challenged, .forbidden:
                    return .failed
                case .failed:
                    return .failed
                }
            }
            return .clearedForReissue
        }
    }

    /// 主动重验的 canary（只给 POST 用；GET 的原请求自己就是探针）：
    /// 同 host 首页的便宜 GET。头集是现配的最小集（钉死的 UA、
    /// Accept-Language、按 URL 选出的浏览器白名单 cookie）——绝不复制
    /// 原请求的任意头（Authorization/Cookie/Host/Origin/自定义鉴权头
    /// 一律不带；warmup host 不等于被挑战 host，拿原请求的凭据去验
    /// 别的 host 是泄漏）。通了返回 true，别的都返回 false。
    private func runProactiveCanary(
        host: String,
        nativeFetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> Bool {
        let url = URL(string: "https://\(host)/")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "GET"
        if let lang = NetConstants.defaultBrowserHeaders["Accept-Language"] {
            request.setValue(lang, forHTTPHeaderField: "Accept-Language")
        }
        request = await prepareNativeRequest(request, host: host, forceCookies: true)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await nativeFetch(request)
        } catch {
            return false
        }
        switch ChallengeClassifier.classify(response: response, bodyHead: Data(data.prefix(16 * 1024)), method: "GET") {
        case .ok: return true
        default: return false
        }
    }

    /// B canary：同 URL 走浏览器 fetch（前台才行；后台直接算不通）。
    /// 三态：只有明确“浏览器通了”才 pass；挑战/封禁分别报；限流/瞬时失败/
    /// 传输失败都算 failed（什么都不存——网络断了不是墙的问题）。
    /// 注意：以前这里“不是挑战就算通”，403 的 host 也会被记成
    /// browserRequired——现在只有 .ok 才 pass。
    private func runBrowserCanary(url: URL, mirrorToken: UUID? = nil) async -> CanaryResult {
        guard isForeground else { return .failed }
        // C9：canary 也要持镜像门——它直接调 WebViewFetchChannel，共享 WK 仓
        // 里可能正躺着别的 B 操作的临时镜像 cookie；不持门，canary 会吃到
        // 别人的 session，把“借了别人 cookie 才通”记成 browserRequired。
        // 嵌套进 B 操作时沿用外层的 token（同 token 重入，不排队、不死锁）；
        // 外面没持门时现领一个新 token。拿不到门（被取消）算 canary 失败，
        // 不记 mode——revalidateShared 随后按取消退出。
        let token = mirrorToken ?? UUID()
        do {
            try await mirrorGate.acquire(token: token)
        } catch {
            return .failed
        }
        defer { mirrorGate.release(token: token) }
        do {
            // C7：canary 必须真正走浏览器——fetchOnce 的原生快路径会先试 N，
            // 快路径通了就直接返回，canary 会把“原生通了”记成 browserRequired。
            // skipNativeFastPath 让这次 fetch 只走 WebView 路。
            let result = try await WebViewFetchChannel.shared.fetch(url: url, method: "GET", headers: [:], body: nil, timeout: 12, skipNativeFastPath: true)
            let bClass = ChallengeClassifier.classify(
                response: HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers),
                bodyHead: Data(result.data.prefix(16 * 1024)),
                method: "GET"
            )
            switch bClass {
            case .ok: return .pass
            case .challenge, .probableChallenge: return .challenged
            case .forbidden: return .forbidden
            case .rateLimited, .transient: return .failed
            }
        } catch {
            return .failed
        }
    }

    // MARK: - 会话状态

    private func session(for host: String, topLevelSite: String?) -> CFHostSession {
        locked {
            if let existing = sessions[host] { return existing }
            let key = CFSessionKey(
                origin: host,
                topLevelSite: topLevelSite ?? host,
                userAgentProfile: "iphone",
                networkGeneration: networkGeneration
            )
            let created = CFHostSession(key: key, lastClearanceAt: nil, verified: false, clearanceObtainedAt: nil, verifiedGeneration: -1)
            sessions[host] = created
            return created
        }
    }

    private func needsRevalidation(host: String) -> Bool {
        let learnedMode = mode(for: host)
        return locked {
            guard let session = sessions[host] else {
                // 冷启动：没有会话记录，但 mode 是 nativeOK（上次启动学到的），
                // clearance 没验过——算需要重验（否则“无会话即不验”会让
                // 会话键/网络代设计成死数据）。
                return learnedMode == .nativeOK
            }
            if !session.verified { return true }
            if let last = session.lastClearanceAt,
               Date().timeIntervalSince(last) > Self.clearanceStaleSeconds {
                return true
            }
            return false
        }
    }

    /// 记一次验证通过（学习模式 + 会话 verified）。`generation` 是重验开始
    /// 时抓的网络代：与当前代对不上就不记（旧网络代的重验不许给新代背书——
    /// 网络切了，旧代的 canary/通关不能证明新网能用）。
    private func markVerified(host: String, mode: CFLearnedMode, generation: Int, firstPathSegment: String? = nil) {
        // 作用域（C4）：只有 browserRequired 按 host + 首段记；nativeOK 和
        // degraded 是站级结论，按 host 写（段写会让别的端点看不到 nativeOK，
        // needsRevalidation 只查 host 键；段 degraded 也盖不住整站）。
        // 段级旧条目由 setMode 在写站级结论时一并清掉。
        let segmentForWrite: String? = (mode == .browserRequired) ? firstPathSegment : nil
        // 检查 + 提交必须相对 noteNetworkChange 原子（C2）：守卫在锁外时，
        // 旧代重验通过守卫后、写学习模式前换网，会把旧网结论写成新网的。
        // 锁顺序固定为协调器锁 → 学习库锁（学习库从不反向拿协调器锁）。
        locked {
            guard generation == networkGeneration else { return }
            learned.setMode(mode, for: host, firstPathSegment: segmentForWrite)
            sessions[host]?.lastClearanceAt = Date()
            sessions[host]?.verified = true
            sessions[host]?.verifiedGeneration = generation
            sessions[host]?.key.networkGeneration = generation
        }
    }

    /// 通关成功后记一次 clearance（网络代快照进 session；mode 不在这里记，
    /// 只有重放/canary 验证过才记）。网络代变了就不记（旧网拿到的
    /// clearance 不能给新网背书——clearance 是 IP 绑定的）。
    private func noteClearanceObtained(host: String, generation: Int) {
        locked {
            guard generation == networkGeneration else { return }
            if sessions[host] == nil {
                sessions[host] = CFHostSession(
                    key: CFSessionKey(origin: host, topLevelSite: host, userAgentProfile: "iphone", networkGeneration: generation),
                    lastClearanceAt: Date(), verified: true, clearanceObtainedAt: Date(), verifiedGeneration: generation
                )
            } else {
                sessions[host]?.lastClearanceAt = Date()
                sessions[host]?.verified = true
                sessions[host]?.clearanceObtainedAt = Date()
                sessions[host]?.verifiedGeneration = generation
                sessions[host]?.key.networkGeneration = generation
            }
        }
    }

    /// 429 退避：按 host 记 backoffUntil（Retry-After，上限 60 秒），
    /// 退避期内 GET/HEAD 不再烧 N（见 execute 的短路）。
    private func recordBackoff(host: String, retryAfter: TimeInterval?) {
        let seconds = min(max(retryAfter ?? 10, 0), 60)
        locked { backoffUntil[host] = Date().addingTimeInterval(seconds) }
    }

    // MARK: - Cookie 归属

    /// N 请求出厂：钉死 UA + 合并 cookie（模块头优先；原生 jar 次之；
    /// 浏览器白名单补位——只在该 host 有学习结论、或刚通关、或调用方
    /// 强制时才读浏览器仓；没被挑战过的 host 不花这个钱）。
    /// UA 钉死：clearance 是 UA 绑定的，WebView 的 customUserAgent 就是
    /// NetConstants.iPhoneUserAgent；原生复用 clearance 必须用同一个 UA，
    /// 否则 cf_clearance 不认。
    /// Cookie 合并注意：请求一旦显式带 Cookie 头，URLSession 不再自动附加
    /// jar 里的 cookie——所以 jar 的份必须在这里显式并进来，否则一设头
    /// 就把 jar 的 cookie 全丢了（原生 Set-Cookie 轮换也靠这条回流）。
    private func prepareNativeRequest(_ request: URLRequest, host: String, forceCookies: Bool) async -> URLRequest {
        guard let url = request.url else { return request }
        let segment = Self.firstPathSegment(of: url)
        let mode = self.mode(for: host, firstPathSegment: segment)
        let hasClearance = locked { sessions[host]?.clearanceObtainedAt != nil }
        guard forceCookies || mode != .unknown || hasClearance else { return request }
        var copy = request
        copy.setValue(NetConstants.iPhoneUserAgent, forHTTPHeaderField: "User-Agent")
        // 三路合并（按记录合，不压扁丢作用域——C5）：
        //   ① 模块头（调用方自己的，优先）；② 原生 jar（按 URL 过滤过作用域，
        //   含原生 Set-Cookie 轮换的新值）；③ 浏览器白名单（通关刚拿到的）。
        //   同名不同作用域（domain/path 不同）是不同的 cookie，都适用时都要发；
        //   冲突只在同名同作用域时按新鲜度取舍（白名单名 jar 和浏览器各有一份时
        //   比新鲜度：expiresDate 晚的赢；有一方没过期时间时浏览器赢——
        //   它是通关现铸的）。
        let moduleCookies = parseCookieHeader(request.value(forHTTPHeaderField: "Cookie"))
        let jarCookies = DiagnosticHTTPClient.shared.nativeCookies(for: url)
        let browserCookies = await browserAllowlistedCookies(for: url)
        var records: [HTTPCookie] = browserCookies
        for cookie in jarCookies {
            if let idx = records.firstIndex(where: { Self.isSameCookieScope($0, cookie) }) {
                // 同名同作用域：浏览器那份更新鲜才留它，否则 jar 的赢。
                if Self.isAllowlistedCookieName(cookie.name),
                   Self.isFresherCookie(records[idx], than: cookie) {
                    continue
                }
                records[idx] = cookie
            } else {
                records.append(cookie)
            }
        }
        // 模块头按名优先：同名记录不管作用域一律去掉，以模块头的值为准。
        let moduleNames = Set(moduleCookies.keys)
        records.removeAll { moduleNames.contains($0.name) }
        // 拼头：模块头在前；记录按路径长短排序（RFC 6265 §5.4：长路径在前），
        // 同名多作用域的都发。
        var pairs: [String] = moduleCookies.map { "\($0.key)=\($0.value)" }
        pairs += records
            .sorted { $0.path.count > $1.path.count }
            .map { "\($0.name)=\($0.value)" }
        if !pairs.isEmpty {
            copy.setValue(pairs.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        return copy
    }

    /// 两份同名 cookie 比新鲜度：都有过期时间时晚的赢；有一方没过期时间
    /// （session cookie）时浏览器那份赢（通关现铸的）。
    private static func isFresherCookie(_ browser: HTTPCookie, than jar: HTTPCookie) -> Bool {
        guard let bExp = browser.expiresDate, let jExp = jar.expiresDate else { return true }
        return bExp > jExp
    }

    /// 读浏览器 store（WKWebsiteDataStore.default()——WebView 通道同款）
    /// 里该 URL 能用的白名单 cookie（cf_clearance、__cf_bm、cf_chl_*，
    /// 未过期）。作用域按请求 URL 全校验：domain、path 前缀、Secure
    /// （http URL 不带 Secure cookie）——只按 domain 认会把 /challenge/
    /// 的 cookie 发到 /api/、把 Secure 的发到 http。
    /// 同名不同 path/domain 的 cookie 是不同的 cookie：这里返回 [HTTPCookie]
    /// 原记录，拼 Cookie 头是调用方的事，别在半路压扁成 [String: String]。
    /// 读口是 iOS 17 的 async `allCookies()`（`getAllCookies()` 是回调式，
    /// 不能直接 await——Claude 审出的编译 bug）。
    private func browserAllowlistedCookies(for url: URL) async -> [HTTPCookie] {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        guard let host = url.host?.lowercased(), !host.isEmpty else { return [] }
        let scheme = url.scheme?.lowercased()
        let requestPath = url.path.isEmpty ? "/" : url.path
        let now = Date()
        return all.filter { cookie in
            guard Self.isAllowlistedCookieName(cookie.name) else { return false }
            if let expires = cookie.expiresDate, expires <= now { return false }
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
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            return Self.cookiePathMatches(cookiePath: cookiePath, requestPath: requestPath)
        }
    }

    /// RFC 6265 §5.1.4：请求路径等于 cookie 路径，或 cookie 路径是请求
    /// 路径的目录前缀（后跟 "/"），或 cookie 路径以 "/" 结尾且是前缀。
    /// （WebViewFetchChannel.cookiesForHost 同款判定，搬过来保持一致。）
    private static func cookiePathMatches(cookiePath: String, requestPath: String) -> Bool {
        if requestPath == cookiePath { return true }
        if cookiePath.hasSuffix("/"), requestPath.hasPrefix(cookiePath) { return true }
        if requestPath.hasPrefix(cookiePath + "/") { return true }
        return false
    }

    /// 两条 cookie 记录是不是同一身份（同名 + 同域 + 同路径）：
    /// 域前导 "." 不计（".example.com" 与 "example.com" 同域）。
    /// 同名不同身份是不同的 cookie，合并时不能互相覆盖（C5）。
    private static func isSameCookieScope(_ a: HTTPCookie, _ b: HTTPCookie) -> Bool {
        guard a.name == b.name, a.path == b.path else { return false }
        let da = a.domain.lowercased()
        let db = b.domain.lowercased()
        let ba = da.hasPrefix(".") ? String(da.dropFirst()) : da
        let bb = db.hasPrefix(".") ? String(db.dropFirst()) : db
        return ba == bb
    }

    /// cookie 身份键：名 + 域 + 路径（快照/恢复时认身份，不认值）。
    private static func cookieIdentity(_ cookie: HTTPCookie) -> String {
        let domain = cookie.domain.lowercased()
        let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        return cookie.name + "\u{0}" + bare + "\u{0}" + cookie.path
    }

    /// 一次镜像操作的记录（C1 修 round 2）：实际写进仓的 cookie +
    /// 镜像前同身份已有的 cookie——setCookie 会覆盖同身份的既有 cookie，
    /// 完事只删不恢复会把别人先有的会话 cookie 永久抹掉，所以快照下来恢复。
    private struct MirroredCookieBatch {
        var mirrored: [HTTPCookie] = []
        var preexisting: [HTTPCookie] = []
    }

    /// 进浏览器前：把该 URL 能用的 cookie 镜像进浏览器仓（让浏览器 fetch
    /// 能带上模块的 session）。镜像是临时的：fetch 完恢复原状，不留在共享仓里。
    /// 作用域按真实数据走：① 原生 jar 的 HTTPCookie 自带 domain/path/Secure，
    /// 原样进仓；② 模块头里自带、jar 里没有的（模块写死的 session），没有
    /// 作用域元数据，只能按请求 URL 现拼——domain=host、path=请求路径所在
    /// 目录、Secure 随 scheme（不再像以前那样一律 path "/"）。
    /// 优先级与 prepareNativeRequest 一致：模块头 > 原生 jar（C1：以前这里
    /// jar 同名就压制模块头，与“模块头优先”自相矛盾）。
    /// 白名单名（cf_clearance/__cf_bm/cf_chl_*）不镜像：浏览器仓里的 clearance
    /// 是权威，模块头里 stale 的那份不许覆盖好的。
    /// 返回镜像批次，调用方在 fetch 完后调 restoreMirroredCookies 恢复。
    private func mirrorCookiesIntoBrowser(for url: URL, request: URLRequest) async -> MirroredCookieBatch {
        let store = WKWebsiteDataStore.default().httpCookieStore
        // 先快照：同身份已有的 cookie 记下来，完事恢复（C1）。
        let before = await store.allCookies()
        var preexistingByIdentity: [String: HTTPCookie] = [:]
        for cookie in before {
            preexistingByIdentity[Self.cookieIdentity(cookie)] = cookie
        }
        var batch = MirroredCookieBatch()
        func notePreexisting(_ cookie: HTTPCookie) {
            let id = Self.cookieIdentity(cookie)
            if batch.preexisting.first(where: { Self.cookieIdentity($0) == id }) == nil,
               let old = preexistingByIdentity[id] {
                batch.preexisting.append(old)
            }
        }
        let headerCookies = parseCookieHeader(request.value(forHTTPHeaderField: "Cookie"))
        let headerNames = Set(headerCookies.keys)
        let jarCookies = DiagnosticHTTPClient.shared.nativeCookies(for: url)
        for cookie in jarCookies
        where !Self.isAllowlistedCookieName(cookie.name) && !headerNames.contains(cookie.name) {
            notePreexisting(cookie)
            await store.setCookie(cookie)
            batch.mirrored.append(cookie)
        }
        guard let host = url.host, !host.isEmpty else { return batch }
        let dirPath = Self.cookieDirectoryPath(for: url)
        for (name, value) in headerCookies where !Self.isAllowlistedCookieName(name) {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: host,
                .path: dirPath,
            ]
            if url.scheme?.lowercased() == "https" {
                props[.secure] = true
            }
            guard let cookie = HTTPCookie(properties: props) else { continue }
            notePreexisting(cookie)
            await store.setCookie(cookie)
            batch.mirrored.append(cookie)
        }
        return batch
    }

    /// 恢复镜像：删掉本次写进的，再把镜像前已有的逐个写回（C1）。
    /// 只删本次镜像过的身份——没动过的 cookie 一概不碰。
    private func restoreMirroredCookies(_ batch: MirroredCookieBatch) async {
        guard !batch.mirrored.isEmpty else { return }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in batch.mirrored {
            await store.deleteCookie(cookie)
        }
        for cookie in batch.preexisting {
            await store.setCookie(cookie)
        }
    }

    private static func cookieDirectoryPath(for url: URL) -> String {
        let path = url.path.isEmpty ? "/" : url.path
        guard path != "/" else { return "/" }
        if path.hasSuffix("/") { return path }
        guard let slash = path.lastIndex(of: "/") else { return "/" }
        let dir = String(path[...slash])
        return dir.isEmpty ? "/" : dir
    }

    private static func isAllowlistedCookieName(_ name: String) -> Bool {
        cookieAllowlist.contains(name) || name.hasPrefix(cookieAllowlistPrefix)
    }

    /// 解析 "a=1; b=2"（值里可含 "="，只按第一个 "=" 切；调用方优先）。
    private func parseCookieHeader(_ header: String?) -> [String: String] {
        guard let header, !header.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for part in header.split(separator: ";") {
            let piece = part.trimmingCharacters(in: .whitespaces)
            guard let eq = piece.firstIndex(of: "=") else { continue }
            let name = String(piece[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(piece[piece.index(after: eq)...])
            if !name.isEmpty { out[name] = value }
        }
        return out
    }

    // MARK: - 前台 / 开关

    /// 只有 .background 算后台；.inactive 是转场瞬间（弹系统框/切控制中心），
    /// 按前台处理，别在这种瞬间把请求打断。
    /// applicationState 只能主线程读（Main Thread Checker，Swift 6 下是错），
    /// 协调器在任意 executor 上跑——用通知缓存一个锁保护的 Bool，默认 true
    /// （绝大多数调用都在前台；后台启动的极少数情况下，初值可能不准，
    /// 但后台挑战本来就直接抛 retryAfterClearance，不会因此弹 UI）。
    private var isForeground: Bool {
        locked { foregroundCached }
    }

    private static var isDisabled: Bool {
        UserDefaults.standard.bool(forKey: disabledDefaultsKey)
    }

    /// 锁内同步执行一段闭包并返回结果（省得每次写 lock/defer）。
    /// 不用 NSLock.withLock：标准库是否提供它随工具链版本而变，
    /// 自己类里的方法零冲突风险。
    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// B 通道镜像 cookie 的可重入异步串行门（C1 修 round 2）。
/// 两个并发 B 操作共用默认 WK 仓：先镜像的会被后镜像的同名 cookie 盖掉、
/// 清理时互相删——整个 mirror→fetch→restore 段必须串行。
/// 同一逻辑操作内允许重入（B 里被挑战 → 通关 → 再走 B 是嵌套调用）：
/// 外层调用生成一个 token 带下去，重入时 token 对得上直接进，不排队。
/// 等待可取消：取消的等候者从队列摘掉并被唤醒（resume false），不留僵尸；
/// 转交后才发现已取消的，把门还回去再按取消退出，别把门卡死。
private final class CFBrowserMirrorGate {
    private let lock = NSLock()
    private var holder: UUID?
    private var depth = 0
    private var waiters: [(token: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    /// 取门（可取消）。同一 token 重入时直接进。
    func acquire(token: UUID) async throws {
        while true {
            lock.lock()
            if holder == nil {
                holder = token
                depth = 1
                lock.unlock()
                return
            }
            if holder == token {
                depth += 1
                lock.unlock()
                return
            }
            // 排队等门：挂起后由 release 转交（resume true）或取消摘掉（resume false）。
            let handedOver = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        // 进来时已经取消了：不等门，直接唤醒自己为 false。
                        lock.unlock()
                        cont.resume(returning: false)
                    } else {
                        waiters.append((token: token, continuation: cont))
                        lock.unlock()
                    }
                }
            } onCancel: {
                lock.lock()
                if let idx = waiters.firstIndex(where: { $0.token == token }) {
                    let waiter = waiters.remove(at: idx)
                    lock.unlock()
                    waiter.continuation.resume(returning: false)
                } else {
                    lock.unlock()
                }
            }
            if handedOver {
                // 转交后才发现已取消：把门还回去再按取消退出，别把门卡死。
                if Task.isCancelled {
                    release(token: token)
                    throw CancellationError()
                }
                return
            }
            // 被取消摘掉：按取消退出（不循环重试——取消不是瞬时状态）。
            try Task.checkCancellation()
        }
    }

    /// 还门。depth 归零时转交给队首等候者（holder 先改成它的 token 再唤醒，
    /// 避免第三者插队）。
    func release(token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard holder == token else { return }
        depth -= 1
        guard depth == 0 else { return }
        if let next = waiters.first {
            waiters.removeFirst()
            holder = next.token
            depth = 1
            next.continuation.resume(returning: true)
        } else {
            holder = nil
        }
    }
}

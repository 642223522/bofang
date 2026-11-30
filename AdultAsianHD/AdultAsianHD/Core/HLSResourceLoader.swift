import AVFoundation
import Foundation

/// HLS 资源加载拦截器（Fix A3）：AVAssetResourceLoaderDelegate。
///
/// 关键修正（Claude + ChatGPT 两轮证据）：AVPlayer 只把 playlist（m3u8）和 key
/// 的请求交给 AVAssetResourceLoaderDelegate，.ts 分片请求不经过 delegate、
/// 直接由 AVPlayer 发起。所以本拦截器只负责 playlist + key，不要写成能拦分片的样子：
/// 播单改写时 key URI 改 scheme（走拦截器），分片/init 行一律改成绝对 https
/// （AVPlayer 直接拉）；分片也需要头时拦截器覆盖不了，会报 -12881，
/// 由上层检测到后回退 hls.js，再往后是回环代理（LoopbackProxyServer，
/// 梯子 D → P → J 里的一级，见 Playback.markFailed）。
/// 探针已证实三站的分片不要头（黄果 .ts 无头也 206），所以黄果仍可用拦截器。
///
/// 拦截器不“解密”：只负责把 key 字节喂给 AVPlayer（重写 EXT-X-KEY URI、
/// 用 URLSession 取回密钥字节），解密是 AVPlayer 自己做的。
/// 密钥缓存按 key URI 计：同一 URI 只拉一次；密钥轮换即换新 URI，旧缓存自然失效。
/// AVContentKeySession 只针对 FairPlay，不适用于普通 AES-128；
/// 遇到 skd://（FairPlay）直接明确报错，不要硬上。SAMPLE-AES 与 FairPlay 不走同一路径。
///
/// 把要播的 m3u8 URL 的 scheme 换成 hlsloader://（http 则换成 hlsloader-http://）
/// 建 AVURLAsset，delegate 里换回 https/http，用 URLSession 代发播单/密钥，
/// 带 iPhone UA + Referer + Cookie + 模块自定义头。
/// - 302 跨域重定向：代发请求走 DiagnosticHTTPClient，它的 PerRequestDelegate
///   在重定向请求上把自定义头补回去（同源才保留凭据头）。
/// - 相对路径 key URI：按播单所在 URL 解析成绝对路径并改 scheme；相对路径分片 URI：
///   同样解析成绝对路径，但保持 https（见上）。
/// - 密钥 403/401：先重拉一次播单（签名可能已刷新），用刷新后播单里的新 key URI
///   再拉一次密钥；仍失败再调 onKeyAuthFailed 触发一次 loadResource 重铸，
///   重铸也失败才由上层报失败切线，不循环。
/// - 预检（PlaybackPreflight）：拦截器第一次拉 playlist 的结果本身就是预检
///   （直接用、不丢弃；一次性 URL 不做额外 GET，额外 GET 会消费一次性 token），
///   见 preflightPlaylistStatusCode / preflightPlaylistIsM3U8；
///   另用 errorLog/accessLog 被动诊断（CustomPlayerController 的采样）。
/// - DEBUG 下只记密钥 URL 的 host、状态码、字节数，不记完整签名值。
final class HLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate {

    static let loaderScheme = "hlsloader"
    static let loaderSchemeHTTP = "hlsloader-http"

    /// https/http → 自定义 scheme（建 AVURLAsset 用）。
    static func loaderURL(for url: URL) -> URL {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if comps?.scheme == "https" {
            comps?.scheme = loaderScheme
        } else if comps?.scheme == "http" {
            comps?.scheme = loaderSchemeHTTP
        }
        return comps?.url ?? url
    }

    /// 自定义 scheme → 原 https/http（代发请求用）。
    static func originalURL(for url: URL) -> URL {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if comps?.scheme == loaderScheme {
            comps?.scheme = "https"
        } else if comps?.scheme == loaderSchemeHTTP {
            comps?.scheme = "http"
        }
        return comps?.url ?? url
    }

    /// 密钥 403/401 且播单重拉+重铸都失败后，上层触发一次 loadResource 重铸；
    /// 返回 true 表示已开始重铸（本请求按失败收尾，等新线路接手），false 表示无重铸可用。
    var onKeyAuthFailed: (@Sendable () async -> Bool)?

    /// 播单里见到了 skd://（FairPlay）：拦截器处理不了，上层据此报明确错误。
    /// 锁保护的读写：后台 Task 写（setFairPlayFlag）、主线程读（Playback /
    /// CustomPlayerView），旧 private(set) var 是只锁写不锁读的数据竞争（P1-4）。
    private var _encounteredFairPlay = false
    var encounteredFairPlay: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _encounteredFairPlay
    }

    /// delegate 回调跑的队列（AVAssetResourceLoader.setDelegate 用）。
    let delegateQueue = DispatchQueue(label: "com.liudehen.xiaoshipin.hlsloader", qos: .userInitiated)

    private let allHeaders: [String: String]

    /// item 7③：按 host 分流的开关与快照（建 loader 时一次定型，播中不改）。
    /// splitEnabled：2026-11-29 起全站开（门控已过，白名单已删）；关时
    /// 走旧路（分片绝对 https 直连）。
    /// needsProxyHeaders：这条线要不要凭据头（Referer/UA/Cookie 任一非空）；
    /// hasOneTimeToken：播单 URL 是一次性 token（签了名、现取现铸）。
    /// forcedProxyHosts：本次会话已判死直连、强制走代理的 host（ViewModel
    /// 的 proxyForcedHosts 快照；只加不减——棘轮只降不升）。
    private let splitEnabled: Bool
    private let needsProxyHeaders: Bool
    private let hasOneTimeToken: Bool
    private let forcedProxyHosts: Set<String>
    private let cookieScope: String?
    private let playlistCache: PlaylistTextCache?
    /// 按 host 的分流判决（建 item 时一次算完，播中只读不写）：
    /// host 小写 → 该 host 的分片走代理（true）还是直连（false）。
    /// 只在 splitEnabled 时算；append-only，播单里每出现一个新 host
    /// 就补一条（变体播单后到也一样）。
    private var hostSplitDecisions: [String: Bool] = [:]
    /// 分片代理服务器（splitEnabled 且任一 host 判代理时才建；loader 拥有，
    /// deinit 时停——不碰 releaseProxy 的调用点）。key 是上游 URL，
    /// 同一上游只铸一个 token（一次性 token 铁律：同 token 多次复用）。
    private var segmentProxy: LoopbackProxyServer?
    private var segmentProxyReady = false
    /// F25：分片代理的单飞启动任务——并发 handle 共用一次启动 + 就绪等待，
    /// 不再各建各的。建任务时赋值，启动完成后也不清（loader 生命周期内
    /// 只启动一次；启动失败时 segmentProxyReady=false，segmentURL 按
    /// host 分类决定回落）。
    private var segmentProxyStartupTask: Task<Bool, Never>?
    /// 按 host 的分类结果（与 hostSplitDecisions 同批写入）：segmentURL
    /// 的 fail closed 回落用（干净 host 才直连）。
    private var hostClassifications: [String: HostClass] = [:]
    /// F26：线的 Cookie 只播进模块仓一次（首个入口 URL 定下来时）。
    private var didSeedLineCookie = false
    /// item 5 B-tier：代理层 403 刷新回调（ViewModel 的 proxyRefreshHandler）。
    /// loader 只把它透传给自己建的分片代理（ensureSegmentProxyIfNeeded）。
    private let refreshHandler: ((URL, Int?) async -> URL?)?
    /// item 14：首帧区间缓存（MP4 单文件经拦截器时，预取的 moov/首关键帧
    /// 区间存在这里；handle() 里完整覆盖 + 已知总长的 Range 直接回填）。
    private let rangeCache = RangeIntervalCache()
    /// 已预取过的入口 MP4 上游 URL（每视频一次；去重键是原始 URL 字符串）。
    private var prefetchedMP4URLs: Set<String> = []
    /// 首帧预取任务（deinit 时取消；同一 loader 一次只跑一个预取）。
    private var prefetchTask: Task<Void, Never>?
    /// 已跑完的预取 URL（成功或失败都记；handle() 的预算单飞等它——
    /// 预取任务本身没有“已完成”标志，靠这张表判断）。
    private var prefetchCompletedURLs: Set<String> = []
    /// MP4 修复 H3：预算账本（per-URL 请求计数与连续 403）。
    /// 与 R9-1 的失败证据重置分开记——handle() 入口的 clearFailure 清的是
    /// “本次尝试的失败证据”，这本账是“该 URL 历史上实际发了几次请求、
    /// 连着几次 403”，不清零（清了就数不出预算烧完）。
    private var _budgetLedger: [String: (requestsIssued: Int, consecutive403: Int)] = [:]
    /// MP4 修复 H3：起源进展信号——本次 loader 经 fetch() 成功取回的
    /// 2xx 字节累计（只记推进启动工作的字节：本 loader 的 fetch 全是
    /// 启动相关取回——头/moov/首样本/播单/密钥）与最近一次 2xx 取回的时间。
    /// 看门狗与起播进度用；403 的错误体不算进展（不推进启动工作）。
    private var _originBytesReceived: Int64 = 0
    private var _lastOriginByteAt: Date?
    /// MP4 修复 H4：预取算出的 moov 范围（按入口 URL 记；head walk 或
    /// 尾部渐进发现定下来后记）。看门狗的剩余 moov 字节从这里算。
    private var _moovRangeForURL: [String: Range<Int>] = [:]
    /// F1：预取算出的首关键帧范围（按入口 URL 记；moov 解析出 keyRange 后记）。
    /// waitForPrefetchCoverage 据此判断某媒体 range 是不是预取会取的首关键帧。
    private var _prefetchKeyRangeForURL: [String: Range<Int>] = [:]
    /// F1：预取当前步（0=头，1=moov，2=首关键帧，3=完成）：waitForPrefetchCoverage
    /// 据此判断某 range 是否还可能由预取取到（步已过则不等）。
    private var _prefetchStep: [String: Int] = [:]
    /// F1：预取在途的区间（按入口 URL 记）：某段正在被预取取回时，handle()
    /// 的同 range 请求等它，不重复取。
    private var _inflightPrefetchRanges: [String: [Range<Int>]] = [:]
    /// F2：在途 fetch() 计数——看门狗的空闲规则认它（有在途取回时不判空闲死；
    /// 上限仍是 bound）。fetch() 是 loader 全部上游取回的 choke 点。
    private var _liveFetchCount = 0
    /// F16：loader 已死（cancelAllPending 置位）：死后 handle()/fetch() 不再发
    /// 上游请求——旧 item 在重铸完成前还挂着，AVPlayer 重试循环会一直调
    /// handle()，不拦就会在重铸窗口里继续烧预算。loader 是每线新建的，
    /// 死标记随 loader 丢弃，不用复位。
    private var _dead = false
    /// 入口 URL（第一次 handle 的 URL）：只有入口本身是 MP4 单文件时才预取，
    /// 分片/密钥进来不预取（分片正常不走 delegate，来了也是兜底）。
    private var entryURL: URL?

    private let stateLock = NSLock()
    private var keyCache: [String: Data] = [:]
    private var knownKeyURLs: Set<String> = []
    private var playlistURL: URL?
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// 本次拦截器实际代发的请求账本（播单/密钥/分片）：(URL, 上游状态码, 种类)。
    /// 终局时由 ViewModel 取快照、合并进账本（期望 vs 实际对账用）。
    /// 只记 URL 与状态码；账本只存 host + 路径模板哈希，不记 token/Cookie（见 PlaybackLedger）。
    private var requestBook: [(url: String, statusCode: Int?, kind: String)] = []

    /// 本次实际代发的请求快照（线程安全）。终局时由 ViewModel 取。
    func requestBookSnapshot() -> [(url: String, statusCode: Int?, kind: String)] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return requestBook
    }

    /// F7/F8：该 URL 是否已烧完预算。两条任一即烧：
    /// ① 连续 2 次 403；② limit=N（0 < N ≤ 16 的数值，见 budgetLimit）且
    /// 已发请求数 ≥ N 且见过至少 1 次 403——健康路径恰好用 N 次（头+moov+
    /// 首媒体），第 N+1 次 403 就是预算烧完，不必等第二次 403。
    func isBurned(url: URL) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let entry = _budgetLedger[url.absoluteString] else { return false }
        if entry.consecutive403 >= 2 { return true }
        if let limit = Self.budgetLimit(for: url),
           entry.requestsIssued >= limit, entry.consecutive403 >= 1 { return true }
        return false
    }

    /// F8：预算 URL 的 limit 值——签名里 limit=N 且 0 < N ≤ 16 的数值才算。
    /// 节流值/分页（如 limit=50）与非数值 limit 不算预算：误伤的 URL 会
    /// 失去重定向、重试与 DoH。VJAV 的 ahcdn 签名是 limit=3，在范围内。
    /// F7 的 requestsIssued ≥ limit 判烧也用它。
    static func budgetLimit(for url: URL) -> Int? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        for item in items where item.name == "limit" {
            if let raw = item.value, let n = Int(raw), n > 0, n <= 16 { return n }
        }
        return nil
    }

    /// MP4 修复 H3：预算 URL——签名里带 limit= 参数的媒体 URL（如 VJAV 的
    /// ahcdn 签名，只许 N 次请求）。这类 URL 的每次真实 HTTP 请求都烧预算。
    static func isBudgetURL(_ url: URL) -> Bool {
        budgetLimit(for: url) != nil
    }

    /// F1/F6：预取算出的 moov 范围（线程安全读；nil = 还没定位）。
    func moovRange(for url: URL) -> Range<Int>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _moovRangeForURL[url.absoluteString]
    }

    /// F2：是否有在途的上游取回（线程安全读）。看门狗的空闲规则用。
    var hasLiveFetch: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _liveFetchCount > 0
    }

    /// F16：loader 是否已死（线程安全读）。
    var isDead: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _dead
    }

    // MARK: - F1 预取状态同步 helper（async 里不直接调 stateLock.lock()，
    // Swift 6 下 NSLock 在异步上下文不可用；包一层同步函数）

    /// 预取是否已为该 URL 启动过（去重表里有）。
    private func hasPrefetch(_ key: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return prefetchedMP4URLs.contains(key)
    }

    /// 预取是否已跑完（成功或失败都记）。
    private func isPrefetchCompleted(_ key: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return prefetchCompletedURLs.contains(key)
    }

    /// 记一笔预取已跑完。
    private func markPrefetchCompleted(_ key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        prefetchCompletedURLs.insert(key)
    }

    /// 预取当前步（0=头，1=moov，2=首关键帧，3=完成；未知=0）。
    private func prefetchStep(for key: String) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _prefetchStep[key] ?? 0
    }

    private func setPrefetchStep(_ step: Int, for key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _prefetchStep[key] = step
    }

    /// 预取算出的首关键帧范围（nil = 还没算出来）。
    private func prefetchKeyRange(for key: String) -> Range<Int>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _prefetchKeyRangeForURL[key]
    }

    private func setPrefetchKeyRange(_ range: Range<Int>?, for key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _prefetchKeyRangeForURL[key] = range
    }

    /// 记一笔在途预取区间。
    private func markPrefetchRangeInflight(key: String, range: Range<Int>) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _inflightPrefetchRanges[key, default: []].append(range)
    }

    /// 销一笔在途预取区间。
    private func unmarkPrefetchRangeInflight(key: String, range: Range<Int>) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _inflightPrefetchRanges[key]?.removeAll { $0 == range }
        if _inflightPrefetchRanges[key]?.isEmpty == true {
            _inflightPrefetchRanges[key] = nil
        }
    }

    /// 是否有在途预取区间与该 range 重叠。
    private func prefetchInflightOverlaps(key: String, range: Range<Int>) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let list = _inflightPrefetchRanges[key] else { return false }
        return list.contains { $0.overlaps(range) }
    }

    /// MP4 修复 H3：起源进展信号（线程安全读）——本次 loader 经 fetch()
    /// 成功取回的 2xx 字节累计与最近一次 2xx 取回的时间。
    var originBytesReceived: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _originBytesReceived
    }
    var lastOriginByteAt: Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastOriginByteAt
    }

    /// MP4 修复 H4：起播还差多少 moov 字节（nil = 不知道——moov 还没定位
    /// 或不是预取线）。看门狗的自适应上限用它。
    /// F19：先读 range、放锁、再调 rangeCache.cachedBytes——拿着 stateLock
    /// 调另一个锁的对象有锁序风险。
    func remainingMoovBytes(for url: URL) -> Int? {
        stateLock.lock()
        let range = _moovRangeForURL[url.absoluteString]
        stateLock.unlock()
        guard let range else { return nil }
        let cached = rangeCache.cachedBytes(url: url.absoluteString, range: range)
        return max(0, range.count - cached)
    }

    /// MP4 修复 H6：该 URL 已知的总文件长（预取从 Content-Range / Content-Length
    /// 学到；nil = 还不知道）。DetailView 的起播进度“x MB / y MB”用。
    /// F21：返回 Int64?——调用方 loadingProgressTotalBytes 是 Int64?，
    /// Int? 赋给 Int64? 不隐式转换（构建 #108 的编译错就是它）。
    func cachedTotalLength(for url: URL) -> Int64? {
        rangeCache.totalLength(for: url.absoluteString).map { Int64($0) }
    }

    /// MP4 修复 H4：取消全部在途任务（预取 + 全部 handle 任务）。
    /// 看门狗判死线时调——旧请求的晚到回调不能再写回新线（generation 守卫
    /// 是第二道，这里是第一道）。分片代理不归这里管（loader 拥有，deinit 才停）。
    /// F16：同时置 _dead——旧 item 在重铸完成前还挂着，AVPlayer 重试循环
    /// 会一直调 handle()，死后 handle()/fetch() 直接以 cancelled 收尾，
    /// 不再发上游请求（重铸窗口里继续烧预算就没意义了）。
    func cancelAllPending() {
        stateLock.lock()
        let pending = Array(tasks.values)
        let prefetch = prefetchTask
        _dead = true
        stateLock.unlock()
        for task in pending { task.cancel() }
        prefetch?.cancel()
    }

    /// MP4 修复 H3：记一次预算取回（只在拿到响应时记；传输层抛错不记——
    /// 请求可能没到源站，记了会虚烧预算）。
    /// F7：consecutive403 的语义是“连续两次 403”——任何非 403 的 HTTP
    /// 响应（404/401/3xx/5xx/2xx）都清零；nil（没收到 HTTP 响应，如传输
    /// 层失败）不算一次 HTTP 结果，不清。
    private func recordBudgetFetch(url: URL, statusCode: Int?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        var entry = _budgetLedger[url.absoluteString] ?? (requestsIssued: 0, consecutive403: 0)
        entry.requestsIssued += 1
        if statusCode == 403 {
            entry.consecutive403 += 1
        } else if statusCode != nil {
            entry.consecutive403 = 0
        }
        _budgetLedger[url.absoluteString] = entry
    }

    /// MP4 修复 H3：记一次成功的 2xx 取回（起源进展信号）。
    private func noteOriginBytes(_ count: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _originBytesReceived += Int64(count)
        _lastOriginByteAt = Date()
    }

    /// 播单里见过的密钥 URL 快照（线程安全）：期望账本用——
    /// 这些 URL 是宿主改写过、指望 AVPlayer 经拦截器取的；errorLog 若指向其中之一，
    /// 即 AVPlayer 直接取了原始 https 地址（被绕过）。
    func knownKeyURLStrings() -> [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return Array(knownKeyURLs)
    }

    private func appendRequestBook(url: URL, statusCode: Int?) {
        let kind: String
        if isKeyURL(url) {
            kind = "key"
        } else if url.pathExtension.lowercased() == "m3u8" {
            kind = "playlist"
        } else {
            kind = "segment"
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        requestBook.append((url: url.absoluteString, statusCode: statusCode, kind: kind))
    }

    /// 预检结果：拦截器第一次拉 playlist 的结果本身就是预检（直接用、不丢弃；
    /// 一次性 URL 不做额外 GET，额外 GET 会消费一次性 token）。
    /// 首次播单请求的 HTTP 状态码；nil = 还没拉过播单。
    /// 锁保护的读写（P1-4）：后台写（recordPreflight）、主线程读（Playback），
    /// 与 encounteredFairPlay 同款私有底层存储 + 加锁只读计算属性，调用方零改动。
    private var _preflightPlaylistStatusCode: Int?
    var preflightPlaylistStatusCode: Int? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _preflightPlaylistStatusCode
    }
    /// 首次播单响应体是不是 M3U8。
    private var _preflightPlaylistIsM3U8: Bool?
    var preflightPlaylistIsM3U8: Bool? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _preflightPlaylistIsM3U8
    }
    /// 分层失败的原子快照（P2-3.3）：stage/statusCode/url 一次取完——
    /// 每个 loadingRequest 各起一个 Task 跑 handle()，并发写失败记录时，
    /// 分开读三个属性会读到撕裂的三元组（stage 是这次的、code 是上次的）。
    /// `conflicted`（R9-2）：同一 URL 曾有两个具体状态码打架（404 对
    /// 403），statusCode 已被置 nil——这个 nil 是“有冲突的证据”，不是
    /// “没证据”，后来再来具体码也不能把它恢复；只有成功加载
    ///（clearFailure）或 LRU 驱逐才能解开。调用方不用读它，它只影响
    /// 下一次 recordFailure 的写入。
    struct PlaybackFailureSnapshot {
        var stage: PlaybackFailureStage?
        var statusCode: Int?
        var url: URL?
        var conflicted: Bool = false
    }
    /// 最近一次失败的分层与状态码（供 markFailed 组分层错误上报，账本复用）。
    /// 一次写全、一次读全；下面三个单值属性只是从快照派生（CustomPlayerView
    /// 读 statusCode 做 404 兜底，单值读没有撕裂问题）。
    private var _lastFailure: PlaybackFailureSnapshot?
    var lastFailureSnapshot: PlaybackFailureSnapshot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastFailure
    }
    /// R5-1：按失败 URL 分记的快照（[URL 绝对字符串: 快照] + 插入顺序，
    /// 上限 64 条，超了丢最旧的）。只读“最近一次”防不住跨请求归因——
    /// 两个分片并发失败时，A 的 markFailed 会读到 B 的快照（stage 是 B
    /// 的、code 是 B 的、host 也是 B 的）；按实际失败 URL 查才归得对。
    /// 查不到就是没有归属明确的证据（R6-1：不再回落到 _lastFailure，借
    /// 别的请求的快照就是张冠李戴）。R8-2：条目是该 URL 最新一次失败，
    /// 直到同一 URL 成功加载一次才清掉（见 clearFailure）。
    private var _failuresByURL: [String: PlaybackFailureSnapshot] = [:]
    private var _failureURLOrder: [String] = []
    private static let maxFailuresByURL = 64
    /// 按实际失败 URL 取分层快照（R5-1）；查不到返回 nil，调用方不用
    /// 全局快照兜底（R6-1）。一次锁里读完，不撕裂。
    func failureSnapshot(for url: URL) -> PlaybackFailureSnapshot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _failuresByURL[url.absoluteString]
    }
    var lastFailureStage: PlaybackFailureStage? {
        lastFailureSnapshot?.stage
    }
    var lastFailureStatusCode: Int? {
        lastFailureSnapshot?.statusCode
    }
    /// 最近一次失败的请求 URL（C6 修 round 2：供 markFailed 的 P 通道查——
    /// 分片失败时真正失败的是分片/CDN host，不是播单 host；loader 按线新建，
    /// 记录只属于当前这条线的加载，不会串到别的线）。
    var lastFailureURL: URL? {
        lastFailureSnapshot?.url
    }
    /// 播单里见过的 #EXT-X-TARGETDURATION（秒）：seek 容差/看门狗预算的
    /// 分片时长来源 1（最准）。rewritePlaylist 逐行改写时顺带记录；
    /// 变体播单与媒体播单都可能带它，取最后一次见到的值。
    /// 锁保护的读写（P1-4）：写走 setTargetDurationSeconds（stateLock），
    /// 读（CustomPlayerView 主线程）走这里的加锁计算属性，不再直接读 var。
    private var _targetDurationSeconds: Double?
    var targetDurationSeconds: Double? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _targetDurationSeconds
    }

    /// 首个入口 URL（第一次 fetch 的 URL，一般是播单）：跨源判定锚点。
    /// 跨源子请求（第三方 CDN 分片/密钥/变体）不带 Cookie/Authorization
    /// 等凭据头（P1-9）。
    private var originURL: URL?

    /// 记首个入口 URL（只记第一次；之后 fetch 不改锚点）。
    /// F26：入口定下来时把线的 Cookie 播进模块仓（按 scope）——分片代理
    /// 的上游请求走 DoH 时按 scope 播种，播单/密钥这些同源请求才能带上
    /// 凭据；Cookie 只对入口 host 生效（hostOnly），不扩到 CDN。
    /// 播种在锁外做（仓有自己的锁，不与 stateLock 交叠）。
    private func setOriginURLIfNeeded(_ url: URL) {
        stateLock.lock()
        let isFirst = originURL == nil
        if isFirst { originURL = url }
        let shouldSeed = isFirst && !didSeedLineCookie
        didSeedLineCookie = true
        stateLock.unlock()
        if shouldSeed, let host = url.host, !host.isEmpty,
           let cookieHeader = allHeaders.first(where: { $0.key.lowercased() == "cookie" })?.value,
           !cookieHeader.isEmpty,
           let scope = cookieScope, !scope.isEmpty {
            seedLineCookie(cookieHeader, host: host, scope: scope)
        }
    }

    /// 把线 Cookie（"a=1; b=2"）按条解析成仓 cookie：域=入口 host、
    /// path=/、hostOnly（只对入口 host 生效）。调用方请求头里的显式
    /// Cookie 优先（仓只补没有的那个名，见 ModuleCookieStore.seed）。
    private func seedLineCookie(_ cookieHeader: String, host: String, scope: String) {
        for pair in cookieHeader.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespaces)
            let value = kv[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            guard let cookie = HTTPCookie(properties: [
                .domain: host,
                .path: "/",
                .name: name,
                .value: value,
            ]) else { continue }
            ModuleCookieStore.shared.note(cookie: cookie, hostOnly: true, scope: scope)
        }
    }

    /// 与首个入口 URL 同源吗（scheme+host+端口全同）？
    private func isSameOriginAsEntry(_ url: URL) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return NetConstants.isSameOrigin(originURL, url)
    }

    /// TARGETDURATION 写入（rewritePlaylist 在后台 Task 跑，CustomPlayerView
    /// 在主线程读）：统一走 stateLock（P1-8；与 recordFailure /
    /// setFairPlayFlag 同款）。
    private func setTargetDurationSeconds(_ seconds: Double) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _targetDurationSeconds = seconds
    }

    /// headers：已合并好的子请求头（iPhone UA + Referer + 模块自定义头 + Cookie）。
    /// split/cookieScope/playlistCache 都有默认值——旧调用点（不传）行为不变。
    init(headers: [String: String], cookie: String?, splitEnabled: Bool = false, needsProxyHeaders: Bool = false, hasOneTimeToken: Bool = false, forcedProxyHosts: Set<String> = [], cookieScope: String? = nil, playlistCache: PlaylistTextCache? = nil, refreshHandler: ((URL, Int?) async -> URL?)? = nil) {
        var overrides = headers
        if let cookie, !cookie.isEmpty {
            overrides["Cookie"] = cookie
        }
        let merged = NetConstants.mergeHeaders(
            base: NetConstants.defaultBrowserHeaders,
            overrides: overrides
        )
        self.allHeaders = merged
        self.splitEnabled = splitEnabled
        self.needsProxyHeaders = needsProxyHeaders
        self.hasOneTimeToken = hasOneTimeToken
        self.forcedProxyHosts = forcedProxyHosts
        self.cookieScope = cookieScope
        self.playlistCache = playlistCache
        self.refreshHandler = refreshHandler
        super.init()
    }

    deinit {
        // 代发请求走 DiagnosticHTTPClient（自带会话），本类不再持有 URLSession；
        // 释放时只取消还在途的 loadingRequest 任务。
        stateLock.lock()
        let pending = Array(tasks.values)
        let proxy = segmentProxy
        let prefetch = prefetchTask
        stateLock.unlock()
        for task in pending { task.cancel() }
        // item 14：首帧预取任务随 loader 一起停。
        prefetch?.cancel()
        // item 7③：loader 拥有的分片代理服务器随 loader 一起停。
        proxy?.stop()
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let requestURL = loadingRequest.request.url else { return false }
        // skd://（FairPlay）：拦截器处理不了，直接明确报错，不硬上。
        if requestURL.scheme == "skd" || requestURL.scheme == "skds" {
            setFairPlayFlag()
            loadingRequest.finishLoading(with: Self.fairPlayError())
            return true
        }
        let original = Self.originalURL(for: requestURL)
        guard original.scheme == "http" || original.scheme == "https" else { return false }
        let task = Task { [weak self] in
            await self?.handle(loadingRequest: loadingRequest, originalURL: original)
            self?.removeTask(for: loadingRequest)
        }
        storeTask(task, for: loadingRequest)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        task(for: loadingRequest)?.cancel()
        removeTask(for: loadingRequest)
    }

    // MARK: - 子请求处理

    private func handle(loadingRequest: AVAssetResourceLoadingRequest, originalURL: URL) async {
        if Task.isCancelled { return }
        // F16：loader 已死（看门狗判死后 cancelAllPending 置位）——旧 item
        // 在重铸完成前还挂着，AVPlayer 重试循环会一直调 handle()，直接以
        // cancelled 收尾，不再发上游请求。放 clearFailure 之前：死 loader
        // 不再读写失败证据。
        if isDead {
            loadingRequest.finishLoading(with: URLError(.cancelled))
            return
        }
        // R9-1（ChatGPT P2-1 的缓存命中一半）：新的 loadingRequest 就是
        // 该 URL 的一次新尝试——本次尝试的证据从零开始，先清掉旧条目。
        // 这覆盖下面两处缓存命中早返（key 缓存、range 缓存）与播单缓存命
        // 中：缓存命中也是本次尝试成功服务了内容，旧失败记录不应留给
        // 后来一次非 loader 失败（解码错误等）去读、误走 404 快切。
        // 语义是“尝试证据重置”，不是 URL 健康判定：清掉只代表“本次尝
        // 试还没失败”，不代表该 URL 现在能拉通。
        // 锁规矩：handle() 全程不持 stateLock，clearFailure 自己拿锁。
        // 交错窗口：新的 loadingRequest 只由 AVPlayer 在旧请求完结/报
        // 错后发出（loader 内没有重发 handle() 的循环）；入口清理最多
        // 让一次旧失败的读数落到通用梯子（安全回退），绝不会误判 404。
        // Key 用 originalURL（本次尝试被问的地址）：R10-1 起失败记录
        // 按被问地址记（见 recordFailure），落点只留在快照的 url 字段
        // 里供 P 通道探 host 用；播放器侧的查找（errorLog URI、线 URL）
        // 用的也是被问地址，三边同一身份，入口清才清得掉、查才查得到。
        // 已知残留（不修）：旧请求晚于另一成功请求完成、重新写入失败记
        // 录——那需要尝试 ID 关联才分得清，超出本次范围；无成功
        // intervening 时读到的仍是该 URL 最新已知失败，切线是合理结果。
        clearFailure(for: originalURL)
        let isKey = isKeyURL(originalURL)
        let isPlaylistURL = originalURL.pathExtension.lowercased() == "m3u8"
        // 密钥缓存：同一 key URI 只拉一次（轮换即换新 URI，旧缓存自然失效）。
        if isKey, let cached = cachedKey(originalURL) {
            finish(loadingRequest, data: cached, contentType: "public.data", byteRangeAccessSupported: false, totalLength: cached.count)
            return
        }
        let range = requestedRange(from: loadingRequest.dataRequest)
        // item 14：记入口 URL（只记第一次 handle 的 URL）——只有入口本身是
        // MP4 单文件时才预取（分片/密钥进来不预取；分片正常不走 delegate，
        // 来了也是兜底）。
        let isEntryMedia = isEntryMediaURL(originalURL)
        if !isKey, !isPlaylistURL, isEntryMedia {
            kickFirstFramePrefetchIfNeeded(for: originalURL)
            // F1：预取覆盖等待（推广到任意 range，不只头 64KB）——预取在途时
            // handle() 不自己再取一份。预算 URL 上重复取就是原始 bug 重现
            //（head#1 + 预取 moov#2 + handle moov#3，媒体#4 403）；非预算
            // URL 上也是瓶颈链路上下两遍。只等入口媒体的定长 Range 请求；
            // 整文件请求（range nil）预取盖不住，不等。
            if let range {
                let waitRange: Range<Int>?
                if let length = range.length {
                    // offset + length 溢出按无等待处理（requestedRange 已保证
                    // length > 0，但 offset + length 仍可能溢出——不 trap）。
                    let (end, overflow) = range.offset.addingReportingOverflow(length)
                    waitRange = overflow ? nil : range.offset..<end
                } else if let total = rangeCache.totalLength(for: originalURL.absoluteString) {
                    waitRange = range.offset..<total
                } else {
                    waitRange = nil
                }
                if let waitRange {
                    await waitForPrefetchCoverage(for: originalURL, range: waitRange)
                }
            }
        }
        // item 14：区间缓存命中——预取到的 moov/首关键帧区间完整覆盖本次
        // Range 且总长已知时直接回填，不发上游请求。
        if !isKey, !isPlaylistURL, let range,
           let cached = cachedRangeResponse(for: originalURL, range: range) {
            finish(loadingRequest, data: cached.data, contentType: contentType(for: originalURL), byteRangeAccessSupported: true, totalLength: cached.totalLength)
            return
        }
        do {
            // item 7④铁律：播单只拉一次——重建时复用缓存的原始文本（同一
            // originalURL），不重拉（一次性 token 拉两次就废）。缓存命中时
            // 用合成 200 响应走同一条处理链（预检也照记）；Range 请求不走
            // 缓存（播单正常是整取，Range 是旧行为兜底）。
            // R8-2：只有真正发上游拉回来的才算“成功加载”——播单缓存
            // 命中（合成 200）是旧内容复用，不是该 URL 当前状态的新证据，
            // 不清失败条目（否则会把缓存之后新记的失败也抹掉）。
            let (data, response): (Data, URLResponse)
            let servedFromPlaylistCache: Bool
            if isPlaylistURL, range == nil,
               let cached = playlistCache?.text(for: originalURL.absoluteString),
               let synthetic = HTTPURLResponse(url: cached.finalURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) {
                data = Data(cached.text.utf8)
                response = synthetic
                servedFromPlaylistCache = true
            } else {
                let fetchTier: ResponseSizeTier = isPlaylistURL ? .playlist : (isKey ? .playlist : .segment)
                (data, response) = try await fetch(url: originalURL, range: range, tier: fetchTier)
                servedFromPlaylistCache = false
            }
            guard let http = response as? HTTPURLResponse else {
                recordFailure(stage: isKey ? .keyFetch : (isPlaylistURL ? .playlistFetch : .segmentFetch), statusCode: nil, url: originalURL)
                loadingRequest.finishLoading(with: Self.httpError(status: -1))
                return
            }
            if Task.isCancelled { return }
            // 密钥 403/401：不直接判死刑。先重拉一次播单（签名可能已刷新），
            // 用新 key URI 再拉一次；仍失败再触发一次重铸，才报失败切线。
            if isKey, (http.statusCode == 401 || http.statusCode == 403) {
                if let keyData = await retryKeyAfterPlaylistRefresh(failedKeyURL: originalURL) {
                    // R8-2：重拉播单后密钥拿到了——旧 key URL 的失败条目
                    // 是陈旧的，清掉（重拉里播单与新 key URI 的成功也各清
                    // 各的，见 retryKeyAfterPlaylistRefresh）。R10-1 起
                    // 记录按被问地址记，只清 originalURL 一处就够了。
                    clearFailure(for: originalURL)
                    finish(loadingRequest, data: keyData, contentType: "public.data", byteRangeAccessSupported: false, totalLength: keyData.count)
                    return
                }
                recordFailure(stage: .keyFetch, statusCode: http.statusCode, url: http.url ?? originalURL, requestURL: originalURL)
                _ = await onKeyAuthFailed?()
                loadingRequest.finishLoading(with: Self.keyAuthError(status: http.statusCode))
                return
            }
            guard (200...299).contains(http.statusCode) else {
                // 分层记录：播单非 2xx / 密钥非 2xx / 分片非 2xx 各记各的层。
                // P2-3.1：快照的 url 记重定向落点 http.url——播单被 301
                // 到别的 host 时，失败的 host 是落点，不是起点（P 通道
                // 探 host 用它）。但 map 的 key 是被问地址（R10-1：查
                // 找与清理都按被问地址，见 recordFailure）。
                recordFailure(stage: isKey ? .keyFetch : (isPlaylistURL ? .playlistFetch : .segmentFetch), statusCode: http.statusCode, url: http.url ?? originalURL, requestURL: originalURL)
                loadingRequest.finishLoading(with: Self.httpError(status: http.statusCode))
                return
            }
            // 预检：第一次拉 playlist 的结果本身就是预检（直接用、不丢弃）。
            if isPlaylistURL {
                recordPreflight(statusCode: http.statusCode, isM3U8: isPlaylist(data: data, url: originalURL, response: http))
            }
            // 播单：改写 key URI（改 scheme，走拦截器）与分片 URI（改绝对 https，
            // AVPlayer 直接拉；split 开时按 host 分流，判代理的段改回环 URL），交给 AVPlayer。
            // 相对 URI 按最终重定向落点解析（http.url），不是原始 originalURL——
            // 重定向后的播单若按旧基址解析，相对 URI 会指向错误的 host/路径，100% 404。
            if isPlaylist(data: data, url: originalURL, response: http) {
                let text = String(decoding: data, as: UTF8.self)
                let finalURL = http.url ?? originalURL
                setPlaylistURL(finalURL)
                // item 7③④：建 item 时一次算完按 host 分流（变体播单也一样——
                // 每次 rewrite 前都算，表是 append-only）；任一 host 判代理
                // 时建分片代理服务器；原始播单文本进缓存（重建时复用，不重拉——
                // 一次性 token 铁律）。
                await computeHostSplitDecisions(for: text, baseURL: finalURL)
                await ensureSegmentProxyIfNeeded()
                playlistCache?.store(text: text, finalURL: finalURL, for: originalURL.absoluteString)
                // R8-2：播单 2xx 拉回来了——该 URL 的旧失败条目是陈旧的，
                // 清掉；但缓存命中（合成 200）不算新证据，不清（见上）。
                // R10-1：记录按被问地址记，清 originalURL（finalURL 是
                // 落点，只留在快照里，不当 key）。
                if !servedFromPlaylistCache {
                    clearFailure(for: originalURL)
                }
                let rewritten = rewritePlaylist(text, baseURL: finalURL)
                let out = Data(rewritten.utf8)
                finish(loadingRequest, data: out, contentType: nil, byteRangeAccessSupported: false, totalLength: out.count)
                return
            }
            // .m3u8 地址拉回来的却不是 M3U8 体（挑战页/报错页）：预检失败，
            // 分层记播单层，不要把挑战页当播单喂给 AVPlayer。
            if isPlaylistURL {
                // P2-3.1：同上，快照 url 记重定向落点；key 用被问地址。
                recordFailure(stage: .playlistFetch, statusCode: http.statusCode, url: http.url ?? originalURL, requestURL: originalURL)
                loadingRequest.finishLoading(with: Self.httpError(status: http.statusCode, detail: "播单拉取失败：响应不是 M3U8"))
                return
            }
            // 密钥/单文件：按 Range 切片回填。
            // 分片正常不经过 delegate（AVPlayer 直接拉）；这里只作兜底——万一某路
            // 分片走了自定义 scheme 进来，照样按 Range 回填，不当场拒掉。
            let (outData, total) = sliceForRange(data: data, response: http, range: range)
            if isKey {
                logKey(host: originalURL.host, status: http.statusCode, bytes: outData.count)
                cacheKey(originalURL, data: outData)
                // R8-2：密钥 2xx 拉回来了——该 URL 的旧失败条目是陈旧的，
                // 清掉（R10-1：记录按被问地址记，清 originalURL）。
                clearFailure(for: originalURL)
                finish(loadingRequest, data: outData, contentType: "public.data", byteRangeAccessSupported: false, totalLength: outData.count)
            } else {
                // R8-2：分片/单文件 2xx 拉回来了——同上，清掉旧失败条目。
                clearFailure(for: originalURL)
                finish(
                    loadingRequest,
                    data: outData,
                    contentType: contentType(for: originalURL),
                    byteRangeAccessSupported: supportsRange(response: http),
                    totalLength: total
                )
            }
        } catch {
            if Task.isCancelled { return }
            // 传输层就失败了（无响应）：记一条状态 nil 的实际账本，终局时分层记 .segmentFetch/.keyFetch。
            appendRequestBook(url: originalURL, statusCode: nil)
            recordFailure(stage: isKey ? .keyFetch : (isPlaylistURL ? .playlistFetch : .segmentFetch), statusCode: nil, url: originalURL)
            loadingRequest.finishLoading(with: error)
        }
    }

    // MARK: - 代发请求（带头；走 DiagnosticHTTPClient，重定向由它补头）

    private struct RequestedRange {
        let offset: Int
        /// nil = 拉到文件尾。
        let length: Int?
    }

    private func requestedRange(from dataRequest: AVAssetResourceLoadingDataRequest?) -> RequestedRange? {
        guard let dataRequest else { return nil }
        let offset = Int(dataRequest.requestedOffset)
        if dataRequest.requestsAllDataToEndOfResource {
            return offset > 0 ? RequestedRange(offset: offset, length: nil) : nil
        }
        let length = Int(dataRequest.requestedLength)
        guard length > 0 else { return nil }
        return RequestedRange(offset: offset, length: length)
    }

    private func fetch(url: URL, range: RequestedRange?, tier: ResponseSizeTier = .playlist, timeout: TimeInterval = 12) async throws -> (Data, URLResponse) {
        // F16：死 loader 不发请求（见 cancelAllPending）。
        if isDead { throw URLError(.cancelled) }
        // F2：在途计数——看门狗的空闲规则认它（有在途取回时不判空闲死）。
        stateLock.lock()
        _liveFetchCount += 1
        stateLock.unlock()
        defer {
            stateLock.lock()
            _liveFetchCount -= 1
            stateLock.unlock()
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.assumesHTTP3Capable = false
        request.timeoutInterval = 12
        // P1-9：记首个入口 URL 为 origin；跨源子请求（含第三方 CDN 分片/
        // 密钥/变体）跳过凭据头。过滤后的表同时传给 preservedHeaders——
        // 重定向时委托会按它补头，传全量表会在重定向跳步里把刚滤掉的
        // 凭据头又补回去（DoHFallbackClient.redirectRequest / PerRequestDelegate
        // 只在同源跳步才补敏感头，但锚点是本次请求 URL，不是入口 URL）。
        setOriginURLIfNeeded(url)
        let sameOrigin = isSameOriginAsEntry(url)
        let sentHeaders: [String: String] = sameOrigin
            ? allHeaders
            : allHeaders.filter { !NetConstants.isSensitiveHeader($0.key) }
        for (key, value) in sentHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let range {
            if let length = range.length {
                // P1-8：offset + length - 1 无溢出保护会 trap 闪退——
                // 溢出按失败处理，不 trap（length > 0 由 requestedRange 保证）。
                let (end, overflow) = range.offset.addingReportingOverflow(length - 1)
                guard !overflow else {
                    throw NSError(domain: "HLSResourceLoader", code: -1, userInfo: [NSLocalizedDescriptionKey: "Range 溢出"])
                }
                request.setValue("bytes=\(range.offset)-\(end)", forHTTPHeaderField: "Range")
            } else {
                request.setValue("bytes=\(range.offset)-", forHTTPHeaderField: "Range")
            }
        }
        // MP4 修复 H2/H3：预算 URL（签名里带 limit=）走单发、不跟随——
        // 一次 fetch() 最多发一个真实 HTTP 请求（透明重试与重定向跟随
        // 都会烧预算）；非预算 URL 保持原样。
        // F2：timeout 由调用方定（预算 moov 按长度放大，见 prefetchFirstFrame；
        // 默认 12 秒）。data() 内部钳制到 30 秒。
        let isBudget = Self.isBudgetURL(url)
        let result = try await DiagnosticHTTPClient.shared.data(
            for: request,
            source: "hlsloader",
            preservedHeaders: sentHeaders,
            timeout: timeout,
            tier: tier,
            cookieScope: cookieScope,
            followRedirects: !isBudget,
            singleShot: isBudget
        )
        // 记实际账本：每一次代发请求都记（成功/非 2xx 都记；抛错的由 handle 的 catch 记 nil）。
        appendRequestBook(url: url, statusCode: (result.1 as? HTTPURLResponse)?.statusCode)
        // MP4 修复 H3：预算账本 + 起源进展信号（只记拿到响应的那次；
        // 抛错的由 handle 的 catch 记，不进账本）。
        recordBudgetFetch(url: url, statusCode: (result.1 as? HTTPURLResponse)?.statusCode)
        if let http = result.1 as? HTTPURLResponse, (200...299).contains(http.statusCode) {
            noteOriginBytes(result.0.count)
        }
        return result
    }

    /// 密钥 403/401 后的挽救：重拉一次播单，用刷新后播单里的新 key URI 再拉一次密钥。
    /// 注意基址：播单那次 fetch 可能经过重定向，相对 key URI 必须按重定向后的
    /// 最终 URL（http.url）解析，按旧基址解析会指向错误 host/路径、100% 404。
    private func retryKeyAfterPlaylistRefresh(failedKeyURL: URL) async -> Data? {
        guard let playlist = currentPlaylistURL() else { return nil }
        guard let (data, response) = try? await fetch(url: playlist, range: nil),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        // R8-2：重拉播单成功了——播单 URL 的旧失败条目是陈旧的，清掉
        //（R10-1：记录按被问地址记，清 playlist）。
        clearFailure(for: playlist)
        let finalPlaylistURL = http.url ?? playlist
        let text = String(decoding: data, as: UTF8.self)
        let keyURI = extractKeyURI(from: text, baseURL: finalPlaylistURL) ?? failedKeyURL.absoluteString
        guard let keyURL = URL(string: keyURI) else { return nil }
        guard let (keyData, keyResponse) = try? await fetch(url: keyURL, range: nil),
              let keyHTTP = keyResponse as? HTTPURLResponse,
              (200...299).contains(keyHTTP.statusCode) else { return nil }
        // R8-2：新 key URI 也 2xx 拉回来了——同上，清掉它的旧失败条目。
        clearFailure(for: keyURL)
        cacheKey(keyURL, data: keyData)
        return keyData
    }

    // MARK: - 首帧预取（item 14：MP4 单文件经拦截器时）

    /// 记入口 URL（只记第一次 handle 的 URL），返回本次是不是入口 URL。
    private func isEntryMediaURL(_ url: URL) -> Bool {
        stateLock.lock()
        if entryURL == nil { entryURL = url }
        let isEntry = entryURL == url
        stateLock.unlock()
        return isEntry
    }

    /// 区间缓存回填——本次 Range 被某已存区间完整盖住且总长已知时，
    /// 返回（切片，总长）；否则 nil（走正常上游拉取）。
    /// 开放式 Range（length nil = 拉到文件尾）按 offset..<totalLength 解析；
    /// 超出文件尾的 Range 不回填（交给上游回 416）。
    private func cachedRangeResponse(for url: URL, range: RequestedRange) -> (data: Data, totalLength: Int)? {
        guard let total = rangeCache.totalLength(for: url.absoluteString) else { return nil }
        let end: Int
        if let length = range.length {
            let (sum, overflow) = range.offset.addingReportingOverflow(length)
            guard !overflow else { return nil }
            end = sum
        } else {
            end = total
        }
        guard range.offset >= 0, end <= total, end > range.offset else { return nil }
        guard let slice = rangeCache.data(url: url.absoluteString, range: range.offset..<end) else { return nil }
        return (slice, total)
    }

    /// MP4 修复 H2：对外暴露的首帧预取入口——ViewModel 在 setCurrent 后、
    /// 建 item 前调，让预取与线路解析衔接、不等 AVPlayer 的首个 loading
    /// request。只对明确是 MP4 的入口 URL 预取（播单不预取：一次性 token
    /// 的播单拉两次就废；无扩展名的 URL 也不预取——可能是无扩展名的播单，
    /// 那种走 handle() 的兜底预取）。预取本身走 kickFirstFramePrefetchIfNeeded
    /// 的去重（每视频一次），失败静默，不阻塞起播。
    func warm(url: URL) {
        let ext = url.pathExtension.lowercased()
        guard ext == "mp4" || ext == "m4v" || ext == "m4s" else { return }
        // F20：key 与 handle() 同一归一化——handle() 的 key 是
        // originalURL(loaderURL(url))（CustomPlayerView 建 asset 时只换
        // scheme 再拼回）；warm() 直接用原串时，query 若被 URLComponents
        // 重编码，两边 key 差一个字符，去重与缓存全失效，limit=3 上多一次请求。
        let normalized = Self.originalURL(for: Self.loaderURL(for: url))
        kickFirstFramePrefetchIfNeeded(for: normalized)
    }

    /// F1：预取覆盖等待（推广到任意 range，不只头 64KB）——handle() 的入口
    /// 媒体请求在预取在途时等一等，免得与预取重复取同一段。
    /// 退出条件（任一即回）：缓存已覆盖该 range；预取已跑完；预取步已过
    /// 该 range 对应的步（不会再取）；预取永远不取该 range（如非首关键帧
    /// 的媒体区）；在途没有重叠区间且步未到时继续等；取消；35 秒到。
    /// 35 秒：预算 moov 的放大超时最长 30 秒（见 fetch 超时缩放），
    /// 非预算分块 moov 每块 ≤1MB/12 秒——35 秒盖住一次完整预取的常见耗时；
    /// 预取失败时完成标记会提前放行，不会傻等满 35 秒。
    private func waitForPrefetchCoverage(for url: URL, range: Range<Int>) async {
        let key = url.absoluteString
        guard hasPrefetch(key) else { return }
        if rangeCache.cachedBytes(url: key, range: range) >= range.count { return }
        let deadline = Date().addingTimeInterval(35)
        while Date() < deadline {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if rangeCache.cachedBytes(url: key, range: range) >= range.count { return }
            if isPrefetchCompleted(key) { return }
            let step = prefetchStep(for: key)
            if step >= 3 { return }
            // 在途有重叠区间 → 预取正在取这段，继续等。
            if prefetchInflightOverlaps(key: key, range: range) { continue }
            guard let needed = neededPrefetchStep(for: range, key: key, step: step) else { return }
            if step > needed { return }
            // 步未到该 range 对应的步 → 预取按顺序会取到它，继续等。
        }
    }

    /// 该 range 由预取的哪一步取（nil = 预取永远不取它，如非首关键帧的媒体区）。
    /// 步：0=头（0..<65536），1=moov，2=首关键帧。
    private func neededPrefetchStep(for range: Range<Int>, key: String, step: Int) -> Int? {
        if range.upperBound <= 65536 { return 0 }
        if let moov = moovRange(forKey: key), range == moov { return 1 }
        if let keyRange = prefetchKeyRange(for: key) {
            return range == keyRange ? 2 : nil
        }
        // moov/keyframe 范围未知时：预取还在头/moov 步，AVPlayer 按顺序先要
        // moov 再要媒体——先按 moov 步（1）等；步 1 过后若还不是，再按首关键帧步判。
        if step <= 1 { return 1 }
        return 2
    }

    /// 预取算出的 moov 范围（按 key 读；内部 helper，moovRange(for:) 的 key 版）。
    private func moovRange(forKey key: String) -> Range<Int>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _moovRangeForURL[key]
    }

    /// 入口 MP4 首帧预取（每视频一次，失败静默，不阻塞起播）。
    /// ① Range 取头 64KB；② 头里找 moov（moov 超出头时 Range 取完整 moov）；
    /// ③ moov 里算首关键帧样本的文件范围，Range 取它。取到的区间进
    /// rangeCache，总长从 Content-Range / Content-Length 学到。
    /// 预取只在用户点进视频后、第一次 handle 入口 MP4 时踢一次；
    /// 列表/下一条不预取。预取请求走 loader 的 fetch()（与播放同一条
    /// 传输、同一套头/Cookie），不新开传输；预取请求也会进 requestBook
    ///（实际账本——诊断用，不影响播放）。
    private func kickFirstFramePrefetchIfNeeded(for url: URL) {
        stateLock.lock()
        guard !prefetchedMP4URLs.contains(url.absoluteString) else {
            stateLock.unlock()
            return
        }
        prefetchedMP4URLs.insert(url.absoluteString)
        prefetchTask?.cancel()
        stateLock.unlock()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.prefetchFirstFrame(for: url)
            // MP4 修复 H2：预取跑完（成功或失败）记一笔——handle() 的预算
            // 单飞靠它判断“不用再等了”。
            self.markPrefetchCompleted(url.absoluteString)
        }
        stateLock.lock()
        prefetchTask = task
        stateLock.unlock()
    }

    /// MP4 修复 H2：带校验的 Range 取回——data.count 必须等于请求长度，
    /// 否则（短读、或 200 但长度不对、含 0 字节）按失败处理；非预算 URL
    /// 重试一次，预算 URL 不重试（每次重试都烧预算）。
    /// 200 全量回（服务器无视 Range）时：acceptWholeFile 为 true 且
    /// data.count == Content-Length 才算有效（头一步的全文件）；否则失败。
    /// moov/首关键帧步 acceptWholeFile 为 false——200 来的字节是文件开头，
    /// 不是要的 range，绝不能当 moov 用。
    /// F10：无 Content-Length（分块传输）时接受整包——data() 只返回完整
    /// body，中途断会抛错，不会静默给半包；有长度时仍须 data.count == total。
    /// F17：循环顶查取消——取消后不再发起第二次取回（重试也是一个新请求）。
    /// F2：timeout 由调用方定（预算 moov 按长度放大；默认 12 秒）。
    /// F1：取回期间该 range 记在途（handle() 的同 range 请求等它）。
    private func fetchRangeValidated(url: URL, range: RequestedRange, tier: ResponseSizeTier, retryOnce: Bool, acceptWholeFile: Bool, timeout: TimeInterval = 12) async -> (Data, HTTPURLResponse)? {
        // F1：在途登记（offset + length 溢出时不登记、不 trap）。
        let intRange: Range<Int>? = range.length.flatMap { length in
            let (end, overflow) = range.offset.addingReportingOverflow(length)
            return overflow ? nil : range.offset..<end
        }
        if let intRange { markPrefetchRangeInflight(key: url.absoluteString, range: intRange) }
        defer { if let intRange { unmarkPrefetchRangeInflight(key: url.absoluteString, range: intRange) } }
        for attempt in 0...(retryOnce ? 1 : 0) {
            if Task.isCancelled { return nil }
            guard let (data, response) = try? await fetch(url: url, range: range, tier: tier, timeout: timeout),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                if attempt == 0 && retryOnce { continue }
                return nil
            }
            if Task.isCancelled { return nil }
            if http.statusCode == 206 {
                if let length = range.length, data.count == length { return (data, http) }
                if range.length == nil { return (data, http) } // 开放式 Range：能收多少是多少
                if attempt == 0 && retryOnce { continue }
                return nil
            }
            // 200：服务器无视 Range。
            if acceptWholeFile {
                let contentLength = http.value(forHTTPHeaderField: "Content-Length")
                if contentLength == nil {
                    // F10：无长度（分块传输）——data() 只返回完整 body，接受。
                    return (data, http)
                }
                if let total = contentLength.flatMap(Int.init), total > 0, data.count == total {
                    return (data, http)
                }
            }
            if attempt == 0 && retryOnce { continue }
            return nil
        }
        return nil
    }

    /// MP4 修复 H1 回退：head walk 推不出 moov（mdat size==0 / 多 mdat /
    /// fMP4 / 非法边界）时，有界渐进发现——先取尾部 4MB，再取 8MB，找 moov
    /// box；两次都找不到就停，不阻塞起播。预算 URL 不走这条（渐进发现
    /// 会烧预算）——调用方只在 !isBudget 时调。
    /// F18：每遍只取新增段（第二遍只取新增的前 4MB），已取的留本地拼起来，
    /// 不重下；退出时（找到与否）把已取后缀整段存进缓存（单区间）——
    /// 调用方的精确 moov 取回 / AVPlayer 的 moov 请求直接命中，不再下载。
    private func discoverMoovFromTail(url: URL, fileLength: Int) async -> Range<Int>? {
        var suffixData: Data?
        var suffixStart = fileLength
        func storeSuffix() {
            guard let data = suffixData, suffixStart < fileLength else { return }
            rangeCache.store(url: url.absoluteString, range: suffixStart..<fileLength, data: data)
        }
        for suffixMB in [4, 8] {
            let wantedStart = fileLength - min(suffixMB * 1024 * 1024, fileLength)
            guard wantedStart >= 0, wantedStart < suffixStart else { continue }
            guard let (data, http) = await fetchRangeValidated(url: url, range: RequestedRange(offset: wantedStart, length: suffixStart - wantedStart), tier: .segment, retryOnce: false, acceptWholeFile: false),
                  http.statusCode == 206, data.count == suffixStart - wantedStart else { continue }
            if Task.isCancelled { return nil }
            if let existing = suffixData {
                var combined = Data()
                combined.reserveCapacity(data.count + existing.count)
                combined.append(data)
                combined.append(existing)
                suffixData = combined
            } else {
                suffixData = data
            }
            suffixStart = wantedStart
            guard let suffix = suffixData,
                  let range = MP4MoovParser.moovRangeFromTailSuffix(suffix, suffixStart: suffixStart, fileLength: fileLength) else { continue }
            storeSuffix()
            return range
        }
        storeSuffix()
        return nil
    }

    /// F2：串行分块取 moov（非预算 URL 用）——每块 ≤1MB，从已收偏移续取；
    /// 每块取回即存缓存，看门狗每块都能看到进展（originBytesReceived 跳一次）。
    /// 并行不行——探针已证并行块在该源站上全截断。块内重试由 fetchRangeValidated
    /// 的 retryOnce 负责（同一块重发一次）；任一块两次都失败即整段失败，
    /// 预取停（AVPlayer 自己的请求会再试，缓存里已落袋的块不丢）。
    /// 返回拼好的完整 moov 数据；失败返回 nil。
    private func fetchMoovChunked(url: URL, range: Range<Int>) async -> Data? {
        let chunkSize = 1024 * 1024
        var assembled = Data()
        assembled.reserveCapacity(range.count)
        var offset = range.lowerBound
        while offset < range.upperBound {
            if Task.isCancelled { return nil }
            let end = min(offset + chunkSize, range.upperBound)
            guard let (data, http) = await fetchRangeValidated(url: url, range: RequestedRange(offset: offset, length: end - offset), tier: .segment, retryOnce: true, acceptWholeFile: false),
                  http.statusCode == 206, data.count == end - offset else { return nil }
            rangeCache.store(url: url.absoluteString, range: offset..<end, data: data)
            assembled.append(data)
            offset = end
        }
        return assembled
    }

    private func prefetchFirstFrame(for url: URL) async {
        let key = url.absoluteString
        let isBudget = Self.isBudgetURL(url)
        // F1：步跟踪——defer 保证任何出口都记完成（步 3）；步 0/1/2 在各步
        // 交界处推进，waitForPrefetchCoverage 靠它判断某 range 是否还可能取到。
        defer { setPrefetchStep(3, for: key) }
        setPrefetchStep(0, for: key)
        // ① 头 64KB。
        guard let (headData, headHTTP) = await fetchRangeValidated(url: url, range: RequestedRange(offset: 0, length: 65536), tier: .segment, retryOnce: !isBudget, acceptWholeFile: true),
              (200...299).contains(headHTTP.statusCode) else { return }
        if Task.isCancelled { return }
        rangeCache.learnTotalLength(url: url.absoluteString, response: headHTTP)
        // 200（服务器无视 Range、全量回）时头就是全文件：直接存，不再解析。
        // （tier .segment 64MB 上限：超大文件走不到这里，静默失败。）
        rangeCache.store(url: url.absoluteString, range: 0..<headData.count, data: headData)
        if headHTTP.statusCode == 200 { return }
        // ② moov：头里能定位就精确取；定位不出时（mdat size==0 / 多 mdat /
        // fMP4）非预算 URL 走有界渐进发现（尾部 4MB→8MB）；预算 URL 不走
        //（渐进发现会烧预算）——直接停，AVPlayer 自己的请求会再取。
        let totalLength = rangeCache.totalLength(for: url.absoluteString)
        var moovRange = MP4MoovParser.moovRange(in: headData, fileLength: totalLength)
        if moovRange == nil, !isBudget, let total = totalLength {
            moovRange = await discoverMoovFromTail(url: url, fileLength: total)
        }
        guard let moovRange else { return }
        // MP4 修复 H4：moov 范围定下来就记——看门狗的剩余 moov 字节从这里算。
        stateLock.lock()
        _moovRangeForURL[url.absoluteString] = moovRange
        stateLock.unlock()
        setPrefetchStep(1, for: key)
        var moovData: Data
        if moovRange.upperBound <= headData.count {
            moovData = headData.subdata(in: moovRange)
        } else if let cachedMoov = rangeCache.data(url: url.absoluteString, range: moovRange) {
            // F18：moov 已在缓存里（discoverMoovFromTail 存的后缀盖住了它）——
            // 直接用，不再取一次。
            moovData = MP4MoovParser.trimmedMoovBox(cachedMoov)
        } else if isBudget {
            // F2：预算 moov 单次取回、放大超时——分块会烧预算（每块一次请求），
            // 只能一次取完；超时按长度放大 max(12, 12 + 长度/100KB)，data()
            // 内部钳制到 30 秒（522KB moov ≈ 17 秒，3.7MB ≈ 30 秒封顶）。
            let scaledTimeout = max(12, 12 + Double(moovRange.count) / 100_000)
            guard let (data, http) = await fetchRangeValidated(url: url, range: RequestedRange(offset: moovRange.lowerBound, length: moovRange.count), tier: .segment, retryOnce: false, acceptWholeFile: false, timeout: scaledTimeout),
                  http.statusCode == 206 else { return }
            if Task.isCancelled { return }
            // 尾部候选 range 可能含 moov 后的尾部 box：按 moov 自身声明的
            // 尺寸截断，只留 moov 本体再解析；缓存仍按完整取回的 range 存
            //（AVPlayer 要的 moov range 被它完整盖住）。
            moovData = MP4MoovParser.trimmedMoovBox(data)
            rangeCache.store(url: url.absoluteString, range: moovRange, data: data)
        } else {
            // F2：非预算 moov 串行分块取（≤1MB/块）——单次 12 秒超时取不完
            // 3.7MB 尾部 moov（120KB/s 下要 31 秒），分块后每块都落在 12 秒内，
            // 每块取回即存缓存、看门狗每块都能看到进展。
            guard let data = await fetchMoovChunked(url: url, range: moovRange) else { return }
            if Task.isCancelled { return }
            moovData = MP4MoovParser.trimmedMoovBox(data)
        }
        // ③ 首关键帧。预算 URL 不单独取（头 + moov 已用 2 次，第 3 次留给
        // AVPlayer 的首个媒体请求）。
        guard !isBudget else { return }
        guard let keyRange = MP4MoovParser.firstKeyframeRange(in: moovData, fileLength: totalLength) else { return }
        setPrefetchKeyRange(keyRange, for: key)
        setPrefetchStep(2, for: key)
        guard let (keyData, keyHTTP) = await fetchRangeValidated(url: url, range: RequestedRange(offset: keyRange.lowerBound, length: keyRange.count), tier: .segment, retryOnce: true, acceptWholeFile: false),
              keyHTTP.statusCode == 206 else { return }
        if Task.isCancelled { return }
        rangeCache.store(url: url.absoluteString, range: keyRange, data: keyData)
    }

    // MARK: - 播单改写

    /// 播单判定（后缀 + 正文双重判定）：后缀 .m3u8 或 MIME 含 mpegurl 只是候选，
    /// 正文首行必须是 #EXTM3U（去 UTF-8 BOM 与前导空白）才算播单——
    /// CF 挑战页挂在 .m3u8 地址上时，按旧逻辑会被当成播单喂给 AVPlayer。
    /// P1-7：正文是 #EXTM3U 即算播单，不再要求扩展名/MIME——无扩展名且
    /// Content-Type: text/plain 的播单以前会被误杀。
    private func isPlaylist(data: Data, url: URL, response: HTTPURLResponse) -> Bool {
        var text = String(decoding: data.prefix(64), as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let bodyIsM3U8 = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U")
        let hasPlaylistMarker = url.pathExtension.lowercased() == "m3u8"
            || (response.mimeType?.lowercased().contains("mpegurl") ?? false)
            || bodyIsM3U8
        guard hasPlaylistMarker else { return false }
        return bodyIsM3U8
    }

    /// 播单逐行改写：key URI 解析成绝对路径并改 scheme（走拦截器）；
    /// 变体播单行同样改 scheme（仍是播单，走拦截器）；
    /// MAP/init 与分片行只解析成绝对 https（AVPlayer 直接拉，不经过 delegate，
    /// 改了 scheme 只会 404 或报 -12881）。
    /// 相对路径必须重写为绝对路径，否则改 scheme 后 404 或 -12881（key 和分片都一样）。
    /// P1-7：变体不只认 .m3u8 扩展名——#EXT-X-STREAM-INF: 的下一行裸 URI
    /// 就是变体播单；#EXT-X-MEDIA 与 #EXT-X-I-FRAME-STREAM-INF: 的 URI
    /// 也改写（仍是播单，走拦截器）。分片行仍只改绝对 https（文件头注释：
    /// .ts 请求不经过 delegate，改 scheme 只会 404 / -12881）。
    /// TODO(备选)：key 可内联成 data: URI（多 key 轮换时需内联多个），本轮不实现。
    private func rewritePlaylist(_ text: String, baseURL: URL) -> String {
        // P1-3：先归一化行尾再拆行。text.components(separatedBy: .newlines)
        // 会把 "\r\n" 拆成 "\r" + "\n" 两个分隔符、中间多出一个空串 ""，
        // 空串落入 else 分支会把 nextLineIsVariant 清零，导致
        // #EXT-X-STREAM-INF: 下一行的无扩展名变体播单绕过拦截器。
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: .newlines)
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var nextLineIsVariant = false
        for line in lines {
            // 纯空白行（真空行）不重置 nextLineIsVariant：变体标记行与
            // 变体 URI 行之间夹空行时，空行不能把“下一行是变体”吃掉。
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(line)
                continue
            }
            // 分片时长：seek 容差/看门狗预算用（见 CustomPlayerView.seekSegmentDurationSeconds）。
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                let value = line.dropFirst("#EXT-X-TARGETDURATION:".count)
                    .trimmingCharacters(in: .whitespaces)
                if let seconds = Double(value), seconds > 0 {
                    setTargetDurationSeconds(seconds)
                }
                nextLineIsVariant = false
                out.append(line)
                continue
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                // 变体标记行本身不动，下一行裸 URI 是变体播单。
                nextLineIsVariant = true
                out.append(line)
                continue
            }
            if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:"), let (uri, uriRange) = extractURIValue(from: line) {
                // I 帧变体播单：仍是播单，走拦截器（改 scheme）。
                let absolute = absoluteURL(uri, base: baseURL)
                out.append(line.replacingCharacters(in: uriRange, with: Self.loaderURL(for: absolute).absoluteString))
                nextLineIsVariant = false
                continue
            }
            if line.hasPrefix("#EXT-X-MEDIA:"), let (uri, uriRange) = extractURIValue(from: line) {
                // 音频/字幕媒体播单：仍是播单，走拦截器（改 scheme）。
                let absolute = absoluteURL(uri, base: baseURL)
                out.append(line.replacingCharacters(in: uriRange, with: Self.loaderURL(for: absolute).absoluteString))
                nextLineIsVariant = false
                continue
            }
            if line.hasPrefix("#EXT-X-KEY"), let (uri, uriRange) = extractURIValue(from: line) {
                let absolute = absoluteURL(uri, base: baseURL)
                if absolute.scheme == "skd" || absolute.scheme == "skds" {
                    setFairPlayFlag()
                    out.append(line)
                } else {
                    markKeyURL(absolute)
                    out.append(line.replacingCharacters(in: uriRange, with: Self.loaderURL(for: absolute).absoluteString))
                }
                nextLineIsVariant = false
            } else if line.hasPrefix("#EXT-X-MAP:"), let (uri, uriRange) = extractURIValue(from: line) {
                // init 分片：split 未开时 AVPlayer 直接拉，只改绝对 https，
                // 不改 scheme；split 开且该 host 判代理时改回环 URL。
                let absolute = absoluteURL(uri, base: baseURL)
                out.append(line.replacingCharacters(in: uriRange, with: segmentURL(for: absolute).absoluteString))
                nextLineIsVariant = false
            } else if !line.hasPrefix("#"), !line.trimmingCharacters(in: .whitespaces).isEmpty {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let absolute = absoluteURL(trimmed, base: baseURL)
                if nextLineIsVariant || absolute.pathExtension.lowercased() == "m3u8" || trimmed.lowercased().contains(".m3u8") {
                    // 变体播单行：仍是播单，走拦截器（改 scheme）。
                    out.append(Self.loaderURL(for: absolute).absoluteString)
                } else {
                    // 分片行：split 未开时 AVPlayer 直接拉，只改绝对 https，
                    // 不改 scheme（分片需头时拦截器覆盖不了 -12881，由上层回退
                    // hls.js）；split 开且该 host 判代理时改回环 URL。
                    out.append(segmentURL(for: absolute).absoluteString)
                }
                nextLineIsVariant = false
            } else {
                out.append(line)
                nextLineIsVariant = false
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - 按 host 分流（item 7③）

    /// 单 host 分流判决（纯函数）：代理，除非四者全满足才直连——host 干净
    /// + 本线不要头 + 非一次性 token + 不在强制代理表里。
    /// “分片默认走代理，干净 host 才直连。”
    static func shouldProxyHost(host: String, classification: HostClass, needsProxyHeaders: Bool, hasOneTimeToken: Bool, forcedProxyHosts: Set<String>) -> Bool {
        if forcedProxyHosts.contains(host.lowercased()) { return true }
        if needsProxyHeaders { return true }
        if hasOneTimeToken { return true }
        return classification != .clean
    }

    /// 播单里所有 distinct host 一次分类（并发 TaskGroup），建 append-only
    /// 分流表。key/变体/MAP/分片行的 URI 全扫（key 与变体仍走拦截器，
    /// 不进分流也无妨；扫全量比只扫分片行简单，且 host 集合一致）。
    /// split 未开时直接返回（表保持空，全直连）；已有判决的 host 跳过
    /// （变体播单后到也只补新 host）。
    private func computeHostSplitDecisions(for text: String, baseURL: URL) async {
        guard splitEnabled else { return }
        var hosts = Set<String>()
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                if let (uri, _) = extractURIValue(from: line),
                   let host = absoluteURL(uri, base: baseURL).host?.lowercased() {
                    hosts.insert(host)
                }
            } else if !trimmed.isEmpty {
                if let host = absoluteURL(trimmed, base: baseURL).host?.lowercased() {
                    hosts.insert(host)
                }
            }
        }
        // F44：trivial 读锁改 withLock。
        let pending: [String] = stateLock.withLock {
            hosts.filter { hostSplitDecisions[$0] == nil }
        }
        guard !pending.isEmpty else { return }
        // 只捕获 Sendable 值进 TaskGroup（self 是 NSObject，不进 @Sendable 闭包）。
        let scope = cookieScope
        let needsHeaders = needsProxyHeaders
        let oneTime = hasOneTimeToken
        let forced = forcedProxyHosts
        let decided = await withTaskGroup(of: (String, HostClass, Bool).self) { group in
            for host in pending {
                group.addTask {
                    let cls = await HostClassifier.shared.classify(host: host, scope: scope)
                    return (host, cls, Self.shouldProxyHost(host: host, classification: cls, needsProxyHeaders: needsHeaders, hasOneTimeToken: oneTime, forcedProxyHosts: forced))
                }
            }
            var out: [String: (HostClass, Bool)] = [:]
            for await (host, cls, proxy) in group {
                out[host] = (cls, proxy)
            }
            return out
        }
        // F44：trivial 写锁改 withLock。判决与分类同批写（segmentURL 的
        // fail closed 回落要同时读到两张表）。
        stateLock.withLock {
            for (host, result) in decided {
                hostClassifications[host] = result.0
                hostSplitDecisions[host] = result.1
            }
        }
    }

    /// 分片/MAP 的最终 URL：判代理且代理已就绪 → 回环 URL；否则按 host 分类
    /// 决定（F25 fail closed）：
    /// - 干净 host：直连（DNS 干净，直连安全）；
    /// - 未知/毒 host：绝不静默直连——代理能铸回环地址就给回环地址
    ///   （监听没好时连不上会快速失败、走梯子，绝不把分片送去系统 DNS）；
    /// - 代理实例都不存在（启动两次都失败）时无回环地址可给，只能直连
    ///   并记一笔（最后一招；真正要修的是代理启动失败本身）。
    /// 分流表里没这 host：正常不应发生（computeHostSplitDecisions 在改写前
    /// 已分类播单里全部 host）；真发生了记一笔再直连，不静默。
    private func segmentURL(for absolute: URL) -> URL {
        guard splitEnabled, let host = absolute.host?.lowercased() else { return absolute }
        // F44：读锁改 withLock，一次取齐判决 + 分类 + 代理状态。
        let (proxyDecision, classification, proxy, ready) = stateLock.withLock {
            (hostSplitDecisions[host], hostClassifications[host], segmentProxy, segmentProxyReady)
        }
        guard proxyDecision == true else {
#if DEBUG
            if proxyDecision == nil {
                print("[HLSResourceLoader] segment host not classified, direct fallback host=\(host)")
            }
#endif
            return absolute
        }
        if let proxy, ready, proxy.isReady,
           let loopback = proxy.loopbackURL(for: absolute, kind: .segment) {
            return loopback
        }
        if classification == .clean {
            return absolute
        }
        if let proxy, let loopback = proxy.loopbackURL(for: absolute, kind: .segment) {
            return loopback
        }
#if DEBUG
        print("[HLSResourceLoader] segment proxy unavailable for non-clean host, direct fallback host=\(host)")
#endif
        return absolute
    }

    /// 分片代理的上游头：全量透传（F26）——旧代码只发非凭据头（UA + Referer），
    /// 但 needsProxyHeaders 恰恰是“这条线要凭据头才播”时才强制走代理，
    /// blanket 剥掉等于把要头的原因也剥掉了。凭据跨源泄漏由代理层
    /// 按源过滤（LoopbackProxyServer.upstreamHeaders：跨源上游跳过
    /// Cookie/Authorization 等敏感头，同源才带），不在这里先剥。
    private func proxyHeadersForSegments() -> [String: String] {
        allHeaders
    }

    /// 分片代理服务器：任一 host 判代理时建（只建一次；3 秒内没就绪就放弃，
    /// 判代理的段回落直连）。未开 split 或无 host 判代理时不建。
    /// F25：启动是单飞共享任务——并发 handle 不再各建各的、也不再
    /// “已有实例就直接返回”（旧代码 existing != nil 时连就绪都不等，
    /// 改写时代理还没好就回落直连）。所有调用方都 await 同一个启动任务，
    /// 只有它返回后改写才进行。一次启动失败（监听 3 秒没起来）时换一个
    /// 新 server 再试一次（各 3 秒）；两次都失败才认命，segmentURL 按
    /// host 分类决定回落（干净 host 直连，其余 fail closed）。
    private func ensureSegmentProxyIfNeeded() async {
        guard splitEnabled else { return }
        let startupTask: Task<Bool, Never>? = stateLock.withLock {
            guard hostSplitDecisions.values.contains(true) else { return nil }
            if let existing = segmentProxyStartupTask { return existing }
            let task = Task<Bool, Never> { [weak self] in
                guard let self else { return false }
                for _ in 0..<2 {
                    let server = LoopbackProxyServer(headers: self.proxyHeadersForSegments(), cookieScope: self.cookieScope, playlistCache: self.playlistCache, refreshHandler: self.refreshHandler)
                    self.stateLock.withLock { self.segmentProxy = server }
                    server.start { _ in }
                    if await server.waitUntilReady(timeout: 3) { return true }
                }
                return false
            }
            segmentProxyStartupTask = task
            return task
        }
        guard let startupTask else { return }
        let ready = await startupTask.value
        stateLock.withLock { segmentProxyReady = ready }
        if !ready {
#if DEBUG
            print("[HLSResourceLoader] segment proxy not ready after 2 attempts, proxy segments fail closed (see segmentURL)")
#endif
        }
    }

    /// URI="..."（有引号优先，无引号兜底）。返回（值，值在行内的精确 Range）——
    /// 调用方用 replacingCharacters(in:with:) 只换值本身；短 URI（"key"/"1"）
    /// 用全行 replacingOccurrences 会误伤同行 IV=/BYTERANGE=（P1-7）。
    private func extractURIValue(from line: String) -> (value: String, range: Range<String.Index>)? {
        if let start = line.range(of: "URI=\"") {
            let rest = line[start.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return (String(rest[..<end]), rest.startIndex..<end)
        }
        guard let range = line.range(of: "URI=") else { return nil }
        let rest = line[range.upperBound...]
        let end = rest.firstIndex(where: { $0 == "," || $0 == " " }) ?? rest.endIndex
        let value = String(rest[..<end])
        guard !value.isEmpty else { return nil }
        return (value, rest.startIndex..<end)
    }

    /// 播单里第一条 #EXT-X-KEY 的 URI（绝对路径字符串；重拉播单后找新签名用）。
    private func extractKeyURI(from text: String, baseURL: URL) -> String? {
        for line in text.components(separatedBy: .newlines) where line.hasPrefix("#EXT-X-KEY") {
            guard let (uri, _) = extractURIValue(from: line) else { continue }
            return absoluteURL(uri, base: baseURL).absoluteString
        }
        return nil
    }

    /// 相对路径按播单所在 URL 解析成绝对路径；已是绝对路径原样返回。
    private func absoluteURL(_ raw: String, base: URL) -> URL {
        if let absolute = URL(string: raw), absolute.scheme != nil {
            return absolute
        }
        return URL(string: raw, relativeTo: base)?.absoluteURL ?? base
    }

    // MARK: - 回填

    private func finish(_ loadingRequest: AVAssetResourceLoadingRequest, data: Data, contentType: String?, byteRangeAccessSupported: Bool, totalLength: Int?) {
        if let info = loadingRequest.contentInformationRequest {
            if let contentType {
                info.contentType = contentType
            }
            if let totalLength {
                info.contentLength = Int64(totalLength)
            }
            info.isByteRangeAccessSupported = byteRangeAccessSupported
        }
        loadingRequest.dataRequest?.respond(with: data)
        loadingRequest.finishLoading()
    }

    /// 206：服务端已按 Range 切好，total 从 Content-Range 取；
    /// 200：服务端没理 Range，自己按请求的 Range 切一片出来。
    /// P1-8：offset/length 加法用 addingReportingOverflow 钳制——
    /// 极大 requestedLength 会 trap 闪退；溢出时 total 记 nil、end 钳到文件尾。
    private func sliceForRange(data: Data, response: HTTPURLResponse, range: RequestedRange?) -> (Data, Int?) {
        guard let range else { return (data, data.count) }
        if response.statusCode == 206 {
            let (sum, overflow) = range.offset.addingReportingOverflow(data.count)
            let total = totalLength(from: response) ?? (overflow ? nil : sum)
            return (data, total)
        }
        let start = min(range.offset, data.count)
        let end: Int
        if let length = range.length {
            let (sum, overflow) = start.addingReportingOverflow(length)
            end = overflow ? data.count : min(sum, data.count)
        } else {
            end = data.count
        }
        return (data.subdata(in: start..<end), data.count)
    }

    private func totalLength(from response: HTTPURLResponse) -> Int? {
        guard let contentRange = response.value(forHTTPHeaderField: "Content-Range") else { return nil }
        // "bytes 0-99/1000" → 1000
        guard let slash = contentRange.lastIndex(of: "/") else { return nil }
        return Int(String(contentRange[contentRange.index(after: slash)...]))
    }

    private func supportsRange(response: HTTPURLResponse) -> Bool {
        if response.statusCode == 206 { return true }
        return response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
    }

    /// contentType 要填 UTI（不是 MIME）：按扩展名映射，认不出的留 nil 让 AVFoundation 嗅探。
    private func contentType(for url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4s", "m4v":
            return "public.mpeg-4"
        case "ts":
            return "public.mpeg-2-transport-stream"
        case "key":
            return "public.data"
        default:
            return nil
        }
    }

    // MARK: - 密钥判定与缓存

    private func isKeyURL(_ url: URL) -> Bool {
        if snapshotKnownKeyURLs().contains(url.absoluteString) { return true }
        if url.pathExtension.lowercased() == "key" { return true }
        return url.absoluteString.lowercased().contains("crypt.key")
    }

    private func cachedKey(_ url: URL) -> Data? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return keyCache[url.absoluteString]
    }

    private func cacheKey(_ url: URL, data: Data) {
        stateLock.lock()
        defer { stateLock.unlock() }
        keyCache[url.absoluteString] = data
    }

    private func snapshotKnownKeyURLs() -> Set<String> {
        stateLock.lock()
        defer { stateLock.unlock() }
        return knownKeyURLs
    }

    private func markKeyURL(_ url: URL) {
        stateLock.lock()
        defer { stateLock.unlock() }
        knownKeyURLs.insert(url.absoluteString)
    }

    private func currentPlaylistURL() -> URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return playlistURL
    }

    private func setPlaylistURL(_ url: URL) {
        stateLock.lock()
        defer { stateLock.unlock() }
        playlistURL = url
    }

    private func setFairPlayFlag() {
        stateLock.lock()
        defer { stateLock.unlock() }
        _encounteredFairPlay = true
    }

    /// 分层失败记录（供 markFailed 组分层错误上报，账本复用）。
    /// `url` 是本次失败的实际地址（播单/key/分片各自的地址——重定向后
    /// 的最终落点由调用方传 http.url ?? originalURL，host 不会错；P 通道
    /// 靠它查真正失败的 host，见 C6）。`requestURL` 是 map 的 key——被
    /// 问地址（不传时默认等于 url）：R10-1 统一身份——记录、清理、查找
    /// 三边都按被问地址（errorLog URI、线 URL、handle() 入口清用的都
    /// 是它）；以前 key 用落点时，新尝试的入口清清不到它、markFailed
    /// 的查找也查不到它（ChatGPT round-9 P2）。三个字段在同一把锁里
    /// 一次写全，markFailed 一次读全，不撕裂（P2-3.3）。R5-1：同时按
    /// URL 分记一份（_failuresByURL，上限 64 条）——单条“最近一次”
    /// 快照防撕裂但防不住跨请求归因，并发分片失败时 markFailed 要按
    /// 实际失败 URL 查。
    /// R8-2 生命周期：条目是该 URL 最新一次失败的记录，直到同一 URL
    /// 成功加载一次才清掉（见 clearFailure）；没有成功 intervening 时，
    /// 读到的仍是最新一次失败——那时该 URL 最新已知状态本就是失败。
    /// R9-1：handle() 入口先清一次——新 loadingRequest 是新尝试，本次
    /// 尝试的证据从零开始（含缓存命中早返）。R9-2：conflicted 的条目
    /// 码恒为 nil，直到成功加载或驱逐才解开。
    private func recordFailure(stage: PlaybackFailureStage, statusCode: Int?, url: URL, requestURL: URL? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let snapshot = PlaybackFailureSnapshot(stage: stage, statusCode: statusCode, url: url)
        _lastFailure = snapshot
        // R10-1：key 是被问地址，不是落点——snapshot.url 仍是落点
        //（P 通道探 host 用它），key 与 url 是两个身份，别混了。
        let key = (requestURL ?? url).absoluteString
        // R8-1（改 R7-2 的粘住规则）：只有两个具体状态码不一致才算
        // 含糊、置 nil——nil 码不是证据，不参与含糊判定。
        // R9-2：冲突的 nil 是粘住的——一旦两具体码打架置了 conflicted，
        // 后来再来具体码也不恢复（第三个 404 可能只是另一并发请求的
        // 结果，不能证明当前尝试就是 404）；只有成功加载
        //（clearFailure）或 LRU 驱逐才能解开。取舍是故意的：误快切
        //（把能播的线切掉）比走通用梯子（对缺失源多试几个引擎、慢一点）
        // 更伤播放；URL 若真的持续 404、某次成功清掉之前，快切一直不
        // 开——这是为正确性付的代价。
        // 真值表（旧 / 新 / 存，C = 已冲突）：404/404→404；403/403→
        // 403；404/403→nil+C；403/404→nil+C；nil/404→404；404/nil→
        // 404；nil/nil→nil；(nil,C)/404→nil+C；(nil,C)/403→nil+C；
        // (nil,C)/nil→nil+C。无冲突时 R8-1 的 7 行原样成立。
        // stage/url 仍取最新一次——同 URL 的 stage 由 URL 本身决定，
        // 不会串到别的请求。
        var stored = snapshot
        if let existing = _failuresByURL[key] {
            if existing.conflicted {
                // 已冲突：保持 nil + conflicted，不论新码是什么。
                stored.statusCode = nil
                stored.conflicted = true
            } else if let existingCode = existing.statusCode, let newCode = snapshot.statusCode {
                if existingCode != newCode {
                    stored.statusCode = nil
                    stored.conflicted = true
                }
            } else if let existingCode = existing.statusCode {
                stored.statusCode = existingCode
            }
        }
        _failuresByURL[key] = stored
        _failureURLOrder.removeAll(where: { $0 == key })
        _failureURLOrder.append(key)
        while _failureURLOrder.count > Self.maxFailuresByURL {
            let oldest = _failureURLOrder.removeFirst()
            _failuresByURL.removeValue(forKey: oldest)
        }
    }

    /// 清掉某 URL 的失败条目（R8-2）：该 URL 成功加载一次后，旧的失败
    /// 记录就是陈旧的——再留着，后来另一场失败没自己的证据时兜底会读
    /// 到它、误走 404/410 梯子（ChatGPT P2-1：被容忍的重载 404 残留）。
    /// R9-1：handle() 入口也调它——新尝试开始时先清旧条目（含缓存命中
    /// 早返）。清条目同时清掉 R9-2 的 conflicted 标志（整条删掉）。
    /// 只清按 URL 分记的那份；_lastFailure 不动（它的派生属性在 loader
    /// 外已无读者）。与 recordFailure 同款锁规矩：自己拿锁，调用时不
    /// 许已持锁（handle() 里各调用点都不持锁）。
    /// 注意不做 consume-on-read：播放器失败可以不走拦截器（直连分片失
    /// 败不进 recordFailure——errorLog URI 路径就是为它存在的），消费
    /// 会饿死后来的直连失败查找；条目须留到成功 supersede 它为止。
    private func clearFailure(for url: URL) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let key = url.absoluteString
        _failuresByURL.removeValue(forKey: key)
        _failureURLOrder.removeAll(where: { $0 == key })
    }

    /// 预检记录：只记第一次拉 playlist 的结果（直接用、不丢弃）。
    private func recordPreflight(statusCode: Int, isM3U8: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if _preflightPlaylistStatusCode == nil {
            _preflightPlaylistStatusCode = statusCode
            _preflightPlaylistIsM3U8 = isM3U8
        }
    }

    // MARK: - 任务管理

    private func storeTask(_ task: Task<Void, Never>, for loadingRequest: AVAssetResourceLoadingRequest) {
        stateLock.lock()
        defer { stateLock.unlock() }
        tasks[ObjectIdentifier(loadingRequest)] = task
    }

    private func task(for loadingRequest: AVAssetResourceLoadingRequest) -> Task<Void, Never>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tasks[ObjectIdentifier(loadingRequest)]
    }

    private func removeTask(for loadingRequest: AVAssetResourceLoadingRequest) {
        stateLock.lock()
        defer { stateLock.unlock() }
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))
    }

    // MARK: - 日志与错误

    /// DEBUG 只记密钥 host、状态码、字节数，不记完整签名值。
    private func logKey(host: String?, status: Int, bytes: Int) {
#if DEBUG
        print("[HLSResourceLoader] key host=\(host ?? "-") status=\(status) bytes=\(bytes)")
#endif
    }

    private static func httpError(status: Int, detail: String? = nil) -> NSError {
        let message = detail ?? "播放资源请求失败（HTTP \(status)）"
        return NSError(domain: "HLSResourceLoader", code: status, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func keyAuthError(status: Int) -> NSError {
        NSError(domain: "HLSResourceLoader", code: status, userInfo: [NSLocalizedDescriptionKey: "密钥请求被拒（HTTP \(status)），签名可能已过期"])
    }

    private static func fairPlayError() -> NSError {
        NSError(domain: "HLSResourceLoader", code: -1, userInfo: [NSLocalizedDescriptionKey: "这条线路用了 FairPlay 加密（skd://），当前播放器不支持"])
    }
}

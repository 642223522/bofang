import Foundation
import CryptoKit

/// hev1 编解码探针：MP4 直链在走 AVPlayer 之前，先取文件头读视频轨 stsd，
/// 确认是 hev1 才切软解。只做元数据取回（头 + 有界 moov 补取），不下媒体。
/// 失败一律返回 .unknown（调用方回现有路由，fail open）。
/// 缓存只存确定性解析结果；瞬时失败不缓存；键是 URL 的 SHA-256
/// （编解码是文件本身的属性，不随请求头变；见 cacheKey 注释）。
/// 单次探针总预算 2 秒（绝对死线，ChatGPT 审 bug P1-4）：从探针开始算，
/// 两次取回共享这 2 秒，超时即 .unknown。
enum HEV1Probe {

    /// 探针总预算 2 秒（绝对死线；ChatGPT/Gemini：0.5–3 秒，超时即回落默认路由）。
    /// 用 Duration 存：ContinuousClock + 只接受 Duration，TimeInterval/Double
    /// 传给 .seconds 编译不过——Gemini 终审抓到的真编译错。
    private static let probeBudget: Duration = .seconds(2)
    /// 首取头长度 64KB（moov 在头时 stsd 多半在内；不够再有界补取）。
    private static let headLength = 65536
    /// moov 补取上限 512KB（ChatGPT/Gemini：256–512KB；超了判 unknown，不下整文件）。
    private static let moovFetchCap = 512 * 1024
    /// 缓存：上限 64 条，TTL 120 秒（ChatGPT v4 P2-5：短 TTL 界定过期风险窗口；
    /// 同一详情页内的多次路由与失败恢复都在秒级，120 秒足够）。
    private static let cacheLimit = 64
    private static let cacheTTLSeconds: TimeInterval = 120

    private struct CacheEntry {
        let codec: MP4MoovParser.MP4VideoCodec
        let expiresAt: Date
    }

    private static let lock = NSLock()
    private static var cache: [String: CacheEntry] = [:]
    /// 单飞：在途探针按 key 去重（同 key 并发只发一次请求）。
    private static var inflight: [String: Task<MP4MoovParser.MP4VideoCodec, Never>] = [:]

    /// 同步查缓存：只读已缓存的确定性结果（未过期才回），不发请求。
    /// 供 engine(for:) 在路由时同步查——已探过 hev1 的线，所有 routeLine
    /// 调用点（含失败恢复切线）自动走软解，不用等探针。
    /// 键只用 URL（见 cacheKey）：探针与播放器用同一键，不会因头不同而 miss。
    static func cachedCodec(for urlString: String, headers: [String: String]) -> MP4MoovParser.MP4VideoCodec? {
        let key = cacheKey(urlString: urlString)
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key], entry.expiresAt > Date() else { return nil }
        return entry.codec
    }

    /// 探针入口：取线上的编解码分类。只对直链 MP4 调用（调用方先判形态与引擎）。
    /// - Parameters:
    ///   - urlString: 直链 MP4 地址。
    ///   - headers: 与播放相同的有效头（Referer/Cookie/UA 等；探针无头会误判）。
    /// - Returns: 确定性分类；任何失败（网络错、超时、解析不出、moov 在尾、超大）都回 .unknown。
    static func codec(for urlString: String, headers: [String: String]) async -> MP4MoovParser.MP4VideoCodec {
        let key = cacheKey(urlString: urlString)
        lock.lock()
        if let entry = cache[key], entry.expiresAt > Date() {
            lock.unlock()
            return entry.codec
        }
        if let existing = inflight[key] {
            lock.unlock()
            return await existing.value
        }
        // 绝对死线从这里起算（单调时钟），属于这次共享的在途探针，不因等候者重启。
        let deadline = ContinuousClock.now + probeBudget
        let task = Task.detached(priority: .userInitiated) {
            await fetchCodec(urlString: urlString, headers: headers, deadline: deadline)
        }
        inflight[key] = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        inflight.removeValue(forKey: key)
        // 只缓存确定性结果（hev1/hvc1/avc1/other）；.unknown 是失败/未探到，不缓存。
        if result != .unknown {
            if cache.count >= cacheLimit {
                let now = Date()
                cache = cache.filter { $0.value.expiresAt > now }
                if cache.count >= cacheLimit {
                    let sorted = cache.sorted { $0.value.expiresAt < $1.value.expiresAt }
                    for (k, _) in sorted.prefix(cache.count - cacheLimit + 1) {
                        cache.removeValue(forKey: k)
                    }
                }
            }
            cache[key] = CacheEntry(codec: result, expiresAt: Date().addingTimeInterval(cacheTTLSeconds))
        }
        lock.unlock()
        return result
    }

    /// 缓存键：只用 URL 的 SHA-256（不存原始凭证，也不含头）。
    /// 编解码是文件本身的属性（同一 URL 就是同一文件），不随 Referer/Cookie/UA 变；
    /// 头只影响“能不能拿到文件”，不影响“文件是什么编解码”。
    /// 键里不含头的另一原因（ChatGPT 审 bug P1-6c）：探针用 interceptedHeaders，
    /// 而播放器 buildLayer 拿到的是 currentHeaders（软解线走的是 Referer+UA 的
    /// 最小集，与 interceptedHeaders 不同）——键里含头会导致 buildLayer 查不到
    /// 探针存的结果，hev1 漏切软解、继续黑屏。只用 URL，两边永远对得上。
    /// 显式策略（ChatGPT 终审 P2-5 + v4 P2-5）：URL-only 是对“直链视频文件 URL”的策略，
    /// 不是普遍假设——这类 URL 是模块每次进详情页现取的、按视频签名的文件地址
    /// （如 javquick 的 /watch?token= 回的轮换 .cfd 直链），同一 URL 字符串
    /// 在这些站上不复用于不同内容；单飞共享（同 URL 并发共用首次调用者的任务）
    /// 亦然。残余风险如实记下：若某站真在 TTL（120 秒）内换了同一 URL 的内容，
    /// 过期 .hev1 会把非 HEV1 文件送进 KSPlayer 纯软解（能播、慢一点），
    /// 过期 .avc1 会把 HEV1 文件送回 AVPlayer（原来的黑屏）；最坏是选错播放器，
    /// 不会崩溃、不丢数据。TTL 即风险窗口上限。
    private static func cacheKey(urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 取头 + 解析：一次 Range 取头（64KB），moov 在头内且 stsd 在内即判；
    /// moov 伸出头且总量在上限内时一次有界补取；其它情况一律 .unknown。
    /// 两次取回共享 deadline 的剩余预算（ChatGPT 审 bug P1-4）。
    /// 死线硬边界（ChatGPT 终审 P1-3）：整个探针与死线竞速——死线到即取消
    /// 在途取回并回 .unknown（P2-7 的 detached 任务也因此在死线处收敛，
    /// 调用方放弃后最多再跑到死线，不会无限滞留）。
    private static func fetchCodec(urlString: String, headers: [String: String], deadline: ContinuousClock.Instant) async -> MP4MoovParser.MP4VideoCodec {
        await withTaskGroup(of: MP4MoovParser.MP4VideoCodec.self) { group in
            group.addTask {
                await fetchCodecInner(urlString: urlString, headers: headers, deadline: deadline)
            }
            group.addTask {
                if deadline > ContinuousClock.now {
                    try? await Task.sleep(until: deadline, tolerance: .zero)
                }
                return .unknown
            }
            let result = await group.next() ?? .unknown
            group.cancelAll()
            return result
        }
    }

    private static func fetchCodecInner(urlString: String, headers: [String: String], deadline: ContinuousClock.Instant) async -> MP4MoovParser.MP4VideoCodec {
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https" else { return .unknown }
        // ① 取头 64KB（Range；服务器忽略 Range 时用字节上限截断，绝不下全文件）。
        guard let head = await fetchRange(url: url, headers: headers, offset: 0, length: headLength, deadline: deadline) else { return .unknown }
        if Task.isCancelled { return .unknown }
        // 死线后取到的数据不许用来分类（P1-3：显式死线检查）。
        guard ContinuousClock.now <= deadline else { return .unknown }
        // ② 头里定位 moov（fileLength 传 nil：尾部 moov 不推断，直接判 unknown）。
        guard let moovRange = MP4MoovParser.moovRange(in: head, fileLength: nil) else { return .unknown }
        // 头里已有的 moov 部分（moov 可能伸出头）。
        let headMoovEnd = min(moovRange.upperBound, head.count)
        guard headMoovEnd > moovRange.lowerBound else { return .unknown }
        let headMoov = head.subdata(in: moovRange.lowerBound..<headMoovEnd)
        // ③ 头内能判即判（SOE-312 的 stsd 在头内 437 字节处，走这里）。
        // 非 hev1 结论只有整条 moov 都在头里时才可信（ChatGPT v3 P1）：
        // 头里一条完整 avc1 轨 + 伸出头的 moov 里还藏着 hev1 轨时，
        // 直接返回 avc1 会漏判；hev1 确认可立即返回（软解通吃）。
        let headCodec = MP4MoovParser.videoCodec(in: headMoov)
        // 解析也可能跨过死线（ChatGPT v4 V3）：分类前再验一次死线。
        guard ContinuousClock.now <= deadline else { return .unknown }
        if headCodec == .hev1 { return headCodec }
        if headCodec != .unknown && moovRange.upperBound <= head.count { return headCodec }
        // ④ 头内判不出、moov 伸出头、且 moov 总量在上限内：一次有界补取剩余 moov 再判。
        guard moovRange.upperBound > head.count, moovRange.count <= moovFetchCap else { return .unknown }
        let remaining = moovRange.count - (head.count - moovRange.lowerBound)
        guard remaining > 0 else { return .unknown }
        guard let extra = await fetchRange(url: url, headers: headers, offset: head.count, length: remaining, deadline: deadline) else { return .unknown }
        if Task.isCancelled { return .unknown }
        guard ContinuousClock.now <= deadline else { return .unknown }
        var moovData = headMoov
        moovData.append(extra)
        guard moovData.count >= 8 else { return .unknown }
        // 补取后同样：只有整条 moov 到手才接受非 hev1 结论
        // （服务器短给时 moovData 仍截断，判 unknown 不误判）。
        let fullCodec = MP4MoovParser.videoCodec(in: moovData)
        // 补取后分类前同样验死线（ChatGPT v4 V3）。
        guard ContinuousClock.now <= deadline else { return .unknown }
        if fullCodec == .hev1 { return .hev1 }
        if fullCodec != .unknown && moovData.count >= moovRange.count { return fullCodec }
        return .unknown
    }

    /// 有界 Range 取回：只读到请求的 length 字节即停（服务器忽略 Range 回 200
    /// 全文件时也不下全文件）。返回 nil = 网络错/超时/状态非 200/206/读不到字节/
    /// Range 响应校验不过（ChatGPT 审 bug P1-1、终审 P1-2）。
    /// 每次取回的预算 = deadline 剩余时间（不是固定的 2 秒），两次取回共享总预算；
    /// 预算不设下限（ChatGPT 终审 P1-3：0.1 秒下限会超死线）。
    /// 路由（ChatGPT 终审 P1-4 + v3 P2 + v4 P1 + v5 P1-1）：平时走自己的有界直连（到量即停）；host 已知
    /// 直连不可靠（强制 host / 熔断）时直接走 App 传输；直连没拿到可用字节时，
    /// 无论状态是 200/206 还是错误/无响应头，剩余预算内再走一次 App 传输兜底
    /// （状态不证明拿到了可用字节：200 可能是挑战页，206 可能是错 Range）。
    /// v5 P1-1：光“有数据”还不够——offset == 0 的取回须过 looksLikeMP4Head
    /// 才是可用数据（200 挑战页/登录页也有非空体）；不过就当没拿到，走兜底。
    /// 三种情况失败都是 fail open（回 nil → AVPlayer），不回归。
    private static func fetchRange(url: URL, headers: [String: String], offset: Int, length: Int, deadline: ContinuousClock.Instant) async -> Data? {
        guard offset >= 0, length > 0 else { return nil }
        guard deadline - ContinuousClock.now > .zero else { return nil }
        // 已知直连不可靠的 host：直接走 App 传输，不浪费直连。
        if DiagnosticHTTPClient.shared.needsAppTransport(host: url.host) {
            let data = await fetchRangeViaAppTransport(url: url, headers: headers, offset: offset, length: length, deadline: deadline)
            return validatedHead(data, offset: offset)
        }
        let direct = await fetchRangeDirect(url: url, headers: headers, offset: offset, length: length, deadline: deadline)
        if let data = validatedHead(direct.data, offset: offset) { return data }
        // 直连没拿到可用字节就一律走一次 App 传输兜底（ChatGPT v4 P1）：
        // 状态 200/206 不证明拿到了可用字节——可能是挑战页、错 Range、
        // 空体或 Range 校验不过；DoH/强制传输/代理可能走得通。
        // 剩余预算内只试一次，失败即 fail open。
        let viaApp = await fetchRangeViaAppTransport(url: url, headers: headers, offset: offset, length: length, deadline: deadline)
        return validatedHead(viaApp, offset: offset)
    }

    /// 取回数据的最后一道内容门（ChatGPT v5 P1-1）：offset == 0 的取回，
    /// 首个 box 结构须像 MP4（ftyp/moov/free 等）才算可用数据；挑战页/
    /// 登录页/错误页（HTML 体）直接判不可用，调用方走 App 传输兜底。
    /// offset > 0 的补取是 moov 续段、不是 box 开头，不验。
    /// 206 也要验：Content-Range 合法只证明区间对，不证明体是目标文件。
    private static func validatedHead(_ data: Data?, offset: Int) -> Data? {
        guard let data else { return nil }
        if offset == 0, !MP4MoovParser.looksLikeMP4Head(data) { return nil }
        return data
    }

    /// 有界直连：delegate 版 data task，到量即 cancel；data(for:) 会把整响应
    /// 当内存下完，不能用。返回（数据，响应状态码——nil 表示没拿到响应头；
    /// 状态码目前调用方不用（只按有无可用数据决定是否兜底，ChatGPT v4 P1），
    /// 保留供诊断）。
    private static func fetchRangeDirect(url: URL, headers: [String: String], offset: Int, length: Int, deadline: ContinuousClock.Instant) async -> (data: Data?, statusCode: Int?) {
        guard offset >= 0, length > 0 else { return (nil, nil) }
        // 剩余预算：死线已过直接失败，不发请求（不设下限，见 fetchRange）。
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return (nil, nil) }
        let budgetSeconds = remaining / .seconds(1)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // Range 最后设：线上头理论上不会带 Range，但万一带了也不能盖掉探针的窗口。
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        // 双重超时：request.timeoutInterval（空闲超时）+ session 的
        // timeoutIntervalForResource（整个资源的总时长，慢速涓流也逃不掉——
        // ChatGPT 审 bug P1-4：单靠 timeoutInterval 挡不住涓流）。
        request.timeoutInterval = budgetSeconds
        // 取消处理器：死线竞速取消本任务时停掉在途的 URLSession（P1-3）；
        // fetcher 未建好就被取消时不启动（见 continuation 里的 isCancelled 检查
        // 与 BoundedFetcher.start 里的 resume 前检查）。
        /// 安装盒（ChatGPT v3 P1）：fetcher 安装与取消必须原子——
        /// onCancel 与安装方跨线程读写同一个 var 是数据竞争，且取消先到时
        /// 后安装的 fetcher 必须直接取消、不得 start。
        final class FetcherBox: @unchecked Sendable {
            private let lock = NSLock()
            private var fetcher: BoundedFetcher?
            private var cancelled = false
            /// 安装；已取消则立即取消该 fetcher 并返回 false（调用方不 start）。
            @discardableResult
            func install(_ f: BoundedFetcher) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled {
                    f.cancel()
                    return false
                }
                fetcher = f
                return true
            }
            /// 取消已装的；未装则记下，稍后的 install 直接取消。
            func cancel() {
                lock.lock()
                let f = fetcher
                cancelled = true
                lock.unlock()
                f?.cancel()
            }
        }
        let box = FetcherBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: (nil, nil))
                    return
                }
                let fetcher = BoundedFetcher(limit: length, expectedOffset: offset, resourceTimeout: budgetSeconds) { data, statusCode in
                    continuation.resume(returning: (data: data, statusCode: statusCode))
                }
                // 原子安装：取消已到时 install 内部直接取消 fetcher（其 finish
                // 会恢复 continuation），这里不再 start。
                if box.install(fetcher) {
                    fetcher.start(request: request)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// App 传输路（DiagnosticHTTPClient.stream：DoH-first、强制传输、代理感知，
    /// 与模块取流同一条路）。只在两类情况用：host 已知直连不可靠，或直连没
    /// 拿到可用字节（无论状态，见 fetchRange）。注意 stream() 的
    /// URLSession 分支是缓冲的（收齐再成流，档位上限 4MB，超了直接抛错不回流）
    /// ——Range 不被接受的大文件在那条分支上拿不到头几 KB；但那时本来也只能
    /// fail open，不回归。DoH 分支是真流式，读到 length 字节即停。
    /// 取消传播已核实（ChatGPT v3 P1）：stream() 三路都响应取消——DoH/代理路
    /// 经 driveConnection 的 withTaskCancellationHandler + NWConnection 同步取消，
    /// URLSession 路经 runURLSessionOnce 的 RaceBox（onCancel 即取消底层任务），
    /// 且三路各有自己的超时（≤ 剩余预算）；外层死线竞速取消时这里立即收敛，
    /// 循环内每块还另有死线检查。
    private static func fetchRangeViaAppTransport(url: URL, headers: [String: String], offset: Int, length: Int, deadline: ContinuousClock.Instant) async -> Data? {
        guard offset >= 0, length > 0 else { return nil }
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return nil }
        // 已取消就别发起 stream 请求（Gemini v3 终审小点；死线竞速本来也会在 2 秒处收敛）。
        guard !Task.isCancelled else { return nil }
        let budgetSeconds = remaining / .seconds(1)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        // 不设 request.timeoutInterval：stream() 有显式 timeout 参数时自己算
        // totalDeadline = min(timeout, 30) 并覆盖 timeoutInterval（Gemini v4：
        // 这里设了也会被 stream() 盖掉，是死代码）；死线由 timeout 参数 + 外层
        // 竞速 + 各分支自己的超时三重兜底。
        do {
            let (response, stream) = try await DiagnosticHTTPClient.shared.stream(
                for: request, source: "hev1-probe", timeout: budgetSeconds, tier: .playlist)
            // 响应头先验状态：只接受 200/206，offset>0 只接受 206。
            guard response.statusCode == 200 || response.statusCode == 206,
                  expectedOffsetAllows(response.statusCode, expectedOffset: offset) else { return nil }
            let contentRange = response.value(forHTTPHeaderField: "Content-Range")
                .flatMap { parseContentRange($0) }
            var data = Data()
            data.reserveCapacity(min(length, 65536))
            for try await chunk in stream {
                // 每块都显式验死线（ChatGPT v3 P1）：流挂起等下一块时，
                // 外层竞速的取消会经 stream() 各分支传进来（DoH/代理路
                // driveConnection 的 withTaskCancellationHandler + NWConnection
                // 同步取消；URLSession 路 runURLSessionOnce 的 RaceBox），
                // 这里再加一道死线检查，双保险。
                guard ContinuousClock.now <= deadline else { return nil }
                let take = min(chunk.count, length - data.count)
                if take > 0 {
                    data.append(chunk[chunk.startIndex..<(chunk.startIndex + take)])
                }
                // 够了立即停，不等下一块（服务器忽略 Range 回整文件时下一块可能很久才到）。
                if data.count >= length { break }
                if Task.isCancelled { return nil }
            }
            guard ContinuousClock.now <= deadline else { return nil }
            let truncated = data.count >= length
            guard validateRangeResponse(
                statusCode: response.statusCode, contentRange: contentRange,
                dataCount: data.count, expectedOffset: offset,
                length: length, truncated: truncated) else { return nil }
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }

    /// 状态与 offset 的关系：offset==0 接受 200/206；offset>0 只接受 206。
    private static func expectedOffsetAllows(_ statusCode: Int, expectedOffset: Int) -> Bool {
        if expectedOffset > 0 { return statusCode == 206 }
        return statusCode == 200 || statusCode == 206
    }

    /// Range 响应校验（ChatGPT 审 bug P1-1、终审 P1-2；直连与 App 传输两路共用）：
    /// - 状态：offset==0 接受 200（整文件回，无 Content-Range 可验）或 206；
    ///   offset>0 只接受 206。
    /// - 206 须带可解析的 Content-Range，且起点 == 请求 offset。
    /// - total 一致性：total 为数字时须 > end（end 是 0-based 末字节）。
    /// - truncated（已拿到请求长度）：声明范围至少覆盖整个请求长度。
    /// - 正常结束：声明长度须 == 实际数据，且要么覆盖整个请求长度，要么是
    ///   文件尾（total 已知且 end == total-1，文件在窗口内结束）。
    /// - 200（offset==0）：整文件回，直接接受（解析层按截断/不确定处理）。
    private static func validateRangeResponse(
        statusCode: Int,
        contentRange: (start: Int, end: Int, total: Int?)?,
        dataCount: Int,
        expectedOffset: Int,
        length: Int,
        truncated: Bool
    ) -> Bool {
        guard dataCount > 0 else { return false }
        if statusCode == 200 {
            return expectedOffset == 0
        }
        guard statusCode == 206,
              let parsed = contentRange,
              parsed.start == expectedOffset else { return false }
        // total 一致性：有 total 时它须大于 end。
        if let total = parsed.total {
            guard total > parsed.end else { return false }
        }
        // 溢出安全（ChatGPT v4 P2）：服务端可控的 end 可能是 Int.max，
        // end - start + 1 会 trap 崩溃；用 reporting-overflow 算，溢出即拒。
        let difference = parsed.end.subtractingReportingOverflow(parsed.start)
        guard !difference.overflow else { return false }
        let lengthResult = difference.partialValue.addingReportingOverflow(1)
        guard !lengthResult.overflow else { return false }
        let claimedLength = lengthResult.partialValue
        guard claimedLength > 0 else { return false }
        if truncated {
            // 到量截断：声明范围至少覆盖整个请求长度。
            return claimedLength >= length
        }
        // 正常结束：声明长度须等于实际数据。
        guard claimedLength == dataCount else { return false }
        if claimedLength == length { return true }
        // 文件尾：total 已知且 end == total-1，文件在窗口内结束。
        if let total = parsed.total,
           parsed.end == total - 1,
           total - 1 < expectedOffset + length - 1 {
            return true
        }
        return false
    }

    /// Content-Range 解析："bytes <start>-<end>/<total>" → (start, end, total)。
    /// 格式不对返回 nil（调用方按校验失败处理）。
    private static func parseContentRange(_ value: String) -> (start: Int, end: Int, total: Int?)? {
        // 例："bytes 65536-131071/4227861" 或 "bytes 0-65535/*"。
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("bytes ") else { return nil }
        let rest = String(trimmed.dropFirst("bytes ".count))
        let slashParts = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }
        let rangePart = String(slashParts[0])
        let totalPart = String(slashParts[1])
        let dashParts = rangePart.split(separator: "-", omittingEmptySubsequences: false)
        guard dashParts.count == 2,
              let start = Int(dashParts[0]), let end = Int(dashParts[1]),
              start >= 0, end >= start else { return nil }
        let total: Int?
        if totalPart == "*" {
            total = nil
        } else if totalPart.isEmpty {
            // 空 total 不是“未知”（ChatGPT v3 P2）："bytes 0-65535/" 必须拒，
            // 不能当 * 用。
            return nil
        } else {
            guard let t = Int(totalPart), t >= 0 else { return nil }
            total = t
        }
        return (start: start, end: end, total: total)
    }

    /// 有界取回器：delegate 收数据，到量即 cancel 任务；超时由 request 与
    /// session 的 timeoutInterval 兜底（总时长 timeoutIntervalForResource）。
    /// 只在“成功拿到完整请求范围”时回数据（ChatGPT 审 bug P1-5）：
    /// 到量 cancel 是成功；服务器正常结束（无错）是成功；超时/断网/非预期
    /// cancel 是失败，回 nil。Range 响应校验（ChatGPT 审 bug P1-1）：
    /// 非零 offset 必须 206 且 Content-Range 起点等于请求 offset；零 offset
    /// 接受 200（文件头）或 206（起点须为 0）。
    private final class BoundedFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private let expectedOffset: Int
        private let resourceTimeout: TimeInterval
        private let completion: (Data?, Int?) -> Void
        private var data = Data()
        private var statusCode: Int?
        private var contentRange: String?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var finished = false
        /// 已取消标志（ChatGPT v3 P1）：start() 与 cancel() 在同一把锁内
        /// 判定/置位，安装与取消原子。
        private var cancelled = false
        /// 到量标志：收到 limit 字节后主动 cancel——这是唯一的“预期 cancel”，算成功。
        private var reachedLimit = false
        private let lock = NSLock()

        init(limit: Int, expectedOffset: Int, resourceTimeout: TimeInterval, completion: @escaping (Data?, Int?) -> Void) {
            self.limit = limit
            self.expectedOffset = expectedOffset
            self.resourceTimeout = resourceTimeout
            self.completion = completion
        }

        func start(request: URLRequest) {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = resourceTimeout
            config.timeoutIntervalForResource = resourceTimeout
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request)
            // 安装与取消原子（ChatGPT v3 P1）：task/session 在锁内一次装好，
            // 并在同一把锁内判定是否已取消/已完成——取消先赢就不 resume；
            // 判定后才到的取消会取消已装好的 task，resume 一个已取消的任务
            // 不发任何字节（URLSession 语义），只剩无害空转。
            lock.lock()
            self.session = session
            self.task = task
            if cancelled || finished || Task.isCancelled {
                cancelled = true
                lock.unlock()
                // 取消先到：刚建的 session/task 还没 resume，但 finish 已因
                // finished == true 直接返回、不会替我们清理——这里必须显式
                // 取消，否则 session（delegate 是 self，self 又持有 session）
                // 泄漏（ChatGPT v6 P2）。
                task.cancel()
                session.invalidateAndCancel()
                finish(success: false)
                return
            }
            lock.unlock()
            task.resume()
        }

        /// 外部取消（死线竞速）：停掉任务与会话并完成回调（只完成一次，见 finish）。
        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            let session = self.session
            lock.unlock()
            task?.cancel()
            session?.invalidateAndCancel()
            finish(success: false)
        }

        /// 完成并回调：success 为 true 才回数据，否则回 nil，同时回响应状态码
        /// （nil = 没拿到响应头；调用方按有无可用数据决定是否走 App 传输兜底，
        /// 状态码只作诊断）。
        /// 调用方：到量 cancel（reachedLimit）与正常结束（无错）传 true；
        /// 非 200/206、Range 校验不过、超时/断网/非预期 cancel 传 false。
        /// 回调与数据在锁内一次性取走（Gemini 终审：cancel/invalidate 放锁外
        /// 两线程可能各调一次；cancel 本身幂等、无错判，但按它说的收紧）。
        private func finish(success: Bool) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let cb = completion
            let payload = (success && !data.isEmpty) ? data : nil
            let code = statusCode
            let task = self.task
            let session = self.session
            lock.unlock()
            task?.cancel()
            session?.invalidateAndCancel()
            cb(payload, code)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            // 已完成后来到的响应头不再碰状态（ChatGPT v6 P2：迟到回调防护）。
            lock.lock()
            let done = finished
            lock.unlock()
            if done {
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(success: false)
                return
            }
            // 拿到响应头了（任何状态都记下状态码，供诊断；是否走 App 传输
            // 兜底只看最终有没有可用数据，不看状态）。
            // 状态写锁内（Gemini v3 终审：delegate 回调与外部 cancel() 跨线程读写
            // 同一份状态是数据竞争；@unchecked Sendable 不兜底，必须全上锁）。
            // 头扫描不碰共享状态，放锁外做，锁内只做一次写。
            var rangeHeader: String?
            for (key, value) in http.allHeaderFields {
                if let k = key as? String, k.lowercased() == "content-range",
                   let v = value as? String {
                    rangeHeader = v
                    break
                }
            }
            lock.lock()
            // 锁内再验一次 finished：早先的检查与这次写之间取消可能已到，
            // 已完成就不再写状态（ChatGPT v7 要求核实的点——确认原先没验，
            // 这里补上；finish 后没人再读这两个值，但写了就是脏状态）。
            if !finished {
                statusCode = http.statusCode
                contentRange = rangeHeader
            }
            lock.unlock()
            // 只接受 200/206：其它 2xx（如 204）没有可用体，收到响应头就拒，
            // 不读体（Gemini 终审收紧；之前是 200...299，靠后校验才拒）。
            // offset > 0 时只接受 206（服务器忽略 Range 回 200 文件头必须拒）。
            let statusOK: Bool
            if expectedOffset > 0 {
                statusOK = http.statusCode == 206
            } else {
                statusOK = http.statusCode == 200 || http.statusCode == 206
            }
            guard statusOK else {
                completionHandler(.cancel)
                finish(success: false)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            // 到量即停：只留前 limit 字节，多的丢掉并 cancel（预期 cancel）。
            // 到量时也要过 Range 校验（服务器忽略 Range 回 200 文件头时，
            // 截断到的数据是文件头、不是要的 moov 尾——ChatGPT 审 bug P1-1）。
            // 读写 data/reachedLimit 全上锁（Gemini v3 终审）；finish 放锁外调，
            // 它自己会再上锁取 finished/data，锁内调 finish 会死锁。
            lock.lock()
            // 已完成后来到的数据不再追加（ChatGPT v6 P2：迟到回调防护）。
            if finished {
                lock.unlock()
                return
            }
            let remaining = limit - self.data.count
            if remaining <= 0 {
                lock.unlock()
                task?.cancel()
                finish(success: validateRangeResponse(truncated: true))
                return
            }
            if data.count <= remaining {
                self.data.append(data)
            } else {
                self.data.append(data.prefix(remaining))
            }
            let reached = self.data.count >= limit
            if reached { reachedLimit = true }
            lock.unlock()
            if reached {
                task?.cancel()
                finish(success: validateRangeResponse(truncated: true))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            // 只有两种成功：到量 cancel（reachedLimit，数据已够——但仍须过 Range
            // 校验，见 didReceive data）或服务器正常结束（无错，须过 Range 校验）。
            // 超时/断网/其它错误（error != nil 且不是到量 cancel）一律失败——
            // 部分数据不能当成功用（ChatGPT 审 bug P1-5）。
            // 注意：到量 cancel 时 error 是 NSURLErrorCancelled，但 reachedLimit 已为 true，
            // 走第一条，不会被误判为失败。
            // reachedLimit 锁内读（Gemini v3 终审：didComplete 与 didReceive data 跨回调读写）。
            lock.lock()
            let reached = reachedLimit
            lock.unlock()
            if reached {
                finish(success: validateRangeResponse(truncated: true))
                return
            }
            if let error {
                // 非预期 cancel（非到量）与超时/断网都算失败。
                _ = error
                finish(success: false)
                return
            }
            // 无错：服务器正常结束。校验 Range 响应再决定成败。
            finish(success: validateRangeResponse(truncated: false))
        }

        /// Range 响应校验：走共用的静态校验（见 HEV1Probe.validateRangeResponse，
        /// 直连与 App 传输两路同一套规则）。状态先锁内快照再验（Gemini v3 终审）。
        private func validateRangeResponse(truncated: Bool) -> Bool {
            lock.lock()
            let code = statusCode
            let range = contentRange
            let count = data.count
            lock.unlock()
            guard let code else { return false }
            return HEV1Probe.validateRangeResponse(
                statusCode: code,
                contentRange: range.flatMap { HEV1Probe.parseContentRange($0) },
                dataCount: count,
                expectedOffset: expectedOffset,
                length: limit,
                truncated: truncated)
        }
    }
}

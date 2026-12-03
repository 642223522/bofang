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
    private static let probeBudgetSeconds: TimeInterval = 2.0
    /// 首取头长度 64KB（moov 在头时 stsd 多半在内；不够再有界补取）。
    private static let headLength = 65536
    /// moov 补取上限 512KB（ChatGPT/Gemini：256–512KB；超了判 unknown，不下整文件）。
    private static let moovFetchCap = 512 * 1024
    /// 缓存：上限 64 条，TTL 10 分钟。
    private static let cacheLimit = 64
    private static let cacheTTLSeconds: TimeInterval = 600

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
        let deadline = ContinuousClock.now + .seconds(probeBudgetSeconds)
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
    private static func cacheKey(urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 取头 + 解析：一次 Range 取头（64KB），moov 在头内且 stsd 在内即判；
    /// moov 伸出头且总量在上限内时一次有界补取；其它情况一律 .unknown。
    /// 两次取回共享 deadline 的剩余预算（ChatGPT 审 bug P1-4）。
    private static func fetchCodec(urlString: String, headers: [String: String], deadline: ContinuousClock.Instant) async -> MP4MoovParser.MP4VideoCodec {
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https" else { return .unknown }
        // ① 取头 64KB（Range；服务器忽略 Range 时用字节上限截断，绝不下全文件）。
        guard let head = await fetchRange(url: url, headers: headers, offset: 0, length: headLength, deadline: deadline) else { return .unknown }
        if Task.isCancelled { return .unknown }
        // ② 头里定位 moov（fileLength 传 nil：尾部 moov 不推断，直接判 unknown）。
        guard let moovRange = MP4MoovParser.moovRange(in: head, fileLength: nil) else { return .unknown }
        // 头里已有的 moov 部分（moov 可能伸出头）。
        let headMoovEnd = min(moovRange.upperBound, head.count)
        guard headMoovEnd > moovRange.lowerBound else { return .unknown }
        let headMoov = head.subdata(in: moovRange.lowerBound..<headMoovEnd)
        // ③ 头内能判即判（SOE-312 的 stsd 在头内 437 字节处，走这里）。
        let headCodec = MP4MoovParser.videoCodec(in: headMoov)
        if headCodec != .unknown { return headCodec }
        // ④ 头内判不出、moov 伸出头、且 moov 总量在上限内：一次有界补取剩余 moov 再判。
        guard moovRange.upperBound > head.count, moovRange.count <= moovFetchCap else { return .unknown }
        let remaining = moovRange.count - (head.count - moovRange.lowerBound)
        guard remaining > 0 else { return .unknown }
        guard let extra = await fetchRange(url: url, headers: headers, offset: head.count, length: remaining, deadline: deadline) else { return .unknown }
        if Task.isCancelled { return .unknown }
        var moovData = headMoov
        moovData.append(extra)
        guard moovData.count >= 8 else { return .unknown }
        return MP4MoovParser.videoCodec(in: moovData)
    }

    /// 有界 Range 取回：只读到请求的 length 字节即停（服务器忽略 Range 回 200
    /// 全文件时也不下全文件）。返回 nil = 网络错/超时/状态非 2xx/读不到字节/
    /// Range 响应校验不过（ChatGPT 审 bug P1-1）。
    /// 每次取回的预算 = deadline 剩余时间（不是固定的 2 秒），两次取回共享总预算。
    private static func fetchRange(url: URL, headers: [String: String], offset: Int, length: Int, deadline: ContinuousClock.Instant) async -> Data? {
        guard offset >= 0, length > 0 else { return nil }
        // 剩余预算：死线已过直接失败，不发请求。
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return nil }
        let budgetSeconds = max(remaining / .seconds(1), 0.1)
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
        // 用 delegate 版 data task：到量即 cancel（服务器忽略 Range 回 200 全文件
        // 时也不下全文件）；data(for:) 会把整响应当内存下完，不能用。
        return await withCheckedContinuation { continuation in
            let fetcher = BoundedFetcher(limit: length, expectedOffset: offset, resourceTimeout: budgetSeconds) { result in
                continuation.resume(returning: result)
            }
            fetcher.start(request: request)
        }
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
        } else {
            total = Int(totalPart)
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
        private let completion: (Data?) -> Void
        private var data = Data()
        private var statusCode: Int?
        private var contentRange: String?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var finished = false
        /// 到量标志：收到 limit 字节后主动 cancel——这是唯一的“预期 cancel”，算成功。
        private var reachedLimit = false
        private let lock = NSLock()

        init(limit: Int, expectedOffset: Int, resourceTimeout: TimeInterval, completion: @escaping (Data?) -> Void) {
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
            self.session = session
            let task = session.dataTask(with: request)
            self.task = task
            task.resume()
        }

        /// 完成并回调：success 为 true 才回数据，否则回 nil。
        /// 调用方：到量 cancel（reachedLimit）与正常结束（无错）传 true；
        /// 非 2xx、Range 校验不过、超时/断网/非预期 cancel 传 false。
        private func finish(success: Bool) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            lock.unlock()
            task?.cancel()
            session?.invalidateAndCancel()
            completion(success ? (data.isEmpty ? nil : data) : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(success: false)
                return
            }
            statusCode = http.statusCode
            // Content-Range 头（大小写不敏感地取）。
            for (key, value) in http.allHeaderFields {
                if let k = key as? String, k.lowercased() == "content-range",
                   let v = value as? String {
                    contentRange = v
                    break
                }
            }
            guard (200...299).contains(http.statusCode) else {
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
            let remaining = limit - self.data.count
            guard remaining > 0 else {
                task?.cancel()
                finish(success: validateRangeResponse(truncated: true))
                return
            }
            if data.count <= remaining {
                self.data.append(data)
                if self.data.count >= limit {
                    reachedLimit = true
                    task?.cancel()
                    finish(success: validateRangeResponse(truncated: true))
                }
            } else {
                self.data.append(data.prefix(remaining))
                reachedLimit = true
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
            if reachedLimit {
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

        /// Range 响应校验（ChatGPT 审 bug P1-1）：
        /// - offset == 0：接受 200（文件头）或 206（Content-Range 起点须为 0）。
        /// - offset > 0：必须 206，且 Content-Range 起点等于请求 offset，
        ///   （服务器忽略 Range 回 200 文件头时，无 Content-Range / 起点不对 → 拒绝）。
        /// - truncated（到量截断）：声明长度可大于实际拿到的数据（服务器多给了，
        ///   我们只取前 limit 字节；起点对了，截断到的数据就是对的）。
        /// - 非 truncated（服务器正常结束）：声明长度必须等于实际数据
        ///   （服务器没少给、没多给；少给说明连接被截断）。
        private func validateRangeResponse(truncated: Bool) -> Bool {
            guard let statusCode else { return false }
            guard !data.isEmpty else { return false }
            if expectedOffset == 0 {
                if statusCode == 200 {
                    return true
                }
                if statusCode == 206 {
                    guard let cr = contentRange,
                          let parsed = HEV1Probe.parseContentRange(cr),
                          parsed.start == 0 else { return false }
                    return validateClaimedLength(parsed: parsed, truncated: truncated)
                }
                return false
            }
            // offset > 0：必须 206 + Content-Range 起点等于请求 offset。
            guard statusCode == 206,
                  let cr = contentRange,
                  let parsed = HEV1Probe.parseContentRange(cr),
                  parsed.start == expectedOffset else { return false }
            return validateClaimedLength(parsed: parsed, truncated: truncated)
        }

        /// 声明范围长度校验：起点对了之后，声明长度与实际数据的关系。
        /// - truncated：声明长度 >= 实际数据（服务器多给，我们截断取前 limit 字节）。
        /// - 非 truncated：声明长度 == 实际数据（服务器不多不少正好给完）。
        private func validateClaimedLength(parsed: (start: Int, end: Int, total: Int?), truncated: Bool) -> Bool {
            let claimedLength = parsed.end - parsed.start + 1
            guard claimedLength > 0 else { return false }
            if truncated {
                return claimedLength >= data.count
            }
            return claimedLength == data.count
        }
    }
}

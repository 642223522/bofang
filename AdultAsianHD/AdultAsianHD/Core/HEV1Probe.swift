import Foundation
import CryptoKit

/// hev1 编解码探针：MP4 直链在走 AVPlayer 之前，先取文件头读视频轨 stsd，
/// 确认是 hev1 才切软解。只做元数据取回（头 + 有界 moov 补取），不下媒体。
/// 失败一律返回 .unknown（调用方回现有路由，fail open）。
/// 缓存只存确定性解析结果；瞬时失败不缓存；键是 URL + 头指纹的 SHA-256
/// （不存、不记原始凭证）。
enum HEV1Probe {

    /// 探针预算：单次取回超时 2 秒（ChatGPT/Gemini：0.5–3 秒，超时即回落默认路由）。
    private static let probeTimeoutSeconds: TimeInterval = 2.0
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
    static func cachedCodec(for urlString: String, headers: [String: String]) -> MP4MoovParser.MP4VideoCodec? {
        let key = cacheKey(urlString: urlString, headers: headers)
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
        let key = cacheKey(urlString: urlString, headers: headers)
        lock.lock()
        if let entry = cache[key], entry.expiresAt > Date() {
            lock.unlock()
            return entry.codec
        }
        if let existing = inflight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task.detached(priority: .userInitiated) {
            await fetchCodec(urlString: urlString, headers: headers)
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

    /// 缓存键：URL + 影响内容的请求头指纹的 SHA-256（只存哈希，不存原始凭证）。
    /// 指纹取 Referer + Cookie + Authorization（能选内容表示的头）；UA 不影响内容表示，不计入。
    private static func cacheKey(urlString: String, headers: [String: String]) -> String {
        var parts = [urlString]
        for key in ["Referer", "Cookie", "Authorization"] {
            if let value = headers[key], !value.isEmpty {
                parts.append(key + "=" + value)
            }
        }
        let joined = parts.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 取头 + 解析：一次 Range 取头（64KB），moov 在头内且 stsd 在内即判；
    /// moov 伸出头且总量在上限内时一次有界补取；其它情况一律 .unknown。
    private static func fetchCodec(urlString: String, headers: [String: String]) async -> MP4MoovParser.MP4VideoCodec {
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https" else { return .unknown }
        // ① 取头 64KB（Range；服务器忽略 Range 时用字节上限截断，绝不下全文件）。
        guard let head = await fetchRange(url: url, headers: headers, offset: 0, length: headLength) else { return .unknown }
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
        guard let extra = await fetchRange(url: url, headers: headers, offset: head.count, length: remaining) else { return .unknown }
        if Task.isCancelled { return .unknown }
        var moovData = headMoov
        moovData.append(extra)
        guard moovData.count >= 8 else { return .unknown }
        return MP4MoovParser.videoCodec(in: moovData)
    }

    /// 有界 Range 取回：只读到请求的 length 字节即停（服务器忽略 Range 回 200
    /// 全文件时也不下全文件）。返回 nil = 网络错/超时/状态非 2xx/读不到字节。
    private static func fetchRange(url: URL, headers: [String: String], offset: Int, length: Int) async -> Data? {
        guard offset >= 0, length > 0 else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // Range 最后设：线上头理论上不会带 Range，但万一带了也不能盖掉探针的窗口。
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        request.timeoutInterval = probeTimeoutSeconds
        // 用 delegate 版 data task：到量即 cancel（服务器忽略 Range 回 200 全文件
        // 时也不下全文件）；data(for:) 会把整响应当内存下完，不能用。
        return await withCheckedContinuation { continuation in
            let fetcher = BoundedFetcher(limit: length) { data, statusCode in
                guard let data, !data.isEmpty,
                      let statusCode, (200...299).contains(statusCode) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: data)
            }
            fetcher.start(request: request)
        }
    }

    /// 有界取回器：delegate 收数据，到量即 cancel 任务；超时由 request.timeoutInterval 兜底。
    private final class BoundedFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private let completion: (Data?, Int?) -> Void
        private var data = Data()
        private var statusCode: Int?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var finished = false
        private let lock = NSLock()

        init(limit: Int, completion: @escaping (Data?, Int?) -> Void) {
            self.limit = limit
            self.completion = completion
        }

        func start(request: URLRequest) {
            let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.dataTask(with: request)
            self.task = task
            task.resume()
        }

        private func finish() {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            lock.unlock()
            task?.cancel()
            session?.invalidateAndCancel()
            completion(data.isEmpty ? nil : data, statusCode)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            statusCode = (response as? HTTPURLResponse)?.statusCode
            guard let statusCode, (200...299).contains(statusCode) else {
                completionHandler(.cancel)
                finish()
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            // 到量即停：只留前 limit 字节，多的丢掉并 cancel。
            let remaining = limit - self.data.count
            guard remaining > 0 else {
                task?.cancel()
                finish()
                return
            }
            if data.count <= remaining {
                self.data.append(data)
                if self.data.count >= limit {
                    task?.cancel()
                    finish()
                }
            } else {
                self.data.append(data.prefix(remaining))
                task?.cancel()
                finish()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            // 正常到量 cancel 时 error 是 NSURLErrorCancelled——数据已够，照常回；
            // 其它错误（超时/断网）时数据不全，返回已有数据（调用方按长度/解析兜底）。
            finish()
        }
    }
}

import Foundation

/// 上游 URL 的已取字节区间缓存（item 14 首帧预取用）。
/// 只存“完整覆盖才命中”：一次 Range 请求只有被某个已存区间完整盖住
/// 才从缓存服务；不做部分拼接（预取的目标就是 AVPlayer 实际会要的
/// 那几段离散 Range：0–1 探测、moov、首关键帧）。
/// 容量上限 32MB；超了先淘汰最旧 URL 的全部区间（按 URL 粒度淘汰，
/// 不拆单个 URL 内部的区间——同一视频的 moov 与首帧要么全留要么全走）。
/// 线程安全：NSLock 保护；value 是 Data，拷贝语义。
final class RangeIntervalCache: @unchecked Sendable {
    static let maxBytes = 32 * 1024 * 1024

    private struct Entry {
        var intervals: [(range: Range<Int>, data: Data)] = []
        /// 文件总长（预取时从 Content-Range / Content-Length 学到；
        /// 区间缓存回填 206 时 Content-Range 头要用）。
        var totalLength: Int?
        var lastAccess: Date = Date()
        var bytes: Int { intervals.reduce(0) { $0 + $1.data.count } }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var totalBytes = 0

    /// 存一段（调用方保证 data.count == range.count；否则不存）。
    /// 同 Range 重复存直接覆盖（不重复计字节）。
    func store(url: String, range: Range<Int>, data: Data) {
        guard data.count == range.count, !range.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[url] ?? Entry()
        if let idx = entry.intervals.firstIndex(where: { $0.range == range }) {
            totalBytes -= entry.intervals[idx].data.count
            entry.intervals[idx] = (range, data)
        } else {
            entry.intervals.append((range, data))
        }
        entry.lastAccess = Date()
        entries[url] = entry
        totalBytes += data.count
        evictIfNeededLocked()
    }

    /// 取一段：只有被某个已存区间完整盖住才返回对应切片。
    func data(url: String, range: Range<Int>) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[url] else { return nil }
        guard let hit = entry.intervals.first(where: {
            $0.range.lowerBound <= range.lowerBound && range.upperBound <= $0.range.upperBound
        }) else { return nil }
        entry.lastAccess = Date()
        entries[url] = entry
        let start = range.lowerBound - hit.range.lowerBound
        return hit.data.subdata(in: start..<(start + range.count))
    }

    /// 该 URL 是否已有任何区间（预取去重用）。
    func hasAny(url: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[url] != nil
    }

    /// 该 range 里已有多少字节被缓存（区间重叠求和；MP4 修复 H4 看门狗的
    /// 剩余 moov 字节用）。调用方保证同一 URL 下存的区间互不重叠（预取
    /// 只存头/moov/首关键帧三段离散区间），否则重叠部分会重复计。
    func cachedBytes(url: String, range: Range<Int>) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[url] else { return 0 }
        return entry.intervals.reduce(0) { sum, interval in
            let lo = max(interval.range.lowerBound, range.lowerBound)
            let hi = min(interval.range.upperBound, range.upperBound)
            return sum + max(0, hi - lo)
        }
    }

    /// 该 URL 的文件总长（nil = 还没学到）。
    func totalLength(for url: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return entries[url]?.totalLength
    }

    func setTotalLength(_ length: Int, for url: String) {
        guard length > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[url] ?? Entry()
        entry.totalLength = length
        entries[url] = entry
    }

    /// 从上游响应学文件总长：Content-Range 的 TOTAL 优先（206），
    /// 200 时 Content-Length 即总长。学不到就不记（回填要求总长已知）。
    func learnTotalLength(url: String, response: HTTPURLResponse) {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/"),
           let total = Int(contentRange[contentRange.index(after: slash)...]), total > 0 {
            setTotalLength(total, for: url)
            return
        }
        if response.statusCode == 200,
           let length = response.value(forHTTPHeaderField: "Content-Length"),
           let total = Int(length), total > 0 {
            setTotalLength(total, for: url)
        }
    }

    private func evictIfNeededLocked() {
        while totalBytes > Self.maxBytes,
              let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) {
            totalBytes -= oldest.value.bytes
            entries.removeValue(forKey: oldest.key)
        }
    }
}

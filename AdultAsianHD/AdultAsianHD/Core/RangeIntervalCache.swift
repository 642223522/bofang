import Foundation

/// 按 URL 分的区间字节缓存（MP4 moov/首关键帧/媒体窗的共享缓存）。
/// 线程安全（NSLock 串行化）。
///
/// 只存“完整覆盖才命中”：一次 Range 请求只有被某个已存区间完整盖住
/// 才从缓存服务；不做部分拼接（预取的目标就是 AVPlayer 实际会要的
/// 那几段离散 Range：0–1 探测、moov、首关键帧）。
///
/// Round 2：
/// - store 时合并相邻/重叠区间：流式取回按块存入时，相邻块会拼成一条连续区间，
///   这样“部分取回”不会碎成一堆小区间，后续大范围请求仍能命中。
/// - pin(url:range:) 把 head + moov（元数据区间）钉住：条目生命周期内永不驱逐。
/// - 驱逐粒度从“整 URL”收紧到“单个区间”：只驱逐最久未访问且在播头之前的
///   非钉住区间；向后 seek 不会因为一次驱逐把整段缓存清空而引发重取风暴。
final class RangeIntervalCache: @unchecked Sendable {
    static let maxBytes = 32 * 1024 * 1024

    /// 单个区间。lastAccess 用于 LRU 驱逐（每次 data() / contiguousPrefix() 命中刷新）。
    private struct Interval {
        let range: Range<Int>
        let data: Data
        var lastAccess: Date
    }

    private struct Entry {
        var intervals: [Interval] = []
        /// 文件总长（预取时从 Content-Range / Content-Length 学到；
        /// 区间缓存回填 206 时 Content-Range 头要用）。
        var totalLength: Int?
        /// 被钉住的范围（head + moov）。与之重叠的区间永不驱逐。
        var pinned: Set<Range<Int>> = []
        /// 播头：曾经请求/存入的最大偏移。驱逐优先选完全在播头之前的区间。
        var playhead: Int = 0
        var bytes: Int { intervals.reduce(0) { $0 + $1.data.count } }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var totalBytes = 0

    /// 存一段（调用方保证 data.count == range.count；否则不存）。
    /// 同 Range 重复存直接覆盖（不重复计字节）；相邻/重叠区间合并成一条。
    func store(url: String, range: Range<Int>, data: Data) {
        guard data.count == range.count, !range.isEmpty, range.lowerBound >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[url] ?? Entry()
        // 同 Range 覆盖：先扣掉旧字节（原语义），再按新区间存。
        if let idx = entry.intervals.firstIndex(where: { $0.range == range }) {
            totalBytes -= entry.intervals[idx].data.count
            entry.intervals.remove(at: idx)
        }
        entry.intervals.append(Interval(range: range, data: data, lastAccess: Date()))
        entry.playhead = max(entry.playhead, range.upperBound)
        entry.intervals = Self.merged(entry.intervals)
        entries[url] = entry
        totalBytes += data.count
        evictIfNeededLocked()
    }

    /// 取一段：只有被某个已存区间完整盖住才返回对应切片。
    func data(url: String, range: Range<Int>) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[url] else { return nil }
        guard let idx = entry.intervals.firstIndex(where: {
            $0.range.lowerBound <= range.lowerBound && range.upperBound <= $0.range.upperBound
        }) else { return nil }
        let hit = entry.intervals[idx]
        entry.intervals[idx].lastAccess = Date()
        entry.playhead = max(entry.playhead, range.upperBound)
        entries[url] = entry
        let start = range.lowerBound - hit.range.lowerBound
        return hit.data.subdata(in: start..<(start + range.count))
    }

    /// Round 2：从 `from` 开始的最长连续已缓存前缀（从包含 from 的区间取到
    /// 该区间末尾）。用于 open-ended（range nil）offset 0 的回答：只要前缀
    /// ≥ 64KB 就可以先回填，让 AVPlayer 自己再发有界请求。
    func contiguousPrefix(url: String, from: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[url] else { return nil }
        guard let idx = entry.intervals.firstIndex(where: {
            $0.range.lowerBound <= from && from < $0.range.upperBound
        }) else { return nil }
        let hit = entry.intervals[idx]
        entry.intervals[idx].lastAccess = Date()
        entry.playhead = max(entry.playhead, hit.range.upperBound)
        entries[url] = entry
        let start = from - hit.range.lowerBound
        return hit.data.subdata(in: start..<hit.data.count)
    }

    /// 该 URL 是否已有任何区间（预取去重用）。
    func hasAny(url: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[url] != nil
    }

    /// 该 range 里已有多少字节被缓存（区间重叠求和；MP4 修复 H4 看门狗的
    /// 剩余 moov 字节用）。store 时已合并相邻/重叠区间，同一 URL 下区间
    /// 互不重叠，重叠部分不会重复计。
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

    /// Round 2：钉住一个范围（head + moov）。钉住的范围（及与之重叠的区间）
    /// 在条目生命周期内永不驱逐。钉住只影响驱逐，不影响 store/data。
    func pin(url: String, range: Range<Int>) {
        guard !range.isEmpty, range.lowerBound >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[url] ?? Entry()
        entry.pinned.insert(range)
        entries[url] = entry
    }

    // MARK: - 内部

    /// 把区间按 lowerBound 排序，合并相邻（a.upperBound == b.lowerBound）或
    /// 重叠的区间。返回互不重叠、按 lowerBound 递增的区间列表。
    /// 重叠字节以排序在前的区间为准（同一 URL 同一偏移的字节是确定性的，
    /// 实际内容相同；同 Range 覆盖已在 store() 里先行处理）。
    private static func merged(_ intervals: [Interval]) -> [Interval] {
        guard intervals.count > 1 else { return intervals }
        let sorted = intervals.sorted {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            return $0.range.upperBound < $1.range.upperBound
        }
        var out: [Interval] = []
        var current = sorted[0]
        for next in sorted.dropFirst() {
            if next.range.lowerBound <= current.range.upperBound {
                // 相邻或重叠：拼成一条。只追加 next 超出 current 末尾的后缀。
                let mergedEnd = max(current.range.upperBound, next.range.upperBound)
                var mergedData = current.data
                if next.range.upperBound > current.range.upperBound {
                    let suffixStart = current.range.upperBound - next.range.lowerBound
                    mergedData.append(next.data.subdata(in: suffixStart..<next.data.count))
                }
                current = Interval(
                    range: current.range.lowerBound..<mergedEnd,
                    data: mergedData,
                    lastAccess: max(current.lastAccess, next.lastAccess)
                )
            } else {
                out.append(current)
                current = next
            }
        }
        out.append(current)
        return out
    }

    /// 超过全局上限时驱逐区间，直到回到上限内。
    /// 顺序：先驱逐完全在播头之前的非钉住区间（最久未访问优先），再驱逐
    /// 其余非钉住区间（最久未访问优先）。钉住区间永不驱逐；若只剩钉住
    /// 区间则停手（钉住总量 head + moov 远小于上限，实践中不会发生）。
    private func evictIfNeededLocked() {
        while totalBytes > Self.maxBytes,
              let (url, victim) = evictionVictimLocked() {
            guard var entry = entries[url] else { break }
            totalBytes -= entry.intervals[victim].data.count
            entry.intervals.remove(at: victim)
            entries[url] = entry
        }
    }

    /// 选一个驱逐对象（URL + 区间下标），没有可驱逐的返回 nil。
    private func evictionVictimLocked() -> (String, Int)? {
        var best: (url: String, idx: Int, lastAccess: Date, behindPlayhead: Bool)?
        for (url, entry) in entries {
            for (idx, interval) in entry.intervals.enumerated() {
                // 与任何钉住范围重叠的区间永不驱逐。
                let isPinned = entry.pinned.contains { pinned in
                    interval.range.lowerBound < pinned.upperBound && pinned.lowerBound < interval.range.upperBound
                }
                if isPinned { continue }
                let behind = interval.range.upperBound <= entry.playhead
                if let current = best {
                    // 播头之前的优先；同类里最久未访问优先。
                    if behind != current.behindPlayhead {
                        if behind { best = (url, idx, interval.lastAccess, behind) }
                    } else if interval.lastAccess < current.lastAccess {
                        best = (url, idx, interval.lastAccess, behind)
                    }
                } else {
                    best = (url, idx, interval.lastAccess, behind)
                }
            }
        }
        return best.map { ($0.url, $0.idx) }
    }
}

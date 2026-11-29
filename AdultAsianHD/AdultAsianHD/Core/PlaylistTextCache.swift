import Foundation

/// 播单原文缓存（item 7 一次性 token 铁律）。
///
/// 一条播单只取一次：拦截器（HLSResourceLoader）与回环代理（LoopbackProxyServer）
/// 首取到的播单原文（重定向后的最终 URL 作解析基址）按原始 URL 存下来；
/// 引擎切换重建（直接 → 代理、拦截器 → hls.js → 拦截器……）时，重建的
/// loader/proxy 从这里读原文、按当时的分路决策重新改写，绝不再发一次上游
/// GET——一次性 token 经不起第二次拉取。
///
/// 注意存的是原文、不是改写后的文本：改写依赖当时的分路决策（某 host 是否
/// 走代理），棘轮（ratchet）降级后决策会变；重建时按新决策重改写才对。
/// 缓存只活一次播放：ViewModel 在 play()/playLine()/stop() 时清掉
/// （新片的线是新现铸的地址、旧 token 已失效，旧原文不能再用）。
/// 上限 20 条 FIFO：一条播单文本通常几 KB～几百 KB（javbraze 的
/// 2316 段 master 约 230KB），20 条封顶内存可控。
final class PlaylistTextCache: @unchecked Sendable {
    struct Entry {
        let text: String
        /// 重定向后的最终 URL（相对 URI 的解析基址，不是原始 URL）。
        let finalURL: URL
    }

    static let maxEntries = 20

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    func text(for originalURL: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[originalURL]
    }

    func store(text: String, finalURL: URL, for originalURL: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[originalURL] == nil {
            order.append(originalURL)
        }
        entries[originalURL] = Entry(text: text, finalURL: finalURL)
        while order.count > Self.maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        order.removeAll()
    }
}

import Foundation

/// Host 分类（item 7 路 B 前置修法，与 A/B 无关）。
///
/// AVPlayer 取分片走系统 DNS（mDNSResponder）；模块验线走 DiagnosticHTTPClient
///（DoH 偏好 + 污染 IP 拒绝）。同一 host 在两条路上看到的 IP 可能不一样——
/// tubejav 每视频抽一个不同 CDN host，验线通、播放器黑洞，就是这么来的。
/// classify 用 getaddrinfo（系统解析器，与 AVPlayer 同一个 mDNSResponder）
/// 问 A/AAAA，再过 DoHFallbackClient.isPoisonedIP 判，看到的才是 AVPlayer
/// 将要撞上的那个 IP。
///
/// - clean：解析成功、没有任何一个 IP 命中污染段 → 直连。
/// - poisoned：任一 IP 命中污染段 → 必须走 DoH/代理，系统 DNS 不可信。
/// - unknown：解析失败/超时/无答案 → 按默认走 DoH-first（见 data() 的分支 2），
///   绝不拿“解析不到”当干净。
///
/// 偏好继承按站/模块 scope，不按域名（tubejav 每视频一个新注册域，域名继承
/// 永远追不上；同一模块的 host 共享“这个站的 CDN 家族是否被污染”的记忆）：
/// - 某 scope 下任一 host 判 poisoned → 该 scope 记为 DoH-prone；
///   此后该 scope 下未分类的 host 也默认 DoH-first（分支 2 的 unknown 口径）。
/// - 某 scope 只有 clean host、零 poisoned → 该 scope 记为 known-clean；
///   其未分类 host 走 URLSession 快路径（系统 DNS），失败仍有分支 3 → 传输兜底。
/// - scope 为 nil（调用方没传，如探针）时 unknown 一律 DoH-first。
/// 缓存：clean/poisoned 300 秒；unknown 60 秒（解析失败可能是瞬时的，
/// 不宜久钉）。网络切换时 DoHFallbackClient.resetForNetworkChange() 清偏好；
/// 这里的缓存 TTL 短，过期自然失效，不另挂 reset（TTL 到期前一次误判最多
/// 影响一个 5 分钟窗口，且兜底梯子仍在）。
enum HostClass: String, Sendable {
    case clean
    case poisoned
    case unknown
}

final class HostClassifier: @unchecked Sendable {
    static let shared = HostClassifier()

    /// clean/poisoned 结论缓存时间。
    static let cleanTTL: TimeInterval = 300
    /// unknown 结论缓存时间（解析失败可能是瞬时的，不久钉）。
    static let unknownTTL: TimeInterval = 60
    /// 单次 getaddrinfo 上限：超了按 unknown（DoH-first）走，不拖请求。
    static let classifyTimeout: TimeInterval = 2

    private struct CachedClass {
        let value: HostClass
        let expiresAt: Date
    }

    private let lock = NSLock()
    private var cache: [String: CachedClass] = [:]
    /// scope → 该 scope 下判过 poisoned 的 host（DoH-prone 的依据）。
    private var scopePoisonedHosts: [String: Set<String>] = [:]
    /// scope → 该 scope 下判过 clean 的 host（known-clean 的依据）。
    private var scopeCleanHosts: [String: Set<String>] = [:]

    private init() {}

    /// 分类一个 host（带缓存）。scope 非空时把结论记进该 scope 的记忆。
    func classify(host: String, scope: String? = nil) async -> HostClass {
        let key = host.lowercased()
        guard !key.isEmpty else { return .unknown }
        lock.lock()
        if let cached = cache[key], cached.expiresAt > Date() {
            lock.unlock()
            return cached.value
        }
        lock.unlock()
        let result = await classifyUncached(host: key)
        lock.lock()
        let ttl = result == .unknown ? Self.unknownTTL : Self.cleanTTL
        cache[key] = CachedClass(value: result, expiresAt: Date().addingTimeInterval(ttl))
        if let scope, !scope.isEmpty {
            if result == .poisoned {
                scopePoisonedHosts[scope, default: []].insert(key)
            } else if result == .clean {
                scopeCleanHosts[scope, default: []].insert(key)
            }
        }
        lock.unlock()
        return result
    }

    /// 该 scope 是否已知干净（有 clean host、零 poisoned）：unknown host 可走快路径。
    func isScopeKnownClean(scope: String?) -> Bool {
        guard let scope, !scope.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        let hasClean = scopeCleanHosts[scope]?.isEmpty == false
        let hasPoisoned = scopePoisonedHosts[scope]?.isEmpty == false
        return hasClean && !hasPoisoned
    }

    /// 该 scope 是否 DoH-prone（任一 host 判过 poisoned）：未分类 host 默认 DoH-first。
    func isScopeDoHProne(scope: String?) -> Bool {
        guard let scope, !scope.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return scopePoisonedHosts[scope]?.isEmpty == false
    }

    /// 无缓存分类：系统解析 + 污染判断，2 秒超时按 unknown。
    private func classifyUncached(host: String) async -> HostClass {
        let ips: [String]? = await withTaskGroup(of: [String]?.self, returning: [String]?.self) { group in
            group.addTask {
                await Task.detached(priority: .utility) { Self.resolveSystemIPs(host: host) }.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(Self.classifyTimeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let ips, !ips.isEmpty else { return .unknown }
        if ips.contains(where: { DoHFallbackClient.isPoisonedIP($0) }) { return .poisoned }
        return .clean
    }

    /// 系统解析器（getaddrinfo，与 AVPlayer 同一个 mDNSResponder）问 A/AAAA。
    /// 阻塞调用，只在 detached utility 任务里跑；失败/无答案返回 nil。
    private static func resolveSystemIPs(host: String) -> [String]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let err = host.withCString { cHost in
            getaddrinfo(cHost, nil, &hints, &res)
        }
        guard err == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        var ips: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let node = cursor {
            if let addr = node.pointee.ai_addr {
                let family = node.pointee.ai_family
                if family == AF_INET {
                    var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        ips.append(String(cString: buf))
                    }
                } else if family == AF_INET6 {
                    var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &sin6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        ips.append(String(cString: buf))
                    }
                }
            }
            cursor = node.pointee.ai_next
        }
        return ips.isEmpty ? nil : ips
    }
}

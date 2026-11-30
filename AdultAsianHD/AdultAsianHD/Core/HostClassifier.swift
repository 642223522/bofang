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
///   （F11：known-clean 不再放行 unknown host——unknown 一律 DoH-first，
///   scope 推断只对已分类为 clean 的 host 有效；isScopeKnownClean 保留
///   供以后 scope 策略用，当前 isDoHFirst 不再查它。）
/// - scope 为 nil（调用方没传，如探针）时 unknown 一律 DoH-first。
/// 缓存：clean/poisoned 300 秒；unknown 60 秒（解析失败可能是瞬时的，
/// 不宜久钉）。网络切换时 resetForNetworkChange() 清掉缓存 + scope 记忆
///（F13：scope 记忆之前是永久的，Wi-Fi 下干净的 scope 切网后仍会被当成
/// 干净——与 DoHFallbackClient.resetForNetworkChange() 同一调用点清，
/// 三个 ND 网络切换入口都经它）。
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
    /// 网络代次（F13）：resetForNetworkChange() 每调一次 +1；classify 主路与
    /// 迟到结论写缓存时验代次——reset 期间在途的旧分类不把过期结论写回来。
    private var generation = 0

    private init() {}

    /// 分类一个 host（带缓存）。scope 非空时把结论记进该 scope 的记忆。
    func classify(host: String, scope: String? = nil) async -> HostClass {
        let key = host.lowercased()
        guard !key.isEmpty else { return .unknown }
        // F13：记下进来的代次；下面两处写缓存都验代次——reset 之后在途的
        // 旧分类只把结论还给本次调用方，不写进缓存/scope 记忆。
        let gen = lock.withLock { generation }
        if let cached = lock.withLock({ cache[key] }), cached.expiresAt > Date() {
            // F12：缓存命中也要把结论记进 scope 记忆——否则先缓存的结论
            // 永远进不了 scope 记忆，scope 会被误判成 known-clean。
            lock.withLock {
                if generation == gen {
                    recordScopeEvidenceLocked(scope: scope, result: cached.value, key: key)
                }
            }
            return cached.value
        }
        let result = await classifyUncached(host: key)
        lock.withLock {
            guard generation == gen else { return }
            let ttl = result == .unknown ? Self.unknownTTL : Self.cleanTTL
            cache[key] = CachedClass(value: result, expiresAt: Date().addingTimeInterval(ttl))
            recordScopeEvidenceLocked(scope: scope, result: result, key: key)
        }
        return result
    }

    /// 记 scope 记忆（调用方必须已持 lock——classify 的两处写缓存都在
    /// withLock 里调它；unknown 不记，解析失败不算站点的证据）。
    private func recordScopeEvidenceLocked(scope: String?, result: HostClass, key: String) {
        guard let scope, !scope.isEmpty else { return }
        if result == .poisoned {
            scopePoisonedHosts[scope, default: []].insert(key)
        } else if result == .clean {
            scopeCleanHosts[scope, default: []].insert(key)
        }
    }

    /// 网络切换时清掉全部缓存 + scope 记忆（F13）：host 缓存 TTL 只有
    /// 60–300 秒，但 scope 记忆之前永久有效——Wi-Fi 下干净的 scope 切到
    /// 污染网后仍会被当成 known-clean。调用点：DoHFallbackClient
    /// .resetForNetworkChange() 内（三个 ND 网络切换入口都经它，与 DoH
    /// 偏好/IP 缓存一起落地）——那一行不在本文件，见 fix-round6 报告。
    /// 代次 +1：在途的旧分类写缓存时验代次，过期结论写不回来。
    func resetForNetworkChange() {
        lock.withLock {
            cache.removeAll()
            scopePoisonedHosts.removeAll()
            scopeCleanHosts.removeAll()
            generation += 1
        }
    }

    /// 该 scope 是否已知干净（有 clean host、零 poisoned）。F11 之后
    /// isDoHFirst 不再用它给 unknown host 放行——保留供以后 scope 策略用。
    func isScopeKnownClean(scope: String?) -> Bool {
        guard let scope, !scope.isEmpty else { return false }
        return lock.withLock {
            let hasClean = scopeCleanHosts[scope]?.isEmpty == false
            let hasPoisoned = scopePoisonedHosts[scope]?.isEmpty == false
            return hasClean && !hasPoisoned
        }
    }

    /// 该 scope 是否 DoH-prone（任一 host 判过 poisoned）：未分类 host 默认 DoH-first。
    func isScopeDoHProne(scope: String?) -> Bool {
        guard let scope, !scope.isEmpty else { return false }
        return lock.withLock {
            scopePoisonedHosts[scope]?.isEmpty == false
        }
    }

    // MARK: - Cloudflare 学习模式（定稿 v3）

    /// 该 host 的 CF 学习模式（CFLearnedModeStore 的查询口，集中在这里，
    /// 协调器和播放层都问 HostClassifier，不直接碰 store）。
    /// DNS 分类（clean/poisoned）与 CF 模式是两个轴：DNS 管解析，
    /// CF 模式管“挑战后原生复用通不通”，互不覆盖、不互相写。
    /// `firstPathSegment` 是请求 URL 的首段路径：browserRequired 按
    /// host + 首段记（列表页好、播放页被挑战是常事，一个坏端点不能把
    /// 整站 24 小时都锁进浏览器通道）；nativeOK/degraded 按 host 记。
    func cfMode(for host: String, firstPathSegment: String? = nil) -> CFLearnedMode {
        CFLearnedModeStore.shared.mode(for: host, firstPathSegment: firstPathSegment)
    }

    /// 无缓存分类：系统解析 + 污染判断，2 秒超时按 unknown（F9：一次性门，
    /// 超时调用方直接返回，不等 detached 的 getaddrinfo；它跑完后把真实
    /// 结论写进缓存，下次命中）。
    private func classifyUncached(host: String) async -> HostClass {
        let box = ClassifyGateBox()
        // F13：迟到结论也验代次——reset 后旧 detached 任务不许覆盖新缓存
        //（reset 后新分类可能已把该 host 记成 unknown，旧结论再写回来
        // 就是过期状态复活）。
        let gen = lock.withLock { generation }
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.classifyBySystemResolver(host: host)
            box.complete(with: result)
            self?.storeLateClassification(host: host, result: result, generation: gen)
        }
        return await box.wait(timeout: Self.classifyTimeout)
    }

    /// 系统解析器结论：A/AAAA 有答案且无一命中污染段 → clean；任一命中 → poisoned；
    /// 解析失败/无答案 → unknown。
    private static func classifyBySystemResolver(host: String) -> HostClass {
        guard let ips = resolveSystemIPs(host: host), !ips.isEmpty else { return .unknown }
        return ips.contains(where: { DoHFallbackClient.isPoisonedIP($0) }) ? .poisoned : .clean
    }

    /// 迟到的真实结论进缓存：只覆盖 unknown 条目（clean/poisoned 已是实测
    /// 结论，不拿更晚的答案去顶；scope 记忆由 classify() 主路在下次缓存
    /// 命中时按 F12 补记）。F13：验代次——reset 之后旧 detached 任务的
    /// 结论不再写（哪怕缓存里是 reset 后新记的 unknown 也不覆盖）。
    private func storeLateClassification(host: String, result: HostClass, generation gen: Int) {
        guard result != .unknown else { return }
        lock.withLock {
            guard generation == gen, cache[host]?.value == .unknown else { return }
            cache[host] = CachedClass(value: result, expiresAt: Date().addingTimeInterval(Self.cleanTTL))
        }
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

/// 一次性分类门（F9）：解析任务与超时任务竞速 resume，调用方 2 秒一到
/// 就按 unknown 返回，不等阻塞的 getaddrinfo；解析任务跑完后把真实
/// 结论写进缓存（只覆盖 unknown 条目），不阻塞调用方。
/// 状态全在 NSLock 后面（complete 与 wait 可能在不同任务上跑）。
private final class ClassifyGateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: HostClass?
    private var cont: CheckedContinuation<HostClass, Never>?
    private var done = false
    /// 超时任务（G2）：complete() 先赢时取消它，不留 ≤2 秒的 stray timer。
    private var timeoutTask: Task<Void, Never>?

    /// 解析任务完成时调：只认第一次（超时先赢了就丢弃）。
    func complete(with value: HostClass) {
        let (toResume, timeout): (CheckedContinuation<HostClass, Never>?, Task<Void, Never>?) = lock.withLock {
            guard !done else { return (nil, nil) }
            done = true
            result = value
            let c = cont
            cont = nil
            let t = timeoutTask
            timeoutTask = nil
            return (c, t)
        }
        // 先取消超时任务再 resume：等候者醒来时计时器已死，不留尾巴。
        timeout?.cancel()
        toResume?.resume(returning: value)
    }

    /// 等解析结果或超时（二者先到为准）。解析已完成时直接返回，不挂起。
    func wait(timeout: TimeInterval) async -> HostClass {
        await withCheckedContinuation { (cont: CheckedContinuation<HostClass, Never>) in
            let existing: HostClass? = lock.withLock {
                if let result { return result }
                self.cont = cont
                return nil
            }
            if let existing {
                cont.resume(returning: existing)
                return
            }
            let t = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0.1) * 1_000_000_000))
                self.complete(with: .unknown)
            }
            // G2：超时任务存起来——complete() 先赢时取消它。存的动作紧跟
            // Task 创建（sleep 至少 0.1 秒，不可能在这窗口里先跑完）；
            // 即便解析任务在这窗口里先赢，complete() 拿到的 timeoutTask
            // 为 nil 也无害，超时的那次 complete() 会被 done 守卫丢弃。
            lock.withLock { timeoutTask = t }
        }
    }
}

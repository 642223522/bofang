import Foundation

/// 每 host 的学习模式（定稿 v3 §学习模式）。
///
/// 判定只靠实测，不靠争论：
/// - `unknown`：还没被挑战过（默认；走原生 N 通道）。
/// - `nativeOK`：确认挑战后通关，canary 走原生通了——原生复用行得通。
/// - `browserRequired`：确认挑战后通关，canary 原生不通、浏览器通——
///   原生被指纹/墙挡了，这个 host 以后直接走浏览器 B 通道。
/// - `degraded`：通关后 canary 原生不通、浏览器也不通——IP/ASN/规则墙；
///   取流请求直接报 needs user（不烧请求），播放层有嵌页就走 P 通道。
///
/// 缓存约 24 小时；App 更新（版本号/构建号变了）即失效——新版可能换了
/// UA/指纹，老结论不一定还成立。UserDefaults 存（小数据，NSLock 护着）。
enum CFLearnedMode: String, Codable {
    case unknown
    case nativeOK
    case browserRequired
    case degraded
}

final class CFLearnedModeStore {
    static let shared = CFLearnedModeStore()

    /// 学习结论的存活期（24 小时；过期按 unknown 处理）。
    static let ttl: TimeInterval = 24 * 60 * 60

    /// 连续通关失败几次算“挑战风暴”，进冷却（别在风暴里反复弹 WebView）。
    static let challengeStormThreshold = 2
    /// 风暴冷却时长（冷却期内该 host 的挑战直接报 needs user）。
    static let challengeStormCooldown: TimeInterval = 5 * 60

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let prefix = "xspCFLearnedMode."
    private let failuresPrefix = "xspCFChallengeFailures."
    private let versionKey = "xspCFLearnedModeAppVersion"
    /// 当前网络代（UserDefaults 持久化；协调器换网时 bump；冷启动接着上次
    /// 的数，别让重启把 degraded/browserRequired 的代校验洗掉）。
    private let networkGenerationKey = "xspCFNetworkGeneration"

    /// 当前网络代（协调器换网时经 setNetworkGeneration 写回）。
    var currentNetworkGeneration: Int {
        lock.lock(); defer { lock.unlock() }
        return defaults.integer(forKey: networkGenerationKey)
    }

    func setNetworkGeneration(_ generation: Int) {
        lock.lock(); defer { lock.unlock() }
        defaults.set(generation, forKey: networkGenerationKey)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        validateAppVersionLocked()
    }

    // MARK: - 模式

    /// 该 host 的学习模式。`firstPathSegment` 是请求 URL 的首段路径：
    /// browserRequired 按 host + 首段记（列表页好、播放页被挑战是常事，
    /// 一个坏端点不能把整站 24 小时都锁进浏览器通道）；nativeOK/degraded
    /// 按 host 记。查时先看 host|段，再退回 host（段结论优先于站结论）。
    func mode(for host: String, firstPathSegment: String? = nil) -> CFLearnedMode {
        lock.lock(); defer { lock.unlock() }
        validateAppVersionLocked()
        if let seg = firstPathSegment?.lowercased(), !seg.isEmpty {
            let specific = modeLocked(forKey: key(for: host, firstPathSegment: seg))
            if specific != .unknown { return specific }
        }
        return modeLocked(forKey: key(for: host, firstPathSegment: nil))
    }

    /// 锁内读一条记录：版本代对不上 / 过期 / 网络代对不上（只对
    /// degraded/browserRequired）都按 unknown 处理，顺手清掉旧键。
    private func modeLocked(forKey key: String) -> CFLearnedMode {
        guard let raw = defaults.string(forKey: key),
              let mode = CFLearnedMode(rawValue: raw) else {
            return .unknown
        }
        // 版本代对不上 = 上个版本留下的结论，作废。
        guard defaults.integer(forKey: key + ".gen") == defaults.integer(forKey: generationKey) else {
            removeModeLocked(forKey: key)
            return .unknown
        }
        // 网络代校验：degraded/browserRequired 是“某网下原生/浏览器不通”
        // 的结论，换网后不作数（按 unknown 读，别锁 24 小时）；nativeOK
        // 不绑网络代，新鲜度由会话的 verified/lastClearanceAt 管。
        // 没写过 .netgen 的是修 round 之前的旧记录，祖父条款：放行。
        if mode == .degraded || mode == .browserRequired,
           defaults.object(forKey: key + ".netgen") != nil,
           defaults.integer(forKey: key + ".netgen") != defaults.integer(forKey: networkGenerationKey) {
            removeModeLocked(forKey: key)
            return .unknown
        }
        let at = defaults.double(forKey: key + ".at")
        if Date().timeIntervalSince1970 - at > Self.ttl {
            removeModeLocked(forKey: key)
            return .unknown
        }
        return mode
    }

    private func key(for host: String, firstPathSegment: String?) -> String {
        let base = prefix + host.lowercased()
        guard let seg = firstPathSegment?.lowercased(), !seg.isEmpty else { return base }
        return base + "|" + seg
    }

    private func removeModeLocked(forKey key: String) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: key + ".at")
        defaults.removeObject(forKey: key + ".gen")
        defaults.removeObject(forKey: key + ".netgen")
    }

    func setMode(_ mode: CFLearnedMode, for host: String, firstPathSegment: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        let key = key(for: host, firstPathSegment: firstPathSegment)
        defaults.set(mode.rawValue, forKey: key)
        defaults.set(Date().timeIntervalSince1970, forKey: key + ".at")
        defaults.set(defaults.integer(forKey: generationKey), forKey: key + ".gen")
        defaults.set(defaults.integer(forKey: networkGenerationKey), forKey: key + ".netgen")
        if firstPathSegment == nil, mode != .unknown {
            // C4：站级结论（nativeOK/degraded）写下后，同站的段级结论作废——
            // 段结论是站结论的细化；留着段 browserRequired 会在查找时盖掉
            // 刚写的站级 degraded，留着段 nativeOK 会让别的端点看不到站级结论。
            // 站键本身不带 "|" 后缀，清扫只动段键，不会误删刚写的站键。
            let hostPrefix = prefix + host.lowercased() + "|"
            for dictKey in defaults.dictionaryRepresentation().keys where dictKey.hasPrefix(hostPrefix) {
                defaults.removeObject(forKey: dictKey)
            }
        }
        if mode != .unknown {
            clearChallengeFailuresLocked(for: host)
        }
    }

    func clearMode(for host: String, firstPathSegment: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        removeModeLocked(forKey: key(for: host, firstPathSegment: firstPathSegment))
        if firstPathSegment == nil {
            // 清站结论时同站的段结论一起清（段结论是站结论的细化，站都没了段不留）。
            // 段键形如 "xspCFLearnedMode.<host>|<seg>"，用 host 前缀扫一遍。
            let hostPrefix = prefix + host.lowercased() + "|"
            for dictKey in defaults.dictionaryRepresentation().keys where dictKey.hasPrefix(hostPrefix) {
                defaults.removeObject(forKey: dictKey)
            }
        }
    }

    // MARK: - 挑战风暴 / 冷却

    /// 记一次通关失败。返回 true 表示已到风暴阈值（该 host 现在进冷却）。
    /// 成功通关后由 setMode 清零（一次成功即清风暴计数）。
    /// 计数器会过期：上次失败超过一个冷却窗了，重新开始计数（别让上周一次
    /// 加这次一次就触发冷却）。
    @discardableResult
    func noteChallengeFailure(for host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = failuresPrefix + host.lowercased()
        let now = Date().timeIntervalSince1970
        let lastAt = defaults.double(forKey: key + ".at")
        // 版本代/网络代对不上 = 上个版本/旧网的计数，重新开始（Gemini #3：
        // 旧版/旧网攒的失败次数不该带到新版/新网凑冷却）。
        // 没写过 .gen/.netgen 的是修 round 之前的旧记录，祖父条款：放行。
        let genStale = defaults.object(forKey: key + ".gen") != nil
            && defaults.integer(forKey: key + ".gen") != defaults.integer(forKey: generationKey)
        let netStale = defaults.object(forKey: key + ".netgen") != nil
            && defaults.integer(forKey: key + ".netgen") != defaults.integer(forKey: networkGenerationKey)
        let count: Int
        if lastAt > 0 && now - lastAt > Self.challengeStormCooldown {
            count = 1
        } else if genStale || netStale {
            count = 1
        } else {
            count = defaults.integer(forKey: key) + 1
        }
        defaults.set(count, forKey: key)
        defaults.set(now, forKey: key + ".at")
        defaults.set(defaults.integer(forKey: generationKey), forKey: key + ".gen")
        defaults.set(defaults.integer(forKey: networkGenerationKey), forKey: key + ".netgen")
        return count >= Self.challengeStormThreshold
    }

    /// 该 host 是不是在风暴冷却里（两次通关失败后 5 分钟内）。
    /// 过期了就顺手清掉计数，别留着下次再凑数。
    func isInChallengeCooldown(for host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = failuresPrefix + host.lowercased()
        let count = defaults.integer(forKey: key)
        guard count >= Self.challengeStormThreshold else { return false }
        let at = defaults.double(forKey: key + ".at")
        // 版本代/网络代对不上 = 旧版/旧网的计数，不作数（Gemini #3）。
        let genStale = defaults.object(forKey: key + ".gen") != nil
            && defaults.integer(forKey: key + ".gen") != defaults.integer(forKey: generationKey)
        let netStale = defaults.object(forKey: key + ".netgen") != nil
            && defaults.integer(forKey: key + ".netgen") != defaults.integer(forKey: networkGenerationKey)
        if Date().timeIntervalSince1970 - at >= Self.challengeStormCooldown || genStale || netStale {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: key + ".at")
            defaults.removeObject(forKey: key + ".gen")
            defaults.removeObject(forKey: key + ".netgen")
            return false
        }
        return true
    }

    func clearChallengeFailures(for host: String) {
        lock.lock(); defer { lock.unlock() }
        clearChallengeFailuresLocked(for: host)
    }

    private func clearChallengeFailuresLocked(for host: String) {
        let key = failuresPrefix + host.lowercased()
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: key + ".at")
        defaults.removeObject(forKey: key + ".gen")
        defaults.removeObject(forKey: key + ".netgen")
    }

    // MARK: - App 版本失效

    /// 当前版本标识（shortVersion + build 都算；任一变了老结论就作废）。
    private var currentAppVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// 锁内调用：版本变了就 bump 代键；mode(for:) 读键时对代，
    /// 对不上即 unknown（旧结论作废；旧键在读到时顺手清掉）。
    private func validateAppVersionLocked() {
        let current = currentAppVersion
        let saved = defaults.string(forKey: versionKey)
        guard saved != current else { return }
        defaults.set(current, forKey: versionKey)
        defaults.set(defaults.integer(forKey: generationKey) + 1, forKey: generationKey)
    }

    private var generationKey: String { "xspCFLearnedModeGeneration" }
}

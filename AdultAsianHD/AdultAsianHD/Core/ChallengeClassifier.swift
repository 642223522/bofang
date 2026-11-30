import Foundation

/// CF 响应分类器（定稿 v3：先分类再升级；2026-11-30 修 round 按 Claude/ChatGPT 审过的规则收紧）。
///
/// 只做分类，不做任何网络动作、不记状态。权威信号优先：
/// - `cf-mitigated: challenge` 响应头 = 挑战（所有挑战类型都有这个头；
///   这是 `.challenge` 的唯一来源——正文再像也不升成 `.challenge`）。
/// - 无头只有 403/503 + HTML + CF 信号（WordPressHTTP.isChallenge 同款）
///   = 弱信号：只对 GET/HEAD 当 `.probableChallenge`；POST 不靠正文升级
///   （挑战页也可能以 200 回给 POST，误判会把一次现铸 POST 推进通关循环；
///   且无头 403/503 更可能是 WAF 封禁，不是挑战）。
/// - 弱正文标记只剩两条：`_cf_chl_opt` 和 `<title>Just a moment`。
///   `challenge-platform` / `cf-turnstile` 在正常 200 页上也常见
///   （JS Detections 的站点会注入 challenge-platform 脚本，带 Turnstile
///   表单的页含 cf-turnstile），不能当挑战证据；`Attention Required`
///   是封禁页标题，不是挑战页标题。
/// - 普通 403 = 封禁，别通关：CF 错误码 1020（规则封）、1006–1010
///   （IP/浏览器封）直接认；没有错误码的 403 也不自动升级。
/// - 429 / 1015 = 限流：退避 + 遵守 Retry-After，绝不重新通关。
/// - 5xx（非挑战）= 瞬时失败：正常重试，不升级。
/// - 200 带挑战 HTML = 挑战页（GET 才认；POST 按原样返回，不升级）。
///
/// 注意：分类器不读整包体——只看前 16KB（挑战标记都在页头），
/// 调用方传 bodyHead 就行，别把几 MB 的体全塞进来。16KB 截断可能劈开
/// 多字节字符，解码用 `String(decoding:as: UTF8.self)`（有损、永不 nil），
/// 别用 `String(data:encoding: .utf8)`（劈开就 nil，CJK 页直接漏判）。
enum CFResponseClass: Equatable {
    /// 正常响应（按原样返回给模块）。
    case ok
    /// 确认的挑战（只有 `cf-mitigated: challenge` 头能给这个结论）。
    case challenge
    /// 弱信号挑战（正文匹配，或 403/503 + HTML + CF 信号，但无头；
    /// 只在 GET/HEAD 上产生）。
    case probableChallenge
    /// 封禁（403 无挑战证据，或 CF 错误码 1020/1006–1010）：硬墙，不通关。
    case forbidden
    /// 限流（429 或 1015）：退避，遵守 Retry-After。
    case rateLimited(retryAfter: TimeInterval?)
    /// 瞬时失败（5xx 非挑战等）：正常重试，不升级。
    case transient
}

enum ChallengeClassifier {
    /// CF 错误码正则：HTML 封禁页写的是 "Error code 1020"（没冒号），
    /// 纯文本写 "error code: 1020"——两种都认；"error 1020"（没 code）也认。
    /// 1020 = 规则封禁；1006–1010 = IP/浏览器封禁；1015 = 限流。
    private static let cfErrorCodeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)error\s*(?:code)?\s*:?\s*(1\d{3})"#
    )

    /// CF 错误码（正文前 16KB 里找 "Error code: 1020" / "Error code 1020" 这类）。
    static func cfErrorCode(from bodyHead: Data?) -> Int? {
        guard let bodyHead, !bodyHead.isEmpty,
              let regex = Self.cfErrorCodeRegex else {
            return nil
        }
        let text = String(decoding: bodyHead, as: UTF8.self)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let codeRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[codeRange])
    }

    /// Retry-After 头：秒数优先；HTTP-date 换算成剩余秒数（已过期的按 0 算）。
    static func retryAfter(from response: HTTPURLResponse?) -> TimeInterval? {
        guard let raw = response?.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(raw), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            return max(0, date.timeIntervalSinceNow)
        }
        return nil
    }

    /// 分类一次响应。bodyHead 只传前 16KB（nil = 没体/没读）。
    /// method 大小写不限；GET/HEAD 以外的方法不认正文弱信号。
    static func classify(response: URLResponse?, bodyHead: Data?, method: String) -> CFResponseClass {
        guard let http = response as? HTTPURLResponse else {
            // 非 HTTP 响应（如 file://）不是 CF 信号，按正常返回。
            return .ok
        }
        let status = http.statusCode
        let isGETLike = method.uppercased() == "GET" || method.uppercased() == "HEAD"

        // 1) 权威信号：cf-mitigated: challenge（任何方法、任何状态码都认）。
        //    这是 .challenge 的唯一来源。
        if let mitigated = http.value(forHTTPHeaderField: "cf-mitigated")?.lowercased(),
           mitigated.contains("challenge") {
            return .challenge
        }

        // 2) 限流：429，或正文错误码 1015。
        if status == 429 || cfErrorCode(from: bodyHead) == 1015 {
            return .rateLimited(retryAfter: retryAfter(from: http))
        }

        // 3) 封禁：CF 错误码 1020 / 1006–1010。
        if let code = cfErrorCode(from: bodyHead),
           code == 1020 || (1006...1010).contains(code) {
            return .forbidden
        }

        // 4) 403/503 + HTML + CF 信号（WordPressHTTP.isChallenge 同款），但无头：
        //    只能算弱信号，且只对 GET/HEAD——无头 403/503 更可能是 WAF 封禁，
        //    绝不能直接当 .challenge（那样会把封禁页推进通关循环）。
        if WordPressHTTP.isChallenge(response: response) {
            if isGETLike {
                return .probableChallenge
            }
            // POST/其他方法：往下走（403 → .forbidden，503 → .transient）。
        }

        // 5) 弱信号：正文含挑战标记——只对 GET/HEAD 当挑战。
        //    标记只剩 _cf_chl_opt 和 <title>Just a moment（见文件头注释）。
        if isGETLike, let bodyHead, looksLikeChallengeHTML(bodyHead) {
            // 200 挑战页也算（挑战页可能是 200）；403/503 在上面已被
            // isChallenge 认过，这里只补没给 CF 信号的那种。
            return .probableChallenge
        }

        // 6) 403（无挑战证据）= 封禁，不自动升级。
        if status == 403 {
            return .forbidden
        }

        // 7) 5xx（非挑战）= 瞬时失败。
        if (500...599).contains(status) {
            return .transient
        }

        return .ok
    }

    /// 正文前 16KB 里有没有挑战标记（只剩两条硬标记，见文件头注释）。
    /// 解码用 String(decoding:as:)——16KB 截断劈开多字节字符也不丢整段。
    static func looksLikeChallengeHTML(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let head = Data(data.prefix(16 * 1024))
        let text = String(decoding: head, as: UTF8.self).lowercased()
        return text.contains("_cf_chl_opt")
            || text.contains("<title>just a moment")
    }
}

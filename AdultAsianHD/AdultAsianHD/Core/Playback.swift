import Foundation

/// 播放快路径：番号 → memojav 静态播单直拼，不抓帖页、不验播单。
/// 点封面的一瞬间就能拼出播单 URL，直接交给 AVPlayer。
/// 线路竞速决出的首选线（按模块 id 存内存，本会话每模块只竞一次、关软件重开再竞）。
/// memojav：静态 m3u8，可直拼快路径；nmcorp：签名 MP4，必须走 loadResource 现解。
/// nil（没竞速 / 没分出胜负 / 两条都死 / 无固定验线）= 按现有逻辑（快路径 + 备线）。
enum PreferredLine: Hashable {
    case memojav
    case nmcorp

    /// 检测页显示用（竞速结果里写哪条线胜出）。
    var displayLabel: String {
        switch self {
        case .memojav: return "MemoJav"
        case .nmcorp: return "NMCorp"
        }
    }
}

enum PlaybackEngine {

    /// 按 URL / 名字判断一条播放线路属于哪种线。
    /// memojav：host 含 memojav 或名字含 MemoJav；
    /// nmcorp：host 含 nmcorp / pvvstream、名字含 NMCorp，或签名 MP4（secure=）。
    /// 认不出的返回 nil（竞速里不算它，播放时按现有逻辑）。
    static func preferredLineKind(of line: PlayLine) -> PreferredLine? {
        guard let url = URL(string: line.url) else { return nil }
        let host = (url.host ?? "").lowercased()
        let name = line.name.lowercased()
        let urlString = line.url.lowercased()
        if host.contains("memojav") || name.contains("memojav") {
            return .memojav
        }
        if host.contains("nmcorp") || host.contains("pvvstream") || name.contains("nmcorp") {
            return .nmcorp
        }
        if urlString.contains("secure=") && url.pathExtension.lowercased() == "mp4" {
            return .nmcorp
        }
        return nil
    }

    private static let codeRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "\\b([A-Za-z]{2,6}-\\d{2,5})\\b")
    }()

    /// 模块抓帖页/播放器页用的 iPhone Safari UA；nmcorp 签名 MP4 走 AVPlayer
    /// 默认 UA（AppleCoreMedia）可能被 CDN 拒，换线时补上同款 UA。
    static let iPhoneUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// 从标题里抠番号，如 "ATID-686 ..." → "ATID-686"。抠不到返回 nil。
    static func javCode(from title: String) -> String? {
        guard let regex = codeRegex else { return nil }
        let range = NSRange(title.startIndex..., in: title)
        guard let match = regex.firstMatch(in: title, options: [], range: range),
              match.numberOfRanges > 1 else { return nil }
        let codeRange = match.range(at: 1)
        guard let swiftRange = Range(codeRange, in: title) else { return nil }
        return String(title[swiftRange]).uppercased()
    }

    /// memojav 静态播单：https://video10.memojav.net/stream/<番号>/master.m3u8
    /// 明文 fMP4 HLS，无 AES 密钥，AVPlayer 原生就能播。
    static func memojavURL(for code: String) -> URL {
        // 番号只含字母数字和横杠，直接拼是安全的
        URL(string: "https://video10.memojav.net/stream/\(code.uppercased())/master.m3u8")!
    }

    /// 快路径 URL：从标题抠番号 → memojav URL，抠不到返回 nil。
    static func fastPathURL(for item: VideoItem) -> URL? {
        guard let code = javCode(from: item.title) else { return nil }
        return memojavURL(for: code)
    }

    /// 直链（AVPlayer 能直接播）：扩展名是 m3u8/mp4/mov，或 URL 里含 .m3u8/.mp4。
    /// .mpd 不再是 AVPlayer 直链（DASH 绝不再往 AVPlayer 送，路由表把它判给 .dash）。
    /// 播单 URL 先过这一关：是直链走现有 AVPlayer，不是再看是不是嵌入页。
    static func isDirectMediaURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https" else { return false }
        let ext = url.pathExtension.lowercased()
        if ["m3u8", "mp4", "mov"].contains(ext) { return true }
        let lower = urlString.lowercased()
        return lower.contains(".m3u8") || lower.contains(".mp4")
    }

    /// 嵌入页（要先解流或 WebView 播）：playerHint 明确标嵌入
    /// （"embed"/"webview"），或 URL 形态是嵌页（路径含 /e/、/embed/、/player/，
    /// 或扩展名是 .html/.htm/.php/.aspx/.jsp）。
    /// 不再对“非直链即嵌页”一刀切（P0-6）：无后缀直链、无 hint 的不透明
    /// URL 不是嵌页，须留给 route(for:) 的 Step 5 兜底（.nativeIntercepted 试播），
    /// 否则 javtiful 这类直链会被误路由进 WebView。
    /// playmogo/dood 这类嵌入页 URL 走这条；huangguo 的直链 HLS 虽然 hint 也是 hlsjs，
    /// 但 URL 本身是 .m3u8，先被上一关认成直链，不会误判。
    /// hlsjs 不再只由后缀决定去向：hlsjs+嵌页 URL 经由 route(for:) 判给 .webView。
    static func isEmbedURL(_ urlString: String, playerHint: String? = nil) -> Bool {
        if let hint = playerHint?.lowercased(),
           hint.contains("embed") || hint.contains("webview") {
            return true
        }
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https" else { return false }
        // 墙后嵌页家族（dood/playmogo 系）：只认已知嵌页路径 /d/、/v/
        //（P2-3：原来“墙后 host 上只要不是带扩展名直链就判嵌页”，同一 host
        // 上无扩展名 MP4 直链 + 显式 hint "mp4" 也会被 Step 3a 的
        // !isEmbedURL guard 拦下走 WebView）。/e/、/embed/、/player/、
        // .html 等形态仍由下面通用分支认，不受收窄影响。
        if !isDirectMediaURL(urlString), isWalledEmbedHost(url.host) {
            let walledPath = url.path.lowercased()
            if walledPath.contains("/d/") || walledPath.contains("/v/") { return true }
        }
        let path = url.path.lowercased()
        if path.contains("/e/") || path.contains("/embed/") || path.contains("/player/") {
            return true
        }
        return ["html", "htm", "php", "aspx", "jsp"].contains(url.pathExtension.lowercased())
    }

    /// 一条可播线路的种类（竞速用；播放路由仍用 route(for:) 的完整判定）。
    enum PlayableLineKind {
        case hls
        case directFile
        case embed
    }

    /// 统一分类器：竞速用这一个入口，不再手写 .m3u8/.mp4 子串判断。
    /// 顺序：
    ///  1. URL 含 .m3u8 → .hls；含 .mp4/.mov → .directFile（沿用 isDirectMediaURL）。
    ///  2. playerHint：exact "mp4"/"direct"/"avplayer" → .directFile；"hls"/"m3u8" → .hls；
    ///     含 "embed"/"webview"/"hlsjs" → .embed（"hlsjs" 不当直链，它明确走 WebView）。
    ///     这一步兜底无扩展名签发直链（如 javtiful 的 /media/video/<id>/720p，
    ///     URL 里没有 .mp4，模块须给 playerHint "mp4"，否则会被下面误判成嵌页。
    ///  3. URL 形态：path 含 /e/、/embed/、/player/ → .embed；墙后嵌页家族
    ///     （dood /d/、/v/，与 isEmbedURL 同款判定）→ .embed；扩展名
    ///     .html/.htm/.php/.aspx/.jsp → .embed（与 isEmbedURL 一致）。
    ///  4. 其余 http(s) URL → .directFile（按内容校验兜底；Step 5 遇 HTML 时回退按嵌页重验）。
    ///  5. 非 http(s) / 空 URL → nil。
    static func classifyPlayableLine(_ line: PlayLine) -> PlayableLineKind? {
        let trimmed = line.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https" else { return nil }
        if isDirectMediaURL(trimmed) {
            return trimmed.lowercased().contains(".m3u8") ? .hls : .directFile
        }
        if let hint = line.playerHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !hint.isEmpty {
            if hint == "mp4" || hint == "direct" || hint == "avplayer" { return .directFile }
            if hint == "hls" || hint == "m3u8" { return .hls }
            if hint.contains("embed") || hint.contains("webview") || hint.contains("hlsjs") { return .embed }
        }
        let path = url.path.lowercased()
        if path.contains("/e/") || path.contains("/embed/") || path.contains("/player/") { return .embed }
        // P2-2：墙后嵌页家族的 /d/、/v/ 形态（dood /d/xxx）——与 isEmbedURL
        // 同款判定（非直链 + 墙后 host + /d/ 或 /v/）。不补的话，无 hint 的
        // dood /d/xxx 会掉进下面 .directFile，竞速说明把它标成
        // “无需竞速（直链）”，而 isEmbedURL/route(for:) 认它是嵌页，两边不一致。
        // R5：删掉冗余的 !isDirectMediaURL 判——第 1 步已提前返回，是直链
        // 到不了这里，到这里时它恒为真。
        if isWalledEmbedHost(url.host),
           (path.contains("/d/") || path.contains("/v/")) { return .embed }
        // .html/.htm/.php/.aspx/.jsp 无 hint 链接是嵌页（与 isEmbedURL 一致；
        // 原来掉进下面 .directFile，与 isEmbedURL/route(for:) 不一致）。
        if ["html", "htm", "php", "aspx", "jsp"].contains(url.pathExtension.lowercased()) { return .embed }
        return .directFile
    }

    /// 按播放真实顺序排序候选线：模块返回顺序；preferredKind 有值时把该种线提到最前
    /// （其余保持原顺序）。播放试线就是这个顺序（失败换下一条未试过的线）。
    static func orderPlayableLines(_ lines: [PlayLine], preferredKind: PreferredLine?) -> [PlayLine] {
        guard let preferred = preferredKind else { return lines }
        let preferredLines = lines.filter { preferredLineKind(of: $0) == preferred }
        let rest = lines.filter { preferredLineKind(of: $0) != preferred }
        return preferredLines + rest
    }

    /// URL 里是否含签名/token 参数（现铸签名、一次性 token 类）。
    /// 查 query 参数名，不只查子串，避免把路径里偶然出现的词误判。
    static func isSignedURL(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        if lower.contains("auth_key") || lower.contains("authkey") { return true }
        guard let components = URLComponents(string: urlString),
              let queryItems = components.queryItems else { return false }
        let signedNames: Set<String> = ["token", "access_token", "auth", "sign", "signature", "secure", "expires", "exp", "st", "key"]
        return queryItems.contains { signedNames.contains($0.name.lowercased()) }
    }

    /// AVPlayer 不支持的非原生容器（.mkv/.flv/.avi/.webm）：只认扩展名，
    /// 编码未知时不猜（URL 看不出编码），由软解引擎或失败报错兜底。
    static func isUnsupportedContainer(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return ["mkv", "flv", "avi", "webm"].contains(url.pathExtension.lowercased())
    }

    /// 明文静态线：先裸连、失败再升级拦截器的候选。
    /// 条件：hint 是 native/缺失，URL 是明文 .m3u8/.mp4，无签名、无自定义头、无 Cookie。
    static func isPlainStaticLine(_ line: PlayLine) -> Bool {
        let hint = (line.playerHint ?? "").lowercased()
        guard hint.isEmpty || hint.contains("native") else { return false }
        guard !isSignedURL(line.url) else { return false }
        guard line.headers?.isEmpty != false, line.cookie?.isEmpty != false else { return false }
        guard let url = URL(string: line.url) else { return false }
        let ext = url.pathExtension.lowercased()
        return ext == "m3u8" || ext == "mp4"
            || line.url.lowercased().contains(".m3u8")
            || line.url.lowercased().contains(".mp4")
    }

    /// hlsjs 现铸签名线：hint 是 hlsjs 且 URL 带签名（黄果类）。播放时刻一律重新现铸。
    static func isHLSJSSignedLine(_ line: PlayLine) -> Bool {
        let hint = (line.playerHint ?? "").lowercased()
        return hint.contains("hlsjs") && isSignedURL(line.url)
    }

    /// 需要拦截器取流的线：签名 URL、自定义头、Cookie、Referer 任一非空。
    /// hls.js 发不出这些头（Referer 是浏览器禁设头，Cookie/自定义头也受限），
    /// 这类线必须走 .nativeIntercepted，由拦截器代发请求。
    /// round #37 第 3 项：原来两处 needsIntercept 都没算 referer，tubejav 的
    /// sadie 线（Referer=嵌页页才 200）被送进 hls.js 导致无限缓冲。
    static func needsIntercept(_ line: PlayLine) -> Bool {
        isSignedURL(line.url)
            || line.headers?.isEmpty == false
            || line.cookie?.isEmpty == false
            || line.referer?.isEmpty == false
    }

    /// hls.js 能不能接这条线：Referer 是浏览器禁设头，hls.js 经 XHR 也发不出，
    /// 带 Referer 的线绝不能进 hls.js；Cookie/自定义头 hls.js 经 xhrSetup /
    /// withCredentials 能带上，分片需头（-12881）回退 hls.js 仍保留给这类线。
    static func canHLSJSServe(_ line: PlayLine) -> Bool {
        line.referer?.isEmpty ?? true
    }

    /// 路由表（Q5：证据优先——内容事实 > URL 形态 > hint > 默认）。
    /// 内容事实（首响应状态、重定向落点、首字节签名）只有取过才知道，路由时
    /// 只能按形态 + hint 判；取过之后的内容事实记进账本/不匹配记录，下次同模块
    /// 同模板走路线记忆。hint 只调梯子方向与升级 P 的先验，绝不强制指定播放器。
    /// - .mpd → .dash（绝不再往 AVPlayer 送）。
    /// - 非原生容器（.mkv/.flv/.avi/.webm）→ .softDecoder；没集成软解时路由到
    ///   .nativeIntercepted，失败时由 markFailed 报明确错误，不无意义重试。
    /// - 媒体形态（.m3u8/.mp4/.mov）：内容优先——hint=embed/webview + 媒体 URL
    ///   不再直接进 WebView（是 HLS 先走 D/P；“须在页上下文里取”的含义记到
    ///   不匹配日志里，梯度里再考虑 WebView）。hint=hlsjs 的 HLS：带头/签名/Referer
    ///   的先走拦截器（hls.js 发不出这些头），只有明文无头的才优先 hls.js，
    ///   其次才是拦截器那条（.nativeIntercepted，标明为 Native HLS 兼容实现，
    ///   不要把拦截器说成 hls.js）；hls.js 失败 → 回退到 .nativeIntercepted（一步，不循环）。
    ///   hlsjs+MP4 也可能需要 Cookie/Referer，走 .nativeIntercepted，不直接丢给 AVPlayer 裸播。
    /// - URL 含签名/token、模块给了自定义头/Cookie → .nativeIntercepted。
    /// - hint=native+明文 → .native；未知 hint 先按 URL 形态判，判不出走 .nativeIntercepted 试播。
    /// - 签名/token/加密/有自定义头/Cookie 的线直接走拦截器，不试裸连；
    ///   只有明文静态、无加密、无自定义头的线才先裸连、失败再升级拦截器（见 markFailed）。
    /// - 嵌页形态（/e/、/embed/、/player/、.html/.php 或 embed/webview hint）
    ///   → .webView；无 hint 的不透明 URL → .nativeIntercepted 试播（Step 5，
    ///   hint=native+嵌页是 hint_vs_content）。
    static func route(for line: PlayLine) -> PlayerEngine {
        let hint = (line.playerHint ?? "").lowercased()
        let lower = line.url.lowercased()
        guard let url = URL(string: line.url),
              url.scheme == "http" || url.scheme == "https" else {
            // 非 http(s) 地址（如自定义 scheme 的 epLink 被误当成线）：判不出，
            // 走拦截器试播，不直接报错。
            return .nativeIntercepted
        }
        let ext = url.pathExtension.lowercased()
        // 1. .mpd → DASH（在 isEmbedURL 之前判：.mpd 不是 AVPlayer 直链，
        //    也不是嵌页路径形态，必须先按 DASH 分流）。
        //    能力判定：有 dash.js → .dash；无 dash.js 但有软解 → .softDecoder；
        //    两者都没有 → 仍返回 .dash（不静默丢线），由 routeLine 的 fast-fail
        //    直接报明确错误并切下一条线；能力探测中途变化时，B 路 DASHPlayerView
        //    的 JS 报错 → markFailed 切线仍是第二道网。
        //    不改走 Native HLS 兼容实现：AVPlayer 解析不了 DASH manifest，
        //    拦截器把 .mpd 的 XML 当媒体喂进去只会报一个含糊的 -11800，
        //    不如明确报错。
        if ext == "mpd" || lower.contains(".mpd") {
            if PlaybackCapabilities.hasDASH {
                return .dash
            }
            if PlaybackCapabilities.hasSoftwareDecoder {
                return .softDecoder
            }
            return .dash
        }
        // 2. 非原生容器 → 软解（无软解则拦截器试播，失败报明确错误）。
        if ["mkv", "flv", "avi", "webm"].contains(ext) {
            return PlaybackCapabilities.hasSoftwareDecoder ? .softDecoder : .nativeIntercepted
        }
        // 3. 媒体形态（m3u8/mp4/mov）：内容优先，hint 只调起手路线。
        //    hint=embed/webview + 媒体 URL 不再直接进 WebView（Q5：内容优先，是 HLS 先走 D/P；
        //    “须在页上下文里取”的含义记到不匹配日志里，梯度里再考虑 WebView）。
        //    （P0-2：Step 3 移到 Step 3a 之前——媒体形态先判，显式直链 hint
        //    不再能把带扩展名的媒体 URL 从 Step 3 手里抢走。）
        let isMediaForm = ["m3u8", "mp4", "mov"].contains(ext)
            || lower.contains(".m3u8") || lower.contains(".mp4")
        if isMediaForm {
            if hint.contains("hlsjs") {
                if ext == "m3u8" || lower.contains(".m3u8") {
                    // 带头/签名/Referer 的 hlsjs 线不能进 hls.js（发不出头），走拦截器；
                    // 只有明文、无自定义头、无 Cookie、无 Referer 的才进 hls.js。
                    if needsIntercept(line) { return .nativeIntercepted }
                    return PlaybackCapabilities.hasHLSJS ? .hlsjs : .nativeIntercepted
                }
                // hlsjs+MP4 也可能需要 Cookie/Referer，走拦截器，不裸播。
                return .nativeIntercepted
            }
            if needsIntercept(line) { return .nativeIntercepted }
            if hint.contains("native") || hint.isEmpty { return .native }
            // 未知 hint 的媒体 URL：形态判得出，走拦截器试播。
            return .nativeIntercepted
        }
        // 3a. 显式直链 hint（classifyPlayableLine 的既有映射：exact "mp4"/
        //     "direct"/"avplayer" → 直链文件，"hls"/"m3u8" → HLS）。
        //     （P0-2：① "native" 已从这里移除——hint=native 不再强制直链，
        //     嵌页形态（"…/e/xyz" + hint "native"）不再被劫持进 .nativeIntercepted，
        //     由 Step 4 按形态判进 WebView；② 前置 guard !isEmbedURL：.html +
        //     hint "mp4" 这类嵌页形态不再错走 .native。）
        //     无扩展名直链（如 /media/video/<id>/720p + hint "mp4"）在此认出，
        //     不再掉进 Step 4 被 isEmbedURL 误判成嵌页（P0-6：javtiful 回归）。
        //     hint 含 hlsjs 不走这里：classify 把它归为嵌页，hlsjs+媒体 URL
        //     由上面 Step 3 的 hlsjs 分支处理，hlsjs+嵌页 URL 走 Step 4。
        //     带签名/自定义头/Cookie/Referer 或无扩展名 → .nativeIntercepted；
        //     明文带扩展名 → .native（与 Step 3 的同类分支一致）。
        let directHint = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isEmbedURL(line.url, playerHint: nil),
           ["mp4", "direct", "avplayer", "hls", "m3u8"].contains(directHint) {
            // 带签名/自定义头/Cookie/Referer 或无扩展名 → .nativeIntercepted；
            // 明文带扩展名 → .native（与 Step 3 的同类分支一致）。
            if needsIntercept(line) || ext.isEmpty { return .nativeIntercepted }
            return .native
        }
        // 4. 嵌页形态 → WebView（isEmbedURL 已收紧：只认 embed/webview hint
        //    或嵌页路径形态；无 hint 的不透明 URL 不再误判，在 Step 5 兜底）。
        if isEmbedURL(line.url, playerHint: line.playerHint) {
            return .webView
        }
        // 5. 不透明 URL → 拦截器试播。
        if ext.isEmpty {
            return .nativeIntercepted
        }
        return .native
    }

    /// 该线路播放时要带的 HTTP 请求头。只给签名 MP4 线（nmcorp/cdn2.pvvstream
    /// 的 vid_*p.mp4?secure=…）：模块取播放器页时带 Referer=帖页才拿到签名，
    /// AVPlayer 默认不带 Referer，CDN 会拒 → 黑屏；补 Referer=帖页 + iPhone UA。
    /// memojav m3u8 快路径真机已播通，不动它，返回 nil。
    static func headers(forLineURL urlString: String, referer: String?) -> [String: String]? {
        guard let url = URL(string: urlString),
              url.pathExtension.lowercased() == "mp4" else { return nil }
        let host = url.host?.lowercased() ?? ""
        guard host.contains("pvvstream") || host.contains("nmcorp")
                || urlString.contains("secure=") else { return nil }
        var headers = ["User-Agent": iPhoneUserAgent]
        if let referer, !referer.isEmpty {
            headers["Referer"] = referer
        }
        return headers
    }
}

enum PlayerStatus: Equatable {
    case idle
    case loading
    case playing
    case failed(String)
}

/// MP4 修复 H6：起播阶段（DetailView 的“正在解析播放线路…”改成阶段文案）。
enum LoadingStage: Equatable {
    case resolving          // 正在解析播放线路（模块 loadResource / 线路路由）
    case fetching           // 正在取播放信息（loader 取头/moov 中，带真实字节进度）
    case waitingFirstFrame  // 播放信息已取到、item 已 ready，等首帧
}

/// 只管 URL 与线路状态；AVPlayer 本身由 Views 层的自定义播放器
/// （CustomPlayerView：AVPlayerLayer + 自绘底条，不用 AVPlayerViewController），
/// 嵌入页由 WebViewPlayer.swift（页内播）+ EmbedStreamExtractor.swift（解流）负责，
/// ViewModel 只做路由：直链 → 现有 AVPlayer，嵌入页 → 先解流、解不出再 WebView。
/// 播放流程：快路径先上（不抓帖页、不验播单），后台再跑模块的 loadResource 拿备线；
/// 快路径失败时自动切备线，备线也都失败才报 failed。
/// nmcorp 签名 MP4 换线时带上 Referer + iPhone UA（AVPlayer 默认不带，CDN 会拒），
/// 由 currentHeaders 交给 PlayerView 去建 AVURLAsset。
@MainActor
final class PlayerViewModel: ObservableObject {

    @Published var lines: [PlayLine] = []
    @Published var currentURL: URL?
    /// 当前线路播放时要带的 HTTP 请求头（nmcorp 签名 MP4 的 Referer/UA；memojav 快路径为 nil）。
    @Published var currentHeaders: [String: String]?
    /// 当前线路走的播放器引擎（路由表定；DetailView 按它显示对应播放器）。
    /// stop() 时重置回 .native。
    @Published var currentEngine: PlayerEngine = .native
    /// 播放配置版本号：setCurrent 最后 +1（URL/头/引擎/拦截器已全部提交），
    /// 它是配置提交完成的权威触发（控制器以它为准，不依赖 SwiftUI/Combine
    /// 各自观测不同属性的时序；但不是字面唯一的触发——旧的 url/engine
    /// 触发保留，见 CustomPlayerView）。只增不减；&+= 防溢出 trap。
    @Published private(set) var playbackRevision = 0
    /// 终局失败版本号：routeLine 内自行报终局失败时 +1（目前只有
    /// hlsjs/dash 地址非法一处，见 1263 行）。备线块用它判断
    /// routeLine 是否刚报了新的终局失败——字符串比对不够（新报原因
    /// 与旧原因文本完全相同时会误判为陈旧）。只增不减；&+= 防溢出 trap。
    /// 维护规矩：以后 routeLine 里新增自行报失败（status = .failed）
    /// 且返回 false 的分支时，必须同步 +1，否则备线块的判断失效。
    private var terminalFailureRevision: UInt64 = 0
    /// 拦截器实例（currentEngine == .nativeIntercepted 时才有）：
    /// ViewModel 强持有，CustomPlayerView 用它给 asset 挂 delegate；
    /// 换线/stop 时释放，旧 item 的 delegate 随 controller 手里的强引用续命到换项。
    private(set) var resourceLoader: HLSResourceLoader?
    @Published var status: PlayerStatus = .idle
    @Published var failureReason: String?
    /// MP4 修复 H6：起播阶段与进度（DetailView 的状态文案用）。
    @Published var loadingStage: LoadingStage = .resolving
    @Published var loadingProgressBytes: Int64 = 0
    @Published var loadingProgressTotalBytes: Int64?
    /// F12：本线起播时刻（setCurrent 时置）——看门狗的绝对上限从这里起算，
    /// 不是从 replaceItem 起（解析/预取的几秒也要算进去）。
    private(set) var lineStartupAt = Date()
    /// MP4 修复 H6：DetailView 的状态文案（阶段 + 真实字节进度；无假百分比）。
    var loadingStatusText: String {
        switch loadingStage {
        case .resolving:
            return "正在解析播放线路…"
        case .fetching:
            let received = formatMB(loadingProgressBytes)
            if let total = loadingProgressTotalBytes, total > 0 {
                return "正在取播放信息（\(received) / \(formatMB(total))）"
            }
            return "正在取播放信息（已收到 \(received)）"
        case .waitingFirstFrame:
            return "正在等首帧…"
        }
    }
    /// MB 格式化（一位小数；< 1MB 显示 KB）。
    private func formatMB(_ bytes: Int64) -> String {
        if bytes < 1024 * 1024 {
            return String(format: "%.0f KB", Double(bytes) / 1024)
        }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }
    /// 正在用页内 WebView 播的嵌入页地址（非 nil 时 DetailView 显示 WebView 播放器，不显示 AVPlayer）。
    @Published var webViewURL: URL?
    /// 嵌页线自带的 referer（item 8：playEmbedLine 进入时记；只在 webViewURL 非空时有效，
    /// webViewReferer 的计算属性里 gate 掉 webViewURL == nil 的情况，旧值漏不到下一条线）。
    private var currentEmbedReferer: String?
    /// 嵌页首次加载用的 Referer（item 8）：线路自带的 referer 优先，否则取当前帖页 currentItemLink；
    /// webViewURL 为空时一律 nil。tubejav 5015048 的教训：嵌页页本身 403 是因为首次加载没带
    /// Referer=帖页（沙箱已证带帖页 Referer 能拿到 200）；后续导航 WebKit 自己带，不用再写。
    var webViewReferer: String? {
        guard webViewURL != nil else { return nil }
        if let r = currentEmbedReferer, !r.isEmpty { return r }
        return currentItemLink
    }
    /// 嵌入重试计数（run #20 F3）：retryEmbed() 每点一次 +1；
    /// WebViewPlayerView 监听它，重试时把探针整套状态清掉重开
    ///（看门狗的 failedReported/loadStartedAt/challengeReloaded 都归零，
    /// 同一 URL 重试也有新鲜的 45 秒窗口）。
    @Published var embedRetryNonce = 0
    /// 正在跑混合解流（无界面 WebView 抽直链）时为 true，DetailView 显示“正在解析嵌入播放…”。
    @Published var isResolvingEmbed = false

    /// 已经失败过的线路 URL（切线时跳过，不来回横跳）
    private var failedURLs: Set<String> = []
    /// 引擎强制覆盖（URL → 引擎）：裸连失败升级、hls.js ⇄ 拦截器回退都走这里，
    /// 同一条线只回退有限次（见 triedEngineFallbacks），不循环。
    /// 手动切线/点播时清掉该 URL 的覆盖，重新按路由表定。
    private var engineOverrides: [String: PlayerEngine] = [:]
    /// 最近一次 switchLine 点的线 URL：switchLine 的 hev1 探针是异步的，
    /// 用户连点两条线时，过期探针回来不许把旧线路由进来（只认最新点的线）。
    private var latestSwitchLineURL: String?
    /// 已试过的引擎回退（"URL|引擎"）：同一条线同一引擎只回退一次。
    private var triedEngineFallbacks: Set<String> = []
    /// 因过期/一次性 token 失败的 URL：不再自动重试同一条线（只认手动点播）。
    private var expiredTokenURLs: Set<String> = []
    /// 重铸已试过的 URL（一次播放只重铸一次，不循环重铸）：
    /// 密钥链与非密钥链共用这一个集合——一个 URL 在所有层加起来最多重铸一次，
    /// 密钥层试过、播单/分片层就不再试，反之亦然（round #37 第 5 项 A 档）。
    /// play(item:)/stop() 时清掉（新片/新一集重新算）。
    private var recastAttemptedURLs: Set<String> = []
    /// F3：起播期（H5）重铸链计数——按重铸入口 link 计，每 link 最多 2 次。
    /// 每重铸一次都现铸出新 URL 字符串，per-URL once-set 永远绑不住链，
    /// 不封顶会无限重铸烧预算。播中分支不走这个计数（不封顶，沿用旧行为）。
    /// 取舍：link 按片/集计——同一片换线也共享这 2 次额度；
    /// 2 次用完后第三次起播烧完走正常梯子终端，不再重铸。
    /// play(item:host:) 时清掉（新片/新一集重新算）。
    private var startupRecastCountByLink: [String: Int] = [:]
    /// 待消费的重铸续播点（C-P1c）：只有 attemptNonKeyRecast 成功、切到重铸线时才置
    ///（秒数 + 重铸线 URL 一起记；控制器 load() 只在加载的 URL 就是这条重铸线时
    /// 才消费一次）。重铸失败时不置——梯子线从 0:00 起；新会话时控制器清掉。
    /// 归 Playback 管，不归控制器：只有这里知道重铸到底成没成——控制器提前置标志
    /// 会在重铸失败走梯子时误续播（ChatGPT C-P1c 的原 bug：密钥层 403 也置标志，
    /// 普通备用线进 load() 会跳到失败点续播）。
    private(set) var pendingRecastResumeSeconds: Double?
    private(set) var pendingRecastLineURL: String?

    /// 取走待消费的重铸续播点（C-P1c）：只有要加载的 URL 就是重铸线时才给（并清掉）；
    /// 其它线（梯子/手动切线）不给，标志留着等重铸线自己来取。
    /// 返回秒数（nil = 没有待消费的重铸续播点，或这条线不是重铸线）。
    func consumePendingRecastResume(for url: URL?) -> Double? {
        guard let seconds = pendingRecastResumeSeconds,
              let lineURL = pendingRecastLineURL,
              let url, url.absoluteString == lineURL else { return nil }
        pendingRecastResumeSeconds = nil
        pendingRecastLineURL = nil
        return seconds
    }

    /// 新会话：重铸续播点作废（不是同一部片/同一集的失败恢复）。
    func clearPendingRecastResume() {
        pendingRecastResumeSeconds = nil
        pendingRecastLineURL = nil
    }
    /// 当前片/当前集的现铸入口（分集 epLink）：hlsjs 签名线播放时刻现铸、密钥 403 重铸都用它。
    /// play(item:host:) 没有 epLink，只有 playLine(_:recastLink:) 能给它。
    private var currentRecastLink: String?
    private var currentRecastTitle: String?
    /// 当前 host（play(item:host:) 存下，供 routeLine/playLine 的现铸分支调 loadResource 用）。
    /// 不改 play(item:host:) 的签名。
    private var currentHost: WidgetHost?
    /// 每次 play 换一个 generation，旧的后台备线任务回来发现对不上就丢弃，
    /// 防止切到别的片后旧备线写回 lines。
    /// internal（不 private）：自定义播放器靠它区分“新片/新一集”（从 0:00 起）
    /// 还是“同片切线”（保当前进度）。
    var playGeneration = UUID()
    /// 当前片的帖页链接：nmcorp 签名 MP4 的 Referer 就用它（模块取播放器页时也是这个 Referer）。
    private var currentItemLink: String?

    /// item 18 方案 A：当前线声明的正片起点（秒；MissAV 片头拼接用）。
    /// 只有模块显式声明的线才有值；nil = 不跳过。CustomPlayerView.load()
    /// 在新会话无续播点时用它当起播 seek 点；currentURL 在代理线二次
    /// load 时仍是原始线地址，查得到同一条线。
    var skipToSecondsForCurrentLine: Double? {
        guard let urlString = currentURL?.absoluteString else { return nil }
        return lines.first(where: { $0.url == urlString })?.skipToSeconds
    }
    /// 正在跑的混合解流（一次只跑一路；换线/停播时取消，旧结果写不回来）。
    private var embedExtractor: EmbedStreamExtractor?
    private var embedTask: Task<Void, Never>?
    /// 后台备线任务（play(item:host:) 的 loadResource）与分集现铸任务
    /// （playLine 的 hlsjs 重铸）：只捕获 host/item/generation 等值，
    /// await 之后才取 self；stop()/play()/playLine()/closeWebView() 取消，
    /// 关页后不再自动起播。
    private var backupTask: Task<Void, Never>?
    private var recastTask: Task<Void, Never>?
    /// 备线还在路上（backupTask 未回来）：快路径失败时先不报红字，等备线。
    /// round #37 第 6 项：备线要 7–17 秒才到，红字不能抢在备线前面。
    private var isBackupLoading = false
    /// 备线未到时已失败的线路原因（等备线回来、无可用线时再报）。
    private var deferredFailureReason: String?

    /// 回环代理实例（currentEngine == .proxy 时持有；换线/停播时释放，见 releaseProxy）。
    private var proxyServer: LoopbackProxyServer?
    /// 代理上游最终失败账（seek-404 修复轮）：.proxy 模式下 resourceLoader
    /// 为 nil，代理失败记进这本（ProxyFailureLedger 自带锁，代理 fetch
    /// Task 同步回调、markFailed 主线程读）；setCurrent 换线时整本清掉。
    private let proxyFailureLedger = ProxyFailureLedger()
    /// item 7④棘轮：本次会话内判死直连、强制走代理的 host（只加不减；
    /// play()/playLine()/stop() 不清——同一会话内换线也不再直连试错）。
    /// 重建 loader 时当快照传进去（forcedProxyHosts）。
    private var proxyForcedHosts: Set<String> = []
    /// item 7④：播单原文缓存（本次播放共用；loader 与代理首取的播单原文
    /// 按原始 URL 存入，重建时复用、不重拉）。play()/playLine()/stop()
    /// 时清掉（新片的线是新现铸的地址、旧 token 已失效）。
    private let playlistCache = PlaylistTextCache()
    /// 回环播放地址（.proxy 时为 127.0.0.1 入口 URL，否则 nil）。
    @Published var proxyURL: URL?
    /// 播放用的实际地址：代理时为回环 URL，否则为线路原地址。
    /// DetailView 把它传给 CustomPlayerView（不是 currentURL——代理时播放器
    /// 只能看到回环地址，原始 https 地址只留在 ViewModel 里作线路身份）。
    var playerURL: URL? { proxyURL ?? currentURL }
    /// 代理是否在播单里见过 skd://（FairPlay）：CustomPlayerController 读它报明确错误。
    var proxyEncounteredFairPlay: Bool { proxyServer?.hasEncounteredFairPlay() == true }

    /// 当前播放尝试的账本 id（routeLine 起新线时开，markPlaying/markFailed 终局时结）。
    private var ledgerAttemptId: UUID?
    /// 当前账本尝试对应的线路 URL（换引擎重进 routeLine 时不另开账本）。
    private var ledgerAttemptLineURL: String?
    /// 当前片/当前集是否在播放时刻现铸过（账本 stage 用）。
    private var ledgerRecastAtPlay = false
    /// 播放器自身日志（errorLog/accessLog，CustomPlayerController 回传）：
    /// errorLog 的 URI 是 AVPlayer 实际请求失败的地址（绕过判定用），
    /// accessLog 的 serverAddress 说明实际连到了哪台 IP、有没有换过服务器。
    private var lastPlayerErrorURI: String?
    private var lastPlayerServerAddress: String?
    private var lastPlayerAddressChanges: Int = 0
    /// 绕过信号：errorLog 指向原始 https 地址且在期望账本里
    /// （宿主改写过它，AVPlayer 却直接去取了原地址）——升级 P 的条件之一。
    private var lastBypassSignal = false
    /// 路由时记的不匹配记录 id（终局时把 outcome 与嗅探结果补上去）。
    private var pendingMismatchId: UUID?
    /// 当前片的 item id（账本/不匹配记录用；play(item:) 里记）。
    private var currentItemId: String?

    /// 当前片的模块 id（账本/路线记忆用；host 的 stream 模块 id）。
    private var currentModuleId: String {
        guard let host = currentHost else { return "" }
        return host.modules.first(where: { $0.type == "stream" })?.id
            ?? host.modules.first?.id ?? ""
    }

    // MARK: - 回环代理（P 路）生命周期

    /// 释放代理：停监听、清入口 URL。换线/切引擎/停播时调。
    private func releaseProxy() {
        proxyServer?.stop()
        proxyServer = nil
        proxyURL = nil
    }

    /// 给一条线起回环代理：建 server（身份头与拦截器同款），异步起监听；
    /// 就绪后生成入口 URL 交给播放器（playerURL），播放器视图随 proxyURL 变而重建 item。
    /// 起不来：记 sticky 失败（以后不再试 P），直接报失败走梯子（markFailed 继续到 J/下一条线）。
    private func startProxy(for line: PlayLine) {
        releaseProxy()
        guard let originalURL = URL(string: line.url) else {
            failureReason = "这条线路的地址不对，播不了"
            status = .failed(failureReason!)
            return
        }
        // seek-404 修复轮：账本先取到本地，失败回调闭包捕获它（见下）。
        let failureLedger = proxyFailureLedger
        let server = LoopbackProxyServer(
            headers: interceptedHeaders(for: line),
            cookieScope: currentModuleId.isEmpty ? nil : currentModuleId,
            playlistCache: playlistCache,
            // item 5 B-tier：代理层 403 刷新回调（本类的 proxyRefreshHandler）。
            refreshHandler: { [weak self] url, sequence in
                guard let self else { return nil }
                return await self.proxyRefreshHandler(staleURL: url, mediaSequence: sequence)
            },
            // seek-404 修复轮：代理上游最终失败记进 proxyFailureLedger，
            // markFailed 查得到 404/410 码与分层。闭包直接捕获账本
            //（不捕获 self：回调在代理 fetch Task 上同步调，进不了
            // @MainActor 的 ViewModel；账本不回指任何人，无环）。
            upstreamFailureHandler: { stage, statusCode, upstreamURL, loopbackURL in
                failureLedger.record(stage: stage, statusCode: statusCode, upstreamURL: upstreamURL, loopbackURL: loopbackURL)
            }
        )
        proxyServer = server
        server.setRestartHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.proxyServerRestarted()
            }
        }
        // start 的 completion 在监听队列上调：跳回主线程再碰 ViewModel 的状态。
        server.start { [weak self] ok in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 换线/停播后才就绪的监听：server 已被释放，不认（不复活旧代理）。
                guard self.proxyServer === server else { return }
                if ok {
                    self.proxyURL = server.entryURL(for: originalURL)
                    if self.proxyURL == nil {
                        self.markFailed("回环代理启动失败")
                    } else {
                        // item 14：代理就绪后首帧预取一次（播单/首分片或 MP4
                        // moov/首关键帧进缓存；失败静默，不阻塞起播）。
                        server.beginFirstFramePrefetch(for: originalURL)
                    }
                } else {
                    PlaybackCapabilities.loopbackProxyBindFailed = true
                    self.releaseProxy()
                    self.markFailed("回环代理启动失败")
                }
            }
        }
    }

    /// 监听重启（进程挂起后端口变了）：同一 server、同一 token，只换端口；
    /// 重新生成入口 URL，播放器看到新 URL 重建 item，同 generation 下按当前进度续播。
    private func proxyServerRestarted() {
        guard let server = proxyServer, let url = currentURL else { return }
        proxyURL = server.entryURL(for: url)
    }

    /// 播放器自身日志回传（CustomPlayerController 在失败/首帧时调）：
    /// errorLog 的 URI 是 AVPlayer 实际请求失败的地址，accessLog 的 serverAddress
    /// 说明实际连到了哪台 IP、有没有换过服务器。顺带算绕过信号：
    /// errorLog 指向原始 https 地址且在期望账本里，即宿主改写过它、AVPlayer 却直接取了原地址。
    func recordPlayerLogs(errorURI: String?, serverAddress: String?, addressChanges: Int) {
        lastPlayerErrorURI = errorURI
        lastPlayerServerAddress = serverAddress
        lastPlayerAddressChanges = addressChanges
        lastBypassSignal = false
        if let errorURI, let errorURL = URL(string: errorURI),
           (errorURL.scheme == "http" || errorURL.scheme == "https"),
           errorURL.host != "127.0.0.1" {
            var expectedHashes = Set<String>()
            if let loader = resourceLoader {
                expectedHashes.formUnion(loader.knownKeyURLStrings().map { PlaybackLedger.templateHash(for: $0) })
                if let current = currentURL?.absoluteString {
                    expectedHashes.insert(PlaybackLedger.templateHash(for: current))
                }
            }
            if let server = proxyServer {
                expectedHashes.formUnion(server.expectedTemplateHashes())
            }
            if expectedHashes.contains(PlaybackLedger.templateHash(for: errorURI)) {
                lastBypassSignal = true
            }
        }
    }

    // MARK: - 账本 / 不匹配 / 路线记忆

    /// 路线记忆的键（模块 + host + URL 模板哈希 + hint + 网络类）。
    private func routeMemoryKey(for line: PlayLine) -> RouteMemoryKey {
        RouteMemoryKey(
            moduleId: currentModuleId,
            host: URL(string: line.url)?.host ?? "",
            urlTemplateHash: PlaybackLedger.templateHash(for: line.url),
            hint: line.playerHint ?? "",
            networkClass: PlaybackLedger.networkClass
        )
    }

    /// 身份配方摘要（路线记忆里记“这次走通用了哪套身份”，供下次复用）：
    /// UA + Referer 是底，Cookie/模块自定义头有才加。
    private func identityRecipe(for line: PlayLine) -> String {
        var parts = ["UA", "Referer"]
        if line.cookie?.isEmpty == false { parts.append("Cookie") }
        if line.headers?.isEmpty == false { parts.append("模块头") }
        return parts.joined(separator: "+")
    }

    /// 嗅探类型（路线记忆里记“这次靠什么内容事实判的”）：
    /// 代理首取 / 拦截器预检 / JS 的 XHR / 页内 WebView / 无。
    private func currentSniffType() -> String {
        switch currentEngine {
        case .proxy: return "proxy-first-fetch"
        case .nativeIntercepted: return "loader-preflight"
        case .hlsjs, .dash: return "js-xhr"
        case .webView: return "webview"
        case .native, .softDecoder: return "none"
        }
    }

    /// 嗅探结果摘要（终局时写进不匹配记录）：代理/拦截器各自首取的状态与种类。
    private func sniffDescription() -> String {
        var parts: [String] = []
        if let server = proxyServer {
            let (_, actual) = server.bookSnapshot()
            if let first = actual.first {
                parts.append("代理首取 \(first.upstreamStatus.map(String.init) ?? "无响应")（\(first.kindLabel)）")
            }
        }
        if let loader = resourceLoader {
            let book = loader.requestBookSnapshot()
            if let first = book.first {
                parts.append("拦截器首取 \(first.statusCode.map(String.init) ?? "无响应")（\(first.kind)）")
            }
        }
        if parts.isEmpty { return "无实际请求" }
        return parts.joined(separator: "；")
    }

    /// 起一条新账本（routeLine 进新线时调；同线换引擎重进不另开）。
    /// 播放器日志与绕过信号按线清零（上一条线的信号不能带到下一条线）。
    private func beginLedgerAttempt(for line: PlayLine) {
        ledgerAttemptId = PlaybackLedger.shared.beginAttempt(
            moduleId: currentModuleId,
            itemId: currentItemId ?? line.name,
            lineURL: line.url,
            hint: line.playerHint ?? "",
            recastAtPlay: ledgerRecastAtPlay
        )
        ledgerAttemptLineURL = line.url
        ledgerRecastAtPlay = false
        lastPlayerErrorURI = nil
        lastPlayerServerAddress = nil
        lastPlayerAddressChanges = 0
        lastBypassSignal = false
    }

    /// 梯子每走一级记一级（连续重复去重）。
    private func noteLedgerEngine(_ engine: PlayerEngine) {
        guard let id = ledgerAttemptId else { return }
        PlaybackLedger.shared.noteEngine(engine, attemptId: id)
    }

    /// 路由时记不匹配（hint 与 URL 形态不一致即记；一致的不记，免得账本被“无不匹配”淹没）。
    /// 终局时把 outcome 与嗅探结果补上去（见 finalizeLedgerAttempt）。
    private func noteRoutingMismatch(for line: PlayLine, engine: PlayerEngine) {
        let hint = (line.playerHint ?? "").lowercased()
        let lower = line.url.lowercased()
        let url = URL(string: line.url)
        let ext = url?.pathExtension.lowercased() ?? ""
        let urlForm: String
        if ext == "mpd" || lower.contains(".mpd") {
            urlForm = "DASH(.mpd)"
        } else if ext == "m3u8" || lower.contains(".m3u8") {
            urlForm = "HLS(.m3u8)"
        } else if ext == "mp4" || lower.contains(".mp4") {
            urlForm = "MP4"
        } else if PlaybackEngine.isEmbedURL(line.url, playerHint: line.playerHint) {
            urlForm = "嵌页"
        } else if ext.isEmpty {
            urlForm = "不透明 URL"
        } else {
            urlForm = ".\(ext)"
        }
        // 路由已认的 hint（含 Step 3a 的显式直链 hint）：不再记“未知 hint”。
        let knownHints = ["native", "hlsjs", "embed", "webview", "dash",
                          "mp4", "direct", "avplayer", "hls", "m3u8"]
        let mismatch: MismatchKind
        let evidence: String
        if hint.isEmpty {
            mismatch = .hintAbsent
            evidence = "无 hint，按 URL 形态 \(urlForm) 判"
        } else if !knownHints.contains(where: { hint.contains($0) }) {
            mismatch = .hintUnknown
            evidence = "未知 hint「\(line.playerHint ?? "")」，按 URL 形态 \(urlForm) 判"
        } else if (hint.contains("embed") || hint.contains("webview"))
                    && (urlForm == "HLS(.m3u8)" || urlForm == "MP4" || urlForm.hasPrefix("DASH")) {
            mismatch = .hintVsForm
            evidence = "hint 称嵌页，但 URL 形态是 \(urlForm)（内容优先，走媒体路线）"
        } else if hint.contains("hlsjs") && urlForm == "嵌页" {
            mismatch = .hintVsForm
            evidence = "hint 称 hlsjs，但 URL 形态是嵌页（走 WebView 解流）"
        } else if hint.contains("native") && urlForm == "嵌页" {
            mismatch = .hintVsForm
            evidence = "hint 称原生，但 URL 形态是嵌页（走 WebView 解流）"
        } else {
            return // hint 与形态一致：不记。
        }
        let record = RouteMismatch(
            at: Date(), moduleId: currentModuleId, itemId: currentItemId ?? line.name,
            hintDeclared: line.playerHint ?? "", urlForm: urlForm, sniff: "路由时未嗅探",
            evidenceUsed: evidence, decision: engine.displayName, mismatch: mismatch,
            ladderSteps: [engine.displayName], outcome: "待定"
        )
        PlaybackLedger.shared.recordMismatch(record)
        pendingMismatchId = record.id
    }

    /// 终局：合并拦截器/代理的账本快照，定 stage 与三路判定；不匹配记录收尾。
    /// 已终局的尝试再次终局是空操作（markPlaying 可能被多次触发）。
    private func finalizeLedgerAttempt(outcome: String, playedOK: Bool) {
        guard let id = ledgerAttemptId else { return }
        ledgerAttemptId = nil
        ledgerAttemptLineURL = nil
        // 合并本次的账本：拦截器 + 回环代理各自记的实际请求。
        var expected: [LedgerBookEntry] = []
        var actual: [LedgerBookEntry] = []
        if let loader = resourceLoader {
            for item in loader.requestBookSnapshot() {
                actual.append(LedgerBookEntry(
                    token: String(PlaybackLedger.templateHash(for: item.url).prefix(8)),
                    kind: BookKind(rawValue: item.kind) ?? .segment,
                    host: URL(string: item.url)?.host ?? "",
                    pathTemplateHash: PlaybackLedger.templateHash(for: item.url),
                    upstreamStatus: item.statusCode,
                    bytes: nil,
                    servedFromCache: false
                ))
            }
            for keyURL in loader.knownKeyURLStrings() {
                expected.append(LedgerBookEntry(
                    token: String(PlaybackLedger.templateHash(for: keyURL).prefix(8)),
                    kind: .key,
                    host: URL(string: keyURL)?.host ?? "",
                    pathTemplateHash: PlaybackLedger.templateHash(for: keyURL),
                    upstreamStatus: nil,
                    bytes: nil,
                    servedFromCache: false
                ))
            }
            if let current = currentURL?.absoluteString {
                expected.append(LedgerBookEntry(
                    token: String(PlaybackLedger.templateHash(for: current).prefix(8)),
                    kind: .playlist,
                    host: URL(string: current)?.host ?? "",
                    pathTemplateHash: PlaybackLedger.templateHash(for: current),
                    upstreamStatus: loader.preflightPlaylistStatusCode,
                    bytes: nil,
                    servedFromCache: false
                ))
            }
        }
        if let server = proxyServer {
            let (exp, act) = server.bookSnapshot()
            expected.append(contentsOf: exp)
            actual.append(contentsOf: act)
        }
        PlaybackLedger.shared.mergeBooks(expected: expected, actual: actual, attemptId: id)
        let gaps = proxyServer?.rewriteGapCount() ?? 0
        PlaybackLedger.shared.finalizeAttempt(
            id, outcome: outcome, playedOK: playedOK,
            errorURI: lastPlayerErrorURI, serverAddress: lastPlayerServerAddress,
            addressChanges: lastPlayerAddressChanges, rewriteGaps: gaps
        )
        // 不匹配记录收尾：路由时记的把 outcome、嗅探结果、完整梯子补上；
        // 终局判定是被绕过/上游拒绝/播放器拒收、路由时又没记过不匹配的，
        // 再补一条内容事实层面的不匹配（路由的假设被内容证伪了）。
        let sniff = sniffDescription()
        let attempt = PlaybackLedger.shared.attempts.first(where: { $0.id == id })
        let ladderSteps = attempt?.ladder.map { $0.displayName } ?? []
        if let mismatchId = pendingMismatchId {
            pendingMismatchId = nil
            PlaybackLedger.shared.updateMismatch(id: mismatchId, outcome: outcome, sniff: sniff, ladderSteps: ladderSteps, kind: nil)
        } else {
            let verdict = attempt?.verdict ?? .unknown
            let kind: MismatchKind?
            let evidence: String
            switch verdict {
            case .bypassed:
                kind = .hintVsContent
                evidence = "路由按 hint/形态选了 \(attempt?.ladder.first?.displayName ?? "")，内容事实：AVPlayer 直接取了原始 https 地址，拦截/代理未命中"
            case .rejectedUpstream:
                kind = .formVsContent
                evidence = "URL 形态称可播，内容事实：上游返回 4xx/5xx"
            case .avPlayerRejected:
                kind = .formVsContent
                evidence = "URL 形态称可播，内容事实：代理/拦截器拿到 2xx，播放器仍拒收"
            default:
                kind = nil
                evidence = ""
            }
            if let kind {
                PlaybackLedger.shared.recordMismatch(RouteMismatch(
                    at: Date(), moduleId: attempt?.moduleId ?? currentModuleId,
                    itemId: attempt?.itemId ?? "", hintDeclared: attempt?.hint ?? "",
                    urlForm: "", sniff: sniff, evidenceUsed: evidence,
                    decision: attempt?.ladder.first?.displayName ?? "",
                    mismatch: kind, ladderSteps: ladderSteps, outcome: outcome
                ))
            }
        }
    }

    /// 该线路实际走的引擎：有强制覆盖（回退/升级）用覆盖；否则先查路线记忆
    /// （同一模块+host+模板+hint 之前走通过的起手路线），没有才走路由表。
    private func engine(for line: PlayLine) -> PlayerEngine {
        // hev1 缓存：已探过 hev1 的线直接走软解（全部 routeLine 调用点生效，
        // 含失败恢复切线；缓存只存确定性结果，未探到/过期时不干预）。
        if PlaybackCapabilities.hasSoftwareDecoder,
           engineOverrides[line.url] == nil,
           let cached = HEV1Probe.cachedCodec(for: line.url, headers: interceptedHeaders(for: line)),
           cached == .hev1 {
            return .softDecoder
        }
        // round #37 第 3 项补丁：旧覆盖可能是在修法前记的 .hlsjs；带头/签名/Referer
        // 的线不能进 hls.js，覆盖也要按新规则重判（与下面路线记忆的守卫同一口径，
        // 其它覆盖照常用）。
        if let override = engineOverrides[line.url],
           override != .hlsjs || !PlaybackEngine.needsIntercept(line) {
            return override
        }
        // 路线记忆（内容事实 rung）：之前同一模块+host+模板+hint 走通的起手路线，
        // 直接用它起手，省掉重新判；7 天内有效、2 次一致失败才过期（见 PlaybackLedger）。
        if let cached = PlaybackLedger.shared.cachedRoute(
            moduleId: currentModuleId,
            host: URL(string: line.url)?.host ?? "",
            urlTemplateHash: PlaybackLedger.templateHash(for: line.url),
            hint: line.playerHint ?? "",
            networkClass: PlaybackLedger.networkClass
        ) {
            // round #37 第 3 项：旧记忆可能是在修法前记的 .hlsjs；带头/签名/Referer
            // 的线不能进 hls.js，直接按新规则重判，不等记忆过期（不手动清全表，
            // 只越过这一条；其它记忆照常用）。
            if cached != .hlsjs || !PlaybackEngine.needsIntercept(line) {
                return cached
            }
        }
        return PlaybackEngine.route(for: line)
    }

    /// 清掉一条线的回退状态（手动切线/点播时调）：覆盖、已试回退、过期标记全清，
    /// 重新按路由表定引擎，允许重试。
    private func clearFallbackState(for url: String) {
        engineOverrides.removeValue(forKey: url)
        triedEngineFallbacks = triedEngineFallbacks.filter { !$0.hasPrefix(url + "|") }
        expiredTokenURLs.remove(url)
    }

    /// 后台预热 hev1 探针：线路表里直链 MP4 线的编解码先在后台探好进缓存，
    /// 失败恢复切线（markFailed → 下一条备线）时 engine(for:) 同步查缓存即走软解，
    /// 不用等探针。只填缓存，不改 engineOverrides、不挡起播；头用播放同款。
    private func warmHEV1Cache(for lines: [PlayLine]) {
        guard PlaybackCapabilities.hasSoftwareDecoder else { return }
        let targets: [(String, [String: String])] = lines.compactMap { line in
            guard let url = URL(string: line.url),
                  url.scheme == "http" || url.scheme == "https" else { return nil }
            let ext = url.pathExtension.lowercased()
            let lower = line.url.lowercased()
            guard ext == "mp4" || lower.contains(".mp4") else { return nil }
            return (line.url, interceptedHeaders(for: line))
        }
        guard !targets.isEmpty else { return }
        Task.detached(priority: .background) {
            await withTaskGroup(of: Void.self) { group in
                for (urlString, headers) in targets {
                    group.addTask {
                        _ = await HEV1Probe.codec(for: urlString, headers: headers)
                    }
                }
            }
        }
    }

    /// hev1 探针：AVPlayer 方向的直链 MP4 在路由前先探编解码；确认 hev1 且有软解时
    /// 置 engineOverrides，routeLine 经 engine(for:) 自动走软解（全部调用点生效，
    /// 不用改 routeLine 本身）。探针带 generation 守卫与超时（fail open）；
    /// 任何失败（超时/网络错/解析不出）都不改路由。只探 AVPlayer 方向的直链 MP4，
    /// 不探已走软解/HLS/DASH 的线，不探已有覆盖的线。
    private func probeHEV1IfNeeded(for line: PlayLine, generation: UUID) async {
        guard PlaybackCapabilities.hasSoftwareDecoder else { return }
        let normal = engine(for: line)
        guard normal == .native || normal == .nativeIntercepted else { return }
        guard let url = URL(string: line.url),
              url.scheme == "http" || url.scheme == "https" else { return }
        let ext = url.pathExtension.lowercased()
        let lower = line.url.lowercased()
        guard ext == "mp4" || lower.contains(".mp4") else { return }
        // 已有覆盖（回退/升级记的）不盖——探针只补“还没定”的线。
        guard engineOverrides[line.url] == nil else { return }
        let codec = await HEV1Probe.codec(for: line.url, headers: interceptedHeaders(for: line))
        // generation 守卫：探针回来时已切别的片/线，丢弃，不改覆盖。
        guard playGeneration == generation else { return }
        guard codec == .hev1 else { return }
        engineOverrides[line.url] = .softDecoder
    }

    /// 该 URL 是否已试过某引擎的回退（防循环）。
    private func hasTriedFallback(url: String, engine: PlayerEngine) -> Bool {
        triedEngineFallbacks.contains("\(url)|\(engine)")
    }

    /// 记下该 URL 已试过某引擎的回退。
    private func markFallbackTried(url: String, engine: PlayerEngine) {
        triedEngineFallbacks.insert("\(url)|\(engine)")
    }

    /// 拦截器用的子请求头：Referer（线路 referer，缺失时用当前帖页）+ iPhone UA，
    /// 模块自定义头后合并（模块的为准）；Cookie 也放进头里一份，供 HLS.js 回退复用，
    /// 拦截器自己另从 line.cookie 取（见 makeResourceLoader）。
    /// 全部合并走大小写不敏感的 NetConstants.mergeHeaders，避免 "user-agent" 与
    /// "User-Agent" 两个键同时存在时被字典遍历顺序随机覆盖。
    private func interceptedHeaders(for line: PlayLine) -> [String: String] {
        var base: [String: String] = ["User-Agent": PlaybackEngine.iPhoneUserAgent]
        if let referer = line.referer, !referer.isEmpty {
            base["Referer"] = referer
        } else if let referer = currentItemLink, !referer.isEmpty {
            base["Referer"] = referer
        }
        if let cookie = line.cookie, !cookie.isEmpty {
            base["Cookie"] = cookie
        }
        return NetConstants.mergeHeaders(base: base, overrides: line.headers ?? [:])
    }

    /// 给一条拦截线路建 HLSResourceLoader：头用 interceptedHeaders，Cookie 单独传；
    /// 密钥 403 重铸回调挂到 handleKeyAuthFailure。
    /// item 7③：按 host 分流——2026-11-29 门控已过（pornjav / thaiporntv / roshy
    /// 真机验证通过），白名单已删，全部 scope 自动按 host 分类走分流。
    /// needsProxyHeaders：这条线要不要凭据头；hasOneTimeToken：播单 URL
    /// 是不是一次性签名；forcedProxyHosts：本次会话棘轮快照。
    private func makeResourceLoader(for line: PlayLine) -> HLSResourceLoader {
        let scope = currentModuleId
        let loader = HLSResourceLoader(
            headers: interceptedHeaders(for: line),
            cookie: line.cookie,
            splitEnabled: true,
            needsProxyHeaders: PlaybackEngine.needsIntercept(line),
            hasOneTimeToken: PlaybackEngine.isSignedURL(line.url),
            forcedProxyHosts: proxyForcedHosts,
            cookieScope: scope.isEmpty ? nil : scope,
            playlistCache: playlistCache,
            // item 5 B-tier：分片代理的 403 刷新回调（与主代理同一 handler）。
            refreshHandler: { [weak self] url, sequence in
                guard let self else { return nil }
                return await self.proxyRefreshHandler(staleURL: url, mediaSequence: sequence)
            }
        )
        // PlaybackEngine 本身是 @MainActor，handleKeyAuthFailure() 也是
        // MainActor 隔离：直接 await 就会跳回主线程，不需要 MainActor.run
        // 包一层（且本工具链的 MainActor.run 只有同步 body 的重载，
        // 传 async 闭包编不过，见 GitHub Actions 首次运行报错）。
        loader.onKeyAuthFailed = { [weak self] in
            await self?.handleKeyAuthFailure() ?? false
        }
        return loader
    }

    /// 密钥 403/401 且拦截器重拉播单后仍失败时调：用当前集的 epLink 重新现铸一次，
    /// 铸出新线就切过去（返回 true），没 epLink/没 host/已重铸过/铸不出就返回 false，
    /// 由拦截器按失败收尾、markFailed 走正常切线。
    private func handleKeyAuthFailure() async -> Bool {
        guard let link = currentRecastLink, let host = currentHost else { return false }
        guard let current = currentURL?.absoluteString,
              !recastAttemptedURLs.contains(current) else { return false }
        recastAttemptedURLs.insert(current)
        let generation = playGeneration
        guard let recast = try? await host.loadResource(link: link, title: currentRecastTitle ?? ""),
              let first = recast.first else { return false }
        guard playGeneration == generation else { return false }
        // 恢复后校验（P1-7）：重铸等待期间用户可能已切线/停播，currentURL
        // 不再是触发重铸的那条线时不接手，不把旧集的线路由进新集。
        guard currentURL?.absoluteString == current else { return false }
        if !lines.contains(where: { $0.url == first.url }) {
            lines.insert(first, at: 0)
        }
        failedURLs.remove(first.url)
        // 账本：这条线是播放时刻现铸的（密钥 403 后的重铸），stage 至少到 mint。
        ledgerRecastAtPlay = true
        // hev1 探针：重铸出的新线（新 URL）先探编解码再路由。
        await probeHEV1IfNeeded(for: first, generation: generation)
        guard playGeneration == generation else { return false }
        routeLine(first)
        return true
    }

    /// item 5 B-tier：代理层 403 刷新回调——上游 URL 旧了，重新现铸一次，
    /// 返回与请求分片同一 media-sequence 的新上游 URL（播单映射时
    /// mediaSequence 为 nil，返回新播单 URL）。20 秒竞速（与 A 档重铸同款）；
    /// 代际变了（已切线/停播）或铸不出时返回 nil，代理层按原 403 走，
    /// AVPlayer 403 后 markFailed 的 A 档重铸再试一次（两层各一次，不循环）。
    /// 播单拉取带新线的头（Referer 等）与模块 Cookie scope，与拦截器同款。
    func proxyRefreshHandler(staleURL: URL, mediaSequence: Int?) async -> URL? {
        guard let link = currentRecastLink, let host = currentHost else { return nil }
        guard let current = currentURL?.absoluteString, !current.isEmpty else { return nil }
        let generation = playGeneration
        let title = currentRecastTitle ?? ""
        let recast = await withTaskGroup(of: [PlayLine].self) { group in
            group.addTask { (try? await host.loadResource(link: link, title: title)) ?? [] }
            group.addTask {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                return [PlayLine]()
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
        guard playGeneration == generation,
              currentURL?.absoluteString == current else { return nil }
        guard let first = recast.first, !first.url.isEmpty,
              let freshLineURL = URL(string: first.url) else { return nil }
        // 播单映射：新线本身就是新播单 URL。
        guard let sequence = mediaSequence else { return freshLineURL }
        // 分片映射：拉新播单文本，按 media-sequence 对齐取分片。
        var request = URLRequest(url: freshLineURL)
        request.httpMethod = "GET"
        request.assumesHTTP3Capable = false
        request.timeoutInterval = 12
        let sentHeaders = interceptedHeaders(for: first)
        for (key, value) in sentHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await DiagnosticHTTPClient.shared.data(
            for: request, source: "proxy-refresh",
            preservedHeaders: sentHeaders, timeout: 12, tier: .playlist,
            cookieScope: currentModuleId.isEmpty ? nil : currentModuleId
        ), let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("#EXTM3U") else { return nil }
        return LoopbackProxyServer.segmentURL(forMediaSequence: sequence, inPlaylist: text, baseURL: http.url ?? freshLineURL)
    }

    /// 播中非密钥重铸（round #37 第 5 项 A 档；seek-404 修复轮扩到播中
    /// 404/410）：播单/分片层在播放中途 403/401/404/410 时，用当前集的
    /// epLink（currentRecastLink，缺失时退回当前帖页
    /// currentItemLink）重新现铸一次，铸出新线就切过去并靠 load() 的 resumeAt
    /// 续播到失败前位置（CustomPlayerController.load 会把 .failed item 的冻结
    /// 位置当续播点，handleItemStatus 再夹进 seekableTimeRanges 才 seek）。
    /// 铸不出/超时/用户已切线时，把失败 URL 从 failedURLs 摘掉、重调 markFailed
    /// 走正常切线梯子（once 集合已记下该 URL，重调时重铸分支会跳过，不循环）。
    /// 只认可重铸的 token：有 link 可重调 loadResource 才重铸（模块每次现铸新
    /// 地址，即“现取现铸”）；没 link 的单发 URL 没法重铸，直接走梯子。
    /// 一次性 token 的线不会走到这里——那类线在 keyFetch 层失败时已由 markFailed
    /// 的过期分支记进 expiredTokenURLs 并切线，且本函数调用前也先查 expiredTokenURLs。
    /// resumeSeconds（C-P1c）：失败时刻的续播候选点（markFailed 从调用方收来）；
    /// 只有铸出新线时才置进 pendingRecastResumeSeconds（连同新线 URL 一起记，
    /// load() 只在加载这条重铸线时才消费）——铸不出时不置，梯子线从 0:00 起。
    private func attemptNonKeyRecast(
        failedURL: String, link: String, host: WidgetHost,
        generation: UUID, reason: String,
        stage: PlaybackFailureStage?, statusCode: Int?,
        resumeSeconds: Double?
    ) async {
        let title = currentRecastTitle ?? ""
        // 重铸独立 deadline（约 20s，与备线同一套竞速写法）：JS 承诺窗口约 30s
        // 才截断，超时按空线走，复用下面的失败收尾。
        let recast = await withTaskGroup(of: [PlayLine].self) { group in
            group.addTask { (try? await host.loadResource(link: link, title: title)) ?? [] }
            group.addTask {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                return [PlayLine]()
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
        // 恢复后校验（与 handleKeyAuthFailure 同款）：重铸等待期间用户可能已切线/
        // 停播/切集，generation 变了或 currentURL 不再是触发重铸的那条线时不接手。
        guard playGeneration == generation,
              currentURL?.absoluteString == failedURL else { return }
        guard let first = recast.first, !first.url.isEmpty else {
            // 铸不出/超时/空线：摘掉失败标记，重调 markFailed 走正常切线梯子。
            // 失败 URL 仍在 recastAttemptedURLs 里，重调时重铸分支跳过，不循环。
            failedURLs.remove(failedURL)
            // P2-3.2：把失败 URL 传进去（就是当前线 URL，过顶部“旧回调”
            // 护栏；P 通道探针拿它做 errorLog URI 之后的后备）。
            markFailed(reason, stage: stage, httpStatusCode: statusCode, failedURL: URL(string: failedURL))
            return
        }
        if !lines.contains(where: { $0.url == first.url }) {
            lines.insert(first, at: 0)
        }
        failedURLs.remove(first.url)
        // 账本：这条线是播放时刻现铸的（播中非密钥 403 后的重铸），stage 至少到 mint。
        ledgerRecastAtPlay = true
        // C-P1c：重铸成功才置续播点（秒数 + 重铸线 URL 一起记）——失败路径
        // 不置，梯子线从 0:00 起；控制器只在加载这条重铸线时才消费。
        if let seconds = resumeSeconds {
            pendingRecastResumeSeconds = seconds
            pendingRecastLineURL = first.url
        }
        // hev1 探针：重铸出的新线（新 URL）先探编解码再路由。
        await probeHEV1IfNeeded(for: first, generation: generation)
        guard playGeneration == generation,
              currentURL?.absoluteString == failedURL else { return }
        routeLine(first)
    }

    /// 换当前线路：URL + 该线路要带的请求头一起换，状态回 .loading。
    /// URL 非法返回 false，调用方据此报“没有可用的播放线路”。
    /// 切到直链时，取消正在跑的解流、清掉 WebView（旧的解流结果不能再写回）。
    /// currentEngine == .nativeIntercepted 时建拦截器并挂到 resourceLoader：
    /// currentURL 保持 https 原地址（线路身份、失败去重、画质匹配都按它认），
    /// scheme 改写只发生在 CustomPlayerView 建 asset 那一步。
    /// currentEngine == .proxy 时起回环代理（异步监听）：currentURL 同样保持
    /// https 原地址，播放用的回环地址另存 proxyURL，playerURL 供播放器视图读；
    /// 监听就绪前 playerURL 还是原地址，但控制器对 .proxy 只认回环地址
    ///（见 CustomPlayerController.load），就绪前不建 asset、不裸播原地址；
    /// proxyURL 一到，视图随之重建 item 走回环。
    /// 发布顺序：先建好拦截器/起好代理、再设 currentURL/currentHeaders、最后设 currentEngine——
    /// 控制器的引擎监听触发 load() 时拦截器已经在位，不会先建出裸 asset。
    @discardableResult
    private func setCurrent(_ line: PlayLine, engine: PlayerEngine? = nil) -> Bool {
        guard let url = URL(string: line.url) else { return false }
        // seek-404 修复轮：换线/换引擎清代理失败账，上一条线的失败码
        // 不串到这一条线（markFailed 已在换线前读完它该读的）。
        proxyFailureLedger.clear()
        let resolvedEngine = engine ?? self.engine(for: line)
        embedTask?.cancel()
        embedTask = nil
        embedExtractor?.cancel()
        embedExtractor = nil
        webViewURL = nil
        isResolvingEmbed = false
        if resolvedEngine == .nativeIntercepted {
            resourceLoader = makeResourceLoader(for: line)
            releaseProxy()
            // MP4 修复 H2：预热首帧预取——在建 item 前就让 loader 去取头/
            // moov/首关键帧，与线路解析衔接；失败静默，不阻塞起播。
            resourceLoader?.warm(url: url)
        } else if resolvedEngine == .proxy {
            resourceLoader = nil
            startProxy(for: line)
        } else {
            resourceLoader = nil
            releaseProxy()
        }
        currentURL = url
        if resolvedEngine == .nativeIntercepted || resolvedEngine == .proxy {
            // 拦截/代理线路：Referer/UA/模块头/Cookie 全给拦截器或代理（子请求用），
            // currentHeaders 同步一份，供 HLS.js 回退的播放器复用；
            // 代理时 CustomPlayerView 不把 currentHeaders 挂到回环 asset 上
            //（回环地址不需要头，头由代理统一带——见 CustomPlayerController.load）。
            currentHeaders = interceptedHeaders(for: line)
        } else if let referer = line.referer, !referer.isEmpty {
            // 解流得到的直链带了 Referer（嵌入页）：AVPlayer 取流时带上，CDN 要这个。
            // 没带 Referer 的线走原有逻辑（一字不动）。
            currentHeaders = ["Referer": referer, "User-Agent": PlaybackEngine.iPhoneUserAgent]
        } else {
            currentHeaders = PlaybackEngine.headers(forLineURL: line.url, referer: currentItemLink)
        }
        currentEngine = resolvedEngine
        status = .loading
        // MP4 修复 H6：新线起播，阶段与进度归零。
        loadingStage = .resolving
        loadingProgressBytes = 0
        loadingProgressTotalBytes = nil
        // F12：本线起播时刻——看门狗上限从这里起算。
        lineStartupAt = Date()
        failureReason = nil
        // 播放配置版本号最后 +1：上面全部属性已提交，控制器读到的一定是完整配置。
        // setCurrent 全程同步（PlayerViewModel 是 @MainActor），+1 时不会被别的
        // MainActor 操作插队（MainActor 串行化，不是 CPU 级原子操作）。
        playbackRevision &+= 1
        return true
    }

    /// 播一条线：先调路由表定引擎，再分流。
    /// .native/.nativeIntercepted/.proxy → setCurrent（AVPlayer，拦截器线挂 delegate，
    /// 代理线起回环监听）；.webView → 现有 playEmbedLine；
    /// .hlsjs/.dash/.softDecoder → 只设 currentURL/currentHeaders/currentEngine/status=.loading，
    ///   不建 AVPlayer（视图层按 currentEngine 显示对应播放器，D 路负责）。
    /// 账本：进新线开一条尝试（同线换引擎重进不另开），梯子每走一级记一级，
    /// 路由时把 hint 与形态的不一致记下来（终局时补 outcome 与嗅探结果）。
    /// 返回 true 表示这条线已被接手（直链已设、嵌入流程已启动，或已交给对应播放器视图）。
    @discardableResult
    private func routeLine(_ line: PlayLine) -> Bool {
        // 新线接手：之前暂缓的失败原因先留着——只有新线真正接手（返回 true）
        // 才作废；接手失败时原因要留给调用方报出来（见下面 native 分支）。
        let savedDeferredReason = deferredFailureReason
        deferredFailureReason = nil
        var engine = self.engine(for: line)
        // P 通道（CF 墙 v3）：这个 host 学到的模式是 browser_required / degraded——
        // 原生已知过不去，别再走原生解流/拦截器烧时间；整段直接进页内 WebView 播
        //（嵌页直进；直链 .m3u8/.mp4 也由 WKWebView 原生播，终局回退）。
        // 只在路由时查一次模式（同步读 UserDefaults）；模式按 host + 首段路径学，
        // 嵌页 host 与媒体 host 不同时各自按自己的模式走。
        // 覆盖只限 .nativeIntercepted 和嵌页线：.native/.hlsjs/.dash/.softDecoder
        // 不盖——WKWebView 播不了 mkv/flv，直链原生也可能通（播单走 B 通道取）；
        // 直链线原生失败了再由 markFailed 的 P 通道兜底回 WebView。
        let pLane = CFSessionCoordinator.shared.shouldPreferWebViewPlayback(urlString: line.url)
        if pLane, engine == .nativeIntercepted || PlaybackEngine.isEmbedURL(line.url, playerHint: line.playerHint) {
            engine = .webView
        }
        // 首选引擎即记为已试：回退只去没试过的引擎，不 ping-pong
        //（hlsjs → 拦截器是一步，拦截器失败不再回 hls.js——hls.js 首选时已试过）。
        markFallbackTried(url: line.url, engine: engine)
        // 账本：进新线开一条尝试（同线换引擎重进只记梯子）；路由时记 hint 与形态的不一致。
        // 换线时先把上一条线的尝试终局（切线），不留没终局的孤儿账本。
        if ledgerAttemptLineURL != line.url {
            finalizeLedgerAttempt(outcome: "切线", playedOK: false)
            beginLedgerAttempt(for: line)
            noteRoutingMismatch(for: line, engine: engine)
        }
        noteLedgerEngine(engine)
        switch engine {
        case .native, .nativeIntercepted, .proxy:
            let ok = setCurrent(line, engine: engine)
            if !ok { deferredFailureReason = savedDeferredReason }
            return ok
        case .webView:
            currentEngine = engine
            playEmbedLine(line, skipExtraction: pLane)
            return true
        case .hlsjs, .dash, .softDecoder:
            embedTask?.cancel()
            embedTask = nil
            embedExtractor?.cancel()
            embedExtractor = nil
            webViewURL = nil
            isResolvingEmbed = false
            resourceLoader = nil
            releaseProxy()
            guard let url = URL(string: line.url) else {
                failureReason = "这条线路的地址不对，播不了"
                status = .failed("这条线路的地址不对，播不了")
                terminalFailureRevision &+= 1
                finalizeLedgerAttempt(outcome: "线路地址不对", playedOK: false)
                return false
            }
            // DASH 能力缺失 fast-fail：设备不支持 dash.js 且无软解时，
            // 直接报明确错误并切下一条线，不进 DASHPlayerView 空转
            // （不靠 JS 报错兜底当第一道防线；能力探测中途变化时，
            // B 路 DASHPlayerView 的 JS 报错 → markFailed 切线仍是第二道网）。
            if engine == .dash, !PlaybackCapabilities.hasDASH, !PlaybackCapabilities.hasSoftwareDecoder {
                failedURLs.insert(line.url)
                if let next = lines.first(where: { !failedURLs.contains($0.url) }) {
                    routeLine(next)
                    return true
                }
                failureReason = "这条线路是 DASH 格式，当前设备不支持 dash.js 播放"
                status = .failed(failureReason!)
                finalizeLedgerAttempt(outcome: "DASH 不支持", playedOK: false)
                return true
            }
            currentURL = url
            currentHeaders = interceptedHeaders(for: line)
            currentEngine = engine
            status = .loading
            failureReason = nil
            return true
        }
    }

    /// 嵌入页播放：墙后家族（playmogo/dood 系）直接进页内 WebViewPlayer，不解流；
    /// 其余嵌页先混合解流（15 秒），解出直链→AVPlayer；解不出→页内 WebView 播放器。
    /// 解流期间状态 .loading，DetailView 显示“正在解析嵌入播放…”。
    /// - Parameter skipExtraction: P 通道（CF 墙 v3）时为 true：这个 host 的原生
    ///   已知不通，解流只会烧 15 秒，直接进页内 WebViewPlayer（直链 .m3u8/.mp4
    ///   也由 WKWebView 原生播，终局回退）。
    private func playEmbedLine(_ line: PlayLine, skipExtraction: Bool = false) {
        guard let embedURL = URL(string: line.url) else {
            failureReason = "这条线路的地址不对，播不了"
            status = .failed("这条线路的地址不对，播不了")
            return
        }
        // 取消上一路解流（换线时旧的不能再写回）
        embedTask?.cancel()
        embedTask = nil
        embedExtractor?.cancel()
        embedExtractor = nil
        webViewURL = nil
        currentEmbedReferer = line.referer
        currentURL = nil
        currentHeaders = nil
        // .nativeIntercepted → .webView 兜底后，整段嵌页播放期不再强持旧拦截器。
        resourceLoader = nil
        releaseProxy()
        failureReason = nil
        // Fix B wall-first：嵌页 host 属于 playmogo/dood 等墙后家族时，URLSession
        // 解流注定过不了 CF 挑战（探针：playmogo 403 + Cf-Mitigated: challenge），
        // 跳过解流、直接进页内 WebViewPlayer（0 等待，不耗 2 秒 blob 收尾）。
        // P 通道（CF 墙 v3）：skipExtraction 时同样跳过解流——这个 host 的原生
        // 已知不通，解流只会烧 15 秒，直接进页内 WebViewPlayer。
        if skipExtraction || isWalledEmbedHost(embedURL.host) {
            isResolvingEmbed = false
            webViewURL = embedURL
            status = .playing
            return
        }
        isResolvingEmbed = true
        status = .loading
        let extractor = EmbedStreamExtractor(embedURL: embedURL)
        embedExtractor = extractor
        embedTask = Task { [weak self] in
            guard let self else { return }
            let stream = await extractor.extract()
            // 解流期间换了别的线/停播了，这路结果丢弃
            guard self.embedExtractor === extractor else { return }
            self.embedExtractor = nil
            self.embedTask = nil
            self.isResolvingEmbed = false
            if let stream {
                // 解出直链：Referer=嵌入页，交给路由表（再定一次引擎；
                // 解出的 HLS 可能带签名/要拦截，不直接走 setCurrent 绕过路由）。
                // 线路表里把这条嵌入线换成解出的直链（切线/失败重试能认出它）。
                let directLine = PlayLine(
                    name: line.name,
                    url: stream.url.absoluteString,
                    description: line.description,
                    playerHint: line.playerHint,
                    referer: stream.referer.absoluteString
                )
                if let idx = self.lines.firstIndex(where: { $0.url == line.url }) {
                    self.lines[idx] = directLine
                } else if !self.lines.contains(where: { $0.url == directLine.url }) {
                    self.lines.append(directLine)
                }
                _ = self.routeLine(directLine)
            } else {
                // 解不出：fallback 到页内 WebView 播放器，不报错（用户看到的是嵌入页在加载/过挑战）。
                self.webViewURL = embedURL
                self.status = .playing
            }
        }
    }

    /// 关闭嵌入播放器（WebView 里的 X）：停掉解流/清掉 WebView，
    /// 这条嵌入线记一次失败（不再自动重试），状态回 idle，等用户另点线路。
    func closeWebView() {
        // 账本终局（P1-7）：routeLine 开的尝试在这里关掉，不留孤儿账本；
        // finalize 已终局时是空操作，且要在清 resourceLoader/代理之前调
        //（终局要合并它们的账本快照；stop()/play() 也是先终局再清）。
        finalizeLedgerAttempt(outcome: "关闭嵌入播放", playedOK: false)
        backupTask?.cancel()
        backupTask = nil
        isBackupLoading = false
        deferredFailureReason = nil
        recastTask?.cancel()
        recastTask = nil
        embedTask?.cancel()
        embedTask = nil
        embedExtractor?.cancel()
        embedExtractor = nil
        if let embedURL = webViewURL?.absoluteString {
            failedURLs.insert(embedURL)
        }
        webViewURL = nil
        isResolvingEmbed = false
        resourceLoader = nil
        releaseProxy()
        currentEngine = .native
        status = .idle
        failureReason = nil
    }

    /// 点封面即播：快路径立刻设 currentURL，后台拿备线。
    /// 首选线（进模块时竞速定，本次有效）：
    /// - 首选 nmcorp：先解线，挑 nmcorp 线先播（memojav 在竞速里输了，不先拼它）；
    ///   没 nmcorp 线才退回快路径，已解出的线留作备线，不再跑一次 loadResource。
    /// - 首选 memojav / 无胜负 / 没竞速：现有逻辑（快路径先上，后台拿备线）。
    func play(item: VideoItem, host: WidgetHost) async {
        // 上一场的账本尝试若还开着（同一 ViewModel 重播），先按停播终局。
        finalizeLedgerAttempt(outcome: "停播", playedOK: false)
        backupTask?.cancel()
        backupTask = nil
        recastTask?.cancel()
        recastTask = nil
        let generation = UUID()
        playGeneration = generation
        failedURLs = []
        engineOverrides = [:]
        triedEngineFallbacks = []
        expiredTokenURLs = []
        recastAttemptedURLs = []
        startupRecastCountByLink = [:]
        // item 7④：播单原文缓存随新片清掉（新片的线是新现铸的地址、旧 token
        // 已失效）；proxyForcedHosts 不清——棘轮是会话级的，同一会话内
        // 判死过的 host 换片也不再直连试错。
        playlistCache.clear()
        currentRecastLink = nil
        currentRecastTitle = nil
        currentHost = host
        lines = []
        failureReason = nil
        isBackupLoading = false
        deferredFailureReason = nil
        currentHeaders = nil
        currentEngine = .native
        resourceLoader = nil
        releaseProxy()
        currentItemLink = item.link
        currentItemId = item.id
        status = .loading
        // 同一 ViewModel 重播时，旧的解流/WebView 不能残留
        embedTask?.cancel()
        embedTask = nil
        embedExtractor?.cancel()
        embedExtractor = nil
        webViewURL = nil
        isResolvingEmbed = false

        if host.preferredLine == .nmcorp {
            let resolved = (try? await host.loadResource(link: item.link, title: item.title)) ?? []
            guard playGeneration == generation else { return } // 已播别的片，丢弃
            lines = resolved
            if let nmcorpLine = resolved.first(where: { PlaybackEngine.preferredLineKind(of: $0) == .nmcorp }) {
                routeLine(nmcorpLine)
                return
            }
            // 没 nmcorp 线：退回快路径（memojav 直拼），已解出的线留作备线
            if let fastURL = PlaybackEngine.fastPathURL(for: item) {
                let fastLine = PlayLine(name: "快速线", url: fastURL.absoluteString, description: "番号直拼，秒播")
                if !lines.contains(where: { $0.url == fastLine.url }) {
                    lines.insert(fastLine, at: 0)
                }
                if routeLine(fastLine) { return }
            }
            if let first = resolved.first {
                // hev1 探针：先探编解码再路由（确认 hev1 切软解）。
                await probeHEV1IfNeeded(for: first, generation: generation)
                guard playGeneration == generation else { return }
                if routeLine(first) { return }
            }
            status = .failed("没有可用的播放线路")
            failureReason = "这个视频没有可用的播放线路"
            return
        }

        // 快路径：标题抠番号，直拼播单，立刻交给播放器
        if let fastURL = PlaybackEngine.fastPathURL(for: item) {
            let fastLine = PlayLine(name: "快速线", url: fastURL.absoluteString, description: "番号直拼，秒播")
            lines = [fastLine]
            routeLine(fastLine)
        } else {
            currentURL = nil
        }

        // 后台拿备线（模块的 loadResource），不挡快路径起播。
        // （P1-7：不用 Task.detached 强捕 self——未跟踪的 detached 任务
        // 会强持有 ViewModel 直到 loadResource 返回；改成继承 MainActor 的
        // Task + [weak self]，代际仍由 playGeneration 拦，旧任务回来丢弃。
        // R3：任务存进 backupTask，只捕获 host/item/generation，await 之后
        // 才取 self；stop()/closeWebView() 取消它，关页后备线回来不再自动起播。）
        isBackupLoading = true
        // 先取消上一轮的备线任务（再建新任务前清掉旧引用，防两个任务并跑；
        // 今天 play() 入口已先取消+置 nil，这里是防未来入口漏清）。
        backupTask?.cancel()
        backupTask = Task { [weak self] in
            // 备线加载独立 deadline（约 20s）：JS 承诺窗口约 30s 才截断，超时按空
            // 备线走，复用下面同一套收尾（暂缓的失败照常补报）。
            let backup = await withTaskGroup(of: [PlayLine].self) { group in
                group.addTask { (try? await host.loadResource(link: item.link, title: item.title)) ?? [] }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    return [PlayLine]()
                }
                let first = await group.next() ?? []
                group.cancelAll()
                return first
            }
            guard !Task.isCancelled else {
                // 被取消时自己清旗标（今天四个取消点都同步清过，这是防未来漏清）；
                // 只在代际没变时清，绝不碰新一轮的旗标。
                guard let self else { return }
                await MainActor.run {
                    if self.playGeneration == generation {
                        self.isBackupLoading = false
                        self.deferredFailureReason = nil
                    }
                }
                return
            }
            guard let self else { return }
            // MainActor Task（不用 MainActor.run：本工具链的 MainActor.run 只有同步
            // body 的重载，传 async 闭包编不过；Task { @MainActor } 可以 await 探针）。
            await Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.playGeneration == generation else { return } // 已播别的片，丢弃
                var merged = self.lines
                for line in backup where !line.url.isEmpty && !merged.contains(where: { $0.url == line.url }) {
                    merged.append(line)
                }
                self.lines = merged
                // hev1 预热：备线里直链 MP4 的编解码先在后台探好进缓存，
                // 失败恢复切线时 engine(for:) 同步查缓存即走软解，不用等探针。
                self.warmHEV1Cache(for: merged)
                // 备线到了：备线加载结束（markFailed 的暂缓判断从此不再等）。
                self.isBackupLoading = false
                // 按需发现（run #20）：后台解出的线若能认出种类，先暂定为首选线
                //（竞速被推迟到首屏之后时，首点不因此慢；种子竞速跑完再覆盖它）。
                host.noteTappedVideoDiscovery(lines: merged)
                // 没快路径时，直接上第一条备线（先探 hev1，确认才切软解）。
                if self.currentURL == nil {
                    if let first = merged.first {
                        await self.probeHEV1IfNeeded(for: first, generation: generation)
                        guard self.playGeneration == generation else { return }
                        self.routeLine(first)
                    }
                    // 嵌入线已接手（正在解流，isResolvingEmbed=true，或墙后分支已把 URL
                    // 交给 WebView、webViewURL != nil）：别报失败，等解流/嵌页结果。
                    // 旧逻辑只查 isResolvingEmbed：墙后分支同步把 isResolvingEmbed=false、
                    // webViewURL=embedURL、status=.playing 写好了，走到这里 currentURL
                    // 仍是 nil、isResolvingEmbed 是 false，status 会被这句盖成 .failed，
                    // 用户看到“没有可用的播放线路”，而 WebView 里其实已经在播了。
                    if self.currentURL == nil && !self.isResolvingEmbed && self.webViewURL == nil {
                        self.status = .failed("没有可用的播放线路")
                        self.failureReason = "这个视频没有可用的播放线路"
                    }
                    return
                }
                // 快路径已经失败过了、备线刚到：有没试过的备线就立刻续上。
                // 状态可能是 .failed，也可能是备线未到时暂缓的 .loading——
                // 只要当前线已在 failedURLs 里，就说明它失败过，该续上备线；
                // 当前线没失败过（如快路径已在播）绝不换线。
                // 注意：PlayerStatus.failed 带关联值，不能裸比较（== .failed 编不过），
                // 用 if case 模式匹配（pre-push 清单第 1 条，run #30 教训）。
                let statusFailed: Bool = {
                    if case .failed = self.status { return true }
                    return false
                }()
                let currentFailed = self.currentURL.map { self.failedURLs.contains($0.absoluteString) } ?? false
                if (statusFailed || currentFailed),
                   let next = merged.first(where: { !self.failedURLs.contains($0.url) }) {
                    // 暂缓原因先留着：routeLine 接手成功才作废；接手失败时必须报一个
                    // 终局失败，绝不能静默卡 .loading（playLine 已是这套写法，
                    // 见 1656-1659 行）。重铸路径（markFailed 403/401 重铸）会把
                    // 当前 URL 记进 failedURLs、status 置 .loading，却不设暂缓原因——
                    // 那时 savedReason 为 nil，没有下面的兜底就会永久卡 loading。
                    // 进块时 status 可能已是 .failed（上一个线失败过，见上面
                    // 注释）：那时 .failed 臂不能证明是 routeLine 新报的——
                    // 只有失败原因真的变了，才是 routeLine 刚报的；否则走
                    // 下面的兜底链（暂缓原因优先于陈旧的旧失败原因）。
                    // 只有终局失败版本号变了，才是 routeLine 刚报的；字符串
                    // 比对不够（新报原因与旧原因文本完全相同时会误判为陈旧）。
                    let previousFailureRevision = self.terminalFailureRevision
                    let savedReason = self.deferredFailureReason
                    // hev1 探针：先探编解码再路由（确认 hev1 切软解）。
                    await self.probeHEV1IfNeeded(for: next, generation: generation)
                    guard self.playGeneration == generation else { return }
                    if self.routeLine(next) {
                        self.deferredFailureReason = nil
                    } else if case .failed = self.status,
                              self.terminalFailureRevision != previousFailureRevision {
                        // routeLine 刚自行报了终局失败（hlsjs/dash 分支的地址非法）：
                        // 保留它报的具体原因，不用暂缓的旧原因覆盖；暂缓原因作废。
                        self.deferredFailureReason = nil
                    } else {
                        // routeLine 接手失败且未报终局：按 savedReason → 暂缓原因 →
                        // 已有 failureReason → 通用文案的顺序报终局失败。
                        // failureReason 兜底是防更早的路径已设原因但没设状态。
                        let reason = savedReason
                            ?? self.deferredFailureReason
                            ?? self.failureReason
                            ?? "无法启动备用播放线路"
                        self.deferredFailureReason = nil
                        self.failureReason = reason
                        self.status = .failed(reason)
                    }
                } else if let deferred = self.deferredFailureReason {
                    // 备线回来了也没有没试过的线：把暂缓的失败原因报出来。
                    self.failureReason = deferred
                    self.status = .failed(deferred)
                    self.deferredFailureReason = nil
                }
            }.value
        }
    }

    /// 点线路切线（在小窗口里切，不重建播放器，由 Views 层换 AVPlayerItem）。
    func switchLine(_ line: PlayLine) {
        // P1-2：先取消在途 recastTask——switchLine 故意不换 generation
        //（同片保进度），不取消的话回来的 recastTask 过 generation 校验后
        // 会劫持用户刚切的线；backupTask 不动（与 play/stop 不同，这里
        // 不重建线路表，后台备线仍可继续补线）。
        recastTask?.cancel()
        recastTask = nil
        failedURLs.remove(line.url) // 手动点的线允许重试：先清掉它的失败记录
        clearFallbackState(for: line.url) // 手动点也清掉回退/过期标记，重新按路由表定
        // hev1 探针：AVPlayer 方向的直链 MP4 先探编解码再路由（确认 hev1 切软解）。
        // switchLine 不换 generation（同片保进度），用 latestSwitchLineURL 防连点竞态：
        // 探针回来时用户已点了更新的线，丢弃旧探针，不路由旧线。
        latestSwitchLineURL = line.url
        let generation = playGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.probeHEV1IfNeeded(for: line, generation: generation)
            guard !Task.isCancelled else { return }
            guard self.playGeneration == generation,
                  self.latestSwitchLineURL == line.url else { return }
            self.routeLine(line)
        }
    }

    /// 直接播一条指定线路（分集点播用）：把这条线放进线路列表并切过去。
    /// 已有同样 URL 的线不重复加；失败记录里有它就清掉（手动点的允许重试）。
    /// 地址非法时报 failed，不静默。
    /// 分集是新片：换 generation，自定义播放器从 0:00 起播（不同于 switchLine 的同片保进度）。
    /// recastLink：该集的 epLink。hlsjs 现铸签名线（黄果）有 epLink + host 时，
    /// 播放时刻一律走 loadResource(link: epLink) 重新现铸，不播缓存/预铸的旧 URL；
    /// 现铸失败时退回播原线，不直接报错。没 epLink 时走正常路由（由 D 路在
    /// DetailView.playEpisode 里把预铸直通分支改成传 epLink 过来）。
    func playLine(_ line: PlayLine, recastLink: String? = nil) {
        playGeneration = UUID()
        // 先终局上一集账本（在清 resourceLoader/currentURL 之前调，终局要合并
        // 它们的快照；无在途尝试时是空操作；正常切集记“切集”，不记失败），
        // 再清当前地址/头：现铸分支要 await loadResource，await 期间 currentURL
        // 若仍是上一集，旧的 markPlaying/markFailed 会覆盖新一集 .loading 或误切线。
        finalizeLedgerAttempt(outcome: "切集", playedOK: false)
        backupTask?.cancel()
        backupTask = nil
        isBackupLoading = false
        deferredFailureReason = nil
        recastTask?.cancel()
        recastTask = nil
        currentURL = nil
        currentHeaders = nil
        failedURLs.remove(line.url)
        clearFallbackState(for: line.url) // 手动点播：回退/过期标记全清，重新按路由表定
        // 上一集的播放器/代理/解流先清掉（P1-7）：现铸分支要 await loadResource，
        // 不在这里清，旧集的拦截器/代理/解流会在现铸等待期间继续跑、结果还可能写回。
        // （旧 AVPlayerItem 的 delegate 由控制器手里的强引用续命到换项，见 setCurrent。）
        embedTask?.cancel()
        embedTask = nil
        embedExtractor?.cancel()
        embedExtractor = nil
        webViewURL = nil
        isResolvingEmbed = false
        resourceLoader = nil
        releaseProxy()
        // item 7④：切集是新片，播单原文缓存清掉（同 play()）。
        playlistCache.clear()
        if let recastLink {
            currentRecastLink = recastLink
            currentRecastTitle = line.name
        }
        if !lines.contains(where: { $0.url == line.url }) {
            lines.insert(line, at: 0)
        }
        if PlaybackEngine.isHLSJSSignedLine(line),
           let link = recastLink ?? currentRecastLink,
           let host = currentHost {
            status = .loading
            failureReason = nil
            let generation = playGeneration
            // 现铸任务存进 recastTask，只捕获 host/link/line/generation，
            // await 之后才取 self；stop()/play()/playLine()/closeWebView() 取消它。
            recastTask = Task { [weak self] in
                guard let recast = try? await host.loadResource(link: link, title: line.name),
                      let first = recast.first else {
                    // 现铸失败：退回播原线，不直接报错。
                    guard !Task.isCancelled else { return }
                    guard let self else { return }
                    guard self.playGeneration == generation else { return }
                    _ = self.routeLine(line)
                    return
                }
                guard !Task.isCancelled else { return }
                guard let self else { return }
                guard self.playGeneration == generation else { return }
                if !self.lines.contains(where: { $0.url == first.url }) {
                    self.lines.insert(first, at: 0)
                }
                self.failedURLs.remove(first.url)
                // 账本：这条线是播放时刻现铸的（分集点播的重铸），stage 至少到 mint。
                self.ledgerRecastAtPlay = true
                _ = self.routeLine(first)
            }
            return
        }
        // hev1 探针：AVPlayer 方向的直链 MP4 先探编解码再路由（确认 hev1 切软解）；
        // 探针带超时且 fail open，任何失败都不挡起播。generation 守卫防过期探针写回。
        // （playLine 是同步入口，探针放 Task 里跑；状态先置 .loading，路由在 Task 里接手。）
        status = .loading
        failureReason = nil
        let generation = playGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.probeHEV1IfNeeded(for: line, generation: generation)
            guard !Task.isCancelled else { return }
            guard self.playGeneration == generation else { return }
            if !self.routeLine(line) {
                self.failureReason = "这条线路的地址不对，播不了"
                self.status = .failed("这条线路的地址不对，播不了")
            }
        }
    }

    /// 终局失败上报：备线还在路上时暂缓报红（等备线回来再定），否则立即报 .failed。
    /// 账本已按失败记好（调用方在终局前已 finalize + 记路线失败），这里只决定 UI 状态。
    /// 暂缓的原因存在 deferredFailureReason 里，备线回来后无可用线时补报
    ///（备线块的 else-if 分支）；备线带回可用线时直接续线，暂缓原因作废。
    /// round #37 第 6 项：快路径 404 时备线要 7–17 秒才到，红字不能抢在备线前面。
    private func reportTerminalFailure(_ reason: String) {
        if isBackupLoading {
            deferredFailureReason = reason
            failureReason = nil
            status = .loading
            return
        }
        // 终局已报：暂缓原因不再留（现网下到这里时它一定已是 nil——备线块与
        // routeLine 入口都会清；这里是防未来路径只清 isBackupLoading 漏清它）。
        deferredFailureReason = nil
        failureReason = reason
        status = .failed(reason)
    }

    /// 播放器报错时调（Views 层监听 AVPlayerItemFailedToPlayToEndTime 等）。
    /// stage：调用方已知的失败分层（CustomPlayerController 报 -12881 时传 .segmentFetch，
    /// 其余传 nil，由拦截器记的分层兜底）。失败上报要分层，不要只报“失败”：
    /// 播单拉取失败 / key 失败 / 分片失败 + HTTP 状态码（账本复用这套分层）。
    /// 分层铁证（见 PlaybackFailureStage）：VPN 不改头、不改 cookie——VPN 下可播，
    /// 则缺头/缺 cookie 不可能是首要根因；VPN 下仍不可播，才是头/cookie/解析问题；
    /// 明文流（pornjav）在 B 上也要代理，几乎一定在网络层，与 playerHint 无关。
    /// 恢复顺序（有限，不循环）：过期/一次性 URL 不自动重试同一条线 →
    /// hls.js ⇄ Native HLS 兼容实现（拦截器）各试一次 → 回环代理（P，
    /// 只在分片需头/拦截被绕过时升级）→ 裸连升级拦截器 →
    /// 切下一条线 → 报 failed。key 403 的链是：重拉播单一次 → 重铸一次 →
    /// 再失败即报失败切线（重拉+重铸在拦截器里，见 HLSResourceLoader）。
    /// - FairPlay（skd://）：拦截器或代理已在播单里见到 skd://，直接报明确错误，不切线重试。
    /// - hlsjs 线：每条线每个引擎最多试一次（路由首选的引擎即记为已试）——
    ///   首选 hls.js 时：hls.js 失败 → 回退 .nativeIntercepted（一步），拦截器再失败
    ///   直接切下一条线，不回 hls.js；首选拦截器时：拦截器失败 → 回退 .hlsjs（一步）。
    ///   分片需头 -12881 也走拦截器→hls.js 这条（拦截器覆盖不了分片，hls.js 经 XHR 能给分片带头）。
    /// - 明文静态线裸连失败：把同一条线升级成拦截器再试一次（不消费 token，
    ///   明文线本来就没 token）；升级过的线不再升级，直接切下一条。
    /// - 拦截器失败且当前 URL 不是直链、无显式直链 hint：回退 WebView 嵌页
    ///   （一步，P0-2；dood /d/xxx 这类无 hint 嵌页经路由记忆/旧覆盖走了
    ///   拦截器时的兜底）。
    /// - 非原生容器且没集成软解：报明确错误（需要软解播放器），不无意义重试。
    /// 先试下一条没失败过的线，都失败才报 failed。
    /// 终局（切线/报 failed）时账本定 stage 与三路判定；分层明确的失败才写路线记忆。
    /// 回环地址判定（P2-3.2）：播放器经代理时看到的是 127.0.0.1 入口，
    /// errorLog/failedURL 里的回环地址探不出墙，P 通道要跳过它。
    private static func isLoopbackURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        // R5-6：IPv4 映射的 IPv6 写法 ::ffff:127.0.0.1 也是回环。
        if host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "::ffff:127.0.0.1" {
            return true
        }
        // R7-4：127.0.0.0/8 全段都是回环。点分十进制按数字段解析，别用
        // "127." 前缀（"127.0.0.1.evil.com" 也会命中前缀）；每段都必须
        // 是 0...255 的数字（"127.999.999.999" 这种畸形 host 不算回环，
        // 它根本探不了，P 通道不该为它跳过）。
        if isLoopbackIPv4(host) { return true }
        // IPv4 映射的 IPv6：压缩形 "::ffff:" 或展开形 "0:0:0:0:0:ffff:"
        // 之后是 IPv4 地址——点分形走点分检查（::ffff:127.1.0.1）；
        // 十六进制形必须是恰好两个 hextet 且都解析得出，第一个 hextet
        // 的高字节是 0x7f 才算（::ffff:7f01:1 = 127.1.0.1；
        // ::ffff:7f00:xyz 这种畸形 hextet 解析失败，不算）。
        for prefix in ["::ffff:", "0:0:0:0:0:ffff:"] {
            guard host.hasPrefix(prefix) else { continue }
            let rest = String(host.dropFirst(prefix.count))
            if rest.contains(".") { return isLoopbackIPv4(rest) }
            // R8-3：同 isLoopbackIPv4——默认 split 丢空段，"7f00::1"
            // 会被切成 ["7f00","1"] 误判回环；不丢空段后它是 3 段，直接拒掉。
            let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let first = UInt16(parts[0], radix: 16),
                  UInt16(parts[1], radix: 16) != nil,
                  first >> 8 == 0x7f else { return false }
            return true
        }
        return false
    }

    /// 点分十进制 IPv4 是否在 127.0.0.0/8 内（R7-4）：4 段、每段纯数字
    /// 且 0...255、首段 127。
    /// R8-3：split 必须 omittingEmptySubsequences: false——默认会丢空段，
    /// "127..0.1.2" 会被切成 ["127","0","1","2"] 误判回环（"127.0.0.1."
    /// 同病，尾段空串也被丢掉）；每段还须非空且全是 ASCII 数字（Int 会
    /// 认 "+5" 这类写法，注释说的“纯数字”要靠这道校验才真成立）。
    private static func isLoopbackIPv4(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              octets.allSatisfy({ !$0.isEmpty }),
              octets.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let first = Int(octets[0]), first == 127 else { return false }
        return octets.allSatisfy { part in
            guard let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }

    func markFailed(
        _ reason: String,
        stage: PlaybackFailureStage? = nil,
        httpStatusCode: Int? = nil,
        /// 本次失败自己的 HTTP 状态码（C-P1c）：调用方从播放器 item 自身取的
        ///（errorLog / item.error），不用 loader 的陈旧值——只供重铸判定用；
        /// 404 判定仍用 httpStatusCode（含 loader 兜底）。不传 = 没有自己的状态码。
        ownHttpStatusCode: Int? = nil,
        /// 重铸续播候选点（秒，C-P1c）：调用方算的失败时刻；只在重铸分支真正
        /// 走通时经 attemptNonKeyRecast 置进 pendingRecastResumeSeconds。
        recastCandidateSeconds: Double? = nil,
        failedURL: URL? = nil
    ) {
        // 所有调用方都在主线程（PlayerViewModel 是 @MainActor）：不断言就
        // 悄悄把锁省了，万一哪天有后台调用方，assert 会在 DEBUG 抓住它。
        assert(Thread.isMainThread)
        // 拦截旧 item 迟到的失败回调，防误杀刚切好的新线。
        if let failedURL, failedURL != currentURL && failedURL != proxyURL { return }
        // 同一条 URL 只认一次失败：KVO .failed 和失败通知可能先后都到，
        // 不拦的话第二次会把刚切上的下一条线也误标失败。
        guard let current = currentURL?.absoluteString, !failedURLs.contains(current) else { return }
        // 分层：调用方传来的 stage 优先，否则用拦截器记的分层。
        // P2-3.3：快照一次读全再派生——分开读三个属性会被并发 handle()
        // 撕裂（stage 是这次的、code 是上次的）。
        // R5-1：按实际失败 URL 查，不只读“最近一次”——并发 handle()
        // 交错写快照时，最近一次可能是别的请求的失败（A 分片 403、B
        // 分片 404，markFailed 读错 stage/code/host）。
        // R6-1：先查 errorLog URI 的快照，查不到再查 failedURL 的快照，
        // 两处都查不到就是“没有归属明确的证据”，loaderSnapshot = nil——
        // 不再回落到最近一次快照：借别的请求的快照就是原来的张冠李戴，
        // 只是发生得少一点。stage/statusCode 这时只认调用方传来的值，
        // 没有就走通用梯子（信息少一点，但绝不会归错 host/stage）。
        let errorLogURL = lastPlayerErrorURI.flatMap { URL(string: $0) }
        // seek-404 修复轮：loader 账本查不到时再查代理失败账——.proxy
        // 模式 resourceLoader 为 nil、代理失败记在 proxyFailureLedger；
        // 拦截模式分片代理的失败已由 loader 自己记账，这里查不到才落到
        // 代理账（同 key 同语义，不借最近一次，R6-1 规矩不变）。
        let loaderSnapshot = errorLogURL.flatMap { resourceLoader?.failureSnapshot(for: $0) }
            ?? failedURL.flatMap { resourceLoader?.failureSnapshot(for: $0) }
            ?? errorLogURL.flatMap { proxyFailureLedger.snapshot(for: $0) }
            ?? failedURL.flatMap { proxyFailureLedger.snapshot(for: $0) }
        let failureStage = stage ?? loaderSnapshot?.stage
        // 状态码：调用方（播放器视图的 errorLog）优先，否则用拦截器记的。
        let failureStatusCode = httpStatusCode ?? loaderSnapshot?.statusCode
        // 404/410 说明服务端根本没有该片源（如 memojav 缺号），跳过同线引擎升级，直接切备用线。
        let isNotFound = (failureStatusCode == 404 || failureStatusCode == 410)
        // FairPlay：拦截器或代理已在播单里见到 skd://，直接明确报错。
        if resourceLoader?.encounteredFairPlay == true || proxyServer?.hasEncounteredFairPlay() == true {
            failedURLs.insert(current)
            failureReason = "这条线路用了 FairPlay 加密（skd://），当前播放器不支持，请换一条线路"
            status = .failed(failureReason!)
            finalizeLedgerAttempt(outcome: "FairPlay 加密，不支持", playedOK: false)
            return
        }
        let currentLine = lines.first(where: { $0.url == current })
        let hintIsHLSJS = (currentLine?.playerHint ?? "").lowercased().contains("hlsjs")
        // hls.js 只能播 HLS：当前 URL 是 .m3u8 形态才允许回退 hls.js，
        // .mp4 送进 hls.js 解析不了播单（P1-7）。
        let currentIsHLS = current.lowercased().contains(".m3u8")
            || URL(string: current)?.pathExtension.lowercased() == "m3u8"
        // round #37 第 3 项补丁：Referer 是禁设头，hls.js 发不出，带 Referer 的
        // 线回退 hls.js 必然 403——跳过这级回退，直接走代理/切线（见 canHLSJSServe）。
        let canFallbackToHLSJS = currentLine.map(PlaybackEngine.canHLSJSServe) ?? true
        // round #37 第 5 项 A 档：播中非密钥失败重铸一次再续播（原在
        // 下面 !isNotFound 梯子内，seek-404 修复轮外提到这里）。
        // 密钥层（.keyFetch）不走这里——密钥 403 已由过期分支与拦截器的
        // handleKeyAuthFailure 处理过；播单/分片层（.playlistFetch/
        // .segmentFetch/stage 为 nil 的直连分片失败）才重铸。必须同时满足：
        // ① 状态码是本次失败自己的（ownHttpStatusCode——不用
        // failureStatusCode 里的 loader 兜底值，见 markFailed 签名的注释）：
        // 401/403 照原规矩（且 failureStatusCode 不是 404/410——原分支在
        // !isNotFound 内，语义不变）；404/410 是本轮新增，但只限播中——
        // 播着播着分片突然 404 多半是签名地址过期/Referer 门控换了落点，
        // 现铸新地址能救；起播就 404 是源真没了（缺号），不进这里、
        // 照旧快切备用线，不白烧重铸。② 正在播（status == .playing，
        // 起播阶段的失败说明线本身就没起来，走正常梯子/快切）；
        // ③ 有 link 可重调 loadResource（epLink 优先，缺失退回当前帖页——
        // 没 link 的单发 URL 没法重铸）；④ 该 URL 本次播放还没重铸过
        //（密钥链与非密钥链共用 recastAttemptedURLs，全层加起来最多一次）；
        // ⑤ 不在 expiredTokenURLs 里（一次性 token 的线绝不重铸）。
        // 重铸期间先把 URL 记进 failedURLs（重复失败回调被顶部的 guard
        // 吞掉，不会误杀新线），状态回 .loading，梯子暂缓；重铸失败时
        // attemptNonKeyRecast 会把 URL 从 failedURLs 摘掉、重调 markFailed
        // 走正常切线（重调时 ownHttpStatusCode 为 nil，不会再进本分支，
        // 404 照旧快切，不循环）。续播点（recastCandidateSeconds）只经
        // attemptNonKeyRecast 成功时置进 pendingRecastResumeSeconds——
        // C-P1c：这里不置，失败走梯子时不续播。
        let ownIsAuthFailure = (ownHttpStatusCode == 403 || ownHttpStatusCode == 401)
        let ownIsNotFound = (ownHttpStatusCode == 404 || ownHttpStatusCode == 410)
        if ((ownIsAuthFailure && !isNotFound) || ownIsNotFound),
           failureStage != .keyFetch,
           status == .playing,
           let link = currentRecastLink ?? currentItemLink,
           let host = currentHost,
           !recastAttemptedURLs.contains(current),
           !expiredTokenURLs.contains(current) {
            recastAttemptedURLs.insert(current)
            failedURLs.insert(current)
            status = .loading
            failureReason = nil
            let generation = playGeneration
            Task { await attemptNonKeyRecast(
                failedURL: current, link: link, host: host,
                generation: generation, reason: reason,
                stage: failureStage, statusCode: failureStatusCode,
                resumeSeconds: recastCandidateSeconds
            ) }
            return
        }
        // 404/410：服务端根本没有该片源，同线换引擎没有意义
        //（memojav 缺号时 native→拦截器→hls.js→代理全试一遍也是 404），
        // 直接跳过下面五段引擎升级，切备用线。（播中 404/410 已在上面
        // 先试过一次重铸；走到这里的是起播 404 或重铸条件不满足的。）
        if !isNotFound {
            // 过期/一次性 URL 不再自动重试：签名线在 key 层失败（403/401，重拉+重铸已尽），
            // 同一条旧 URL 再换引擎试也没有意义——直接记过期、切下一条线。
            if hintIsHLSJS || PlaybackEngine.isSignedURL(current),
               failureStage == .keyFetch {
                expiredTokenURLs.insert(current)
                failedURLs.insert(current)
                if let next = lines.first(where: { !failedURLs.contains($0.url) }) {
                    finalizeLedgerAttempt(outcome: "密钥过期/一次性 token 失效", playedOK: false)
                    routeLine(next)
                    return
                }
                let terminalReason = layeredReason(stage: .keyFetch, statusCode: failureStatusCode, fallback: reason, diagnosis: loaderSnapshot?.diagnosis)
                finalizeLedgerAttempt(outcome: "密钥过期/一次性 token 失效", playedOK: false)
                reportTerminalFailure(terminalReason)
                return
            }
            // MP4 修复 H5：起播阶段烧完预算的 403/401 也重铸一次。播中分支
            // 要求 status == .playing，起播阶段的 403 永远到不了重铸——
            // VJAV 单线烧完预算后直接终端“没有可用的播放线路”，而现铸能救。
            // 本分支只在 loader 账本已判烧完（连续 2 次 403，H3 isBurned）时
            // 开——单次 403（签名过期、节点拒）仍走正常梯子，不乱重铸。
            // 失败点在 0:00，不续播（resumeSeconds: nil；续播点只接受 >1s）。
            // 单飞：markFailed 跑在 @MainActor 上；once-set 与 failedURLs 的
            // 插入都在任何 await 之前同步发生——并发的第二次调用要么被顶部的
            // failedURLs guard 吞掉，要么被 !recastAttemptedURLs.contains 挡住。
            // F3：起播重铸链封顶——每 link 最多 2 次（startupRecastCountByLink），
            // 第三次起播烧完走正常梯子终端，不再重铸（每重铸一次现铸出新 URL，
            // per-URL once-set 绑不住链）。播中分支不封顶。
            let recastLink = currentRecastLink ?? currentItemLink
            if (ownHttpStatusCode == 403 || ownHttpStatusCode == 401),
               failureStage != .keyFetch,
               status != .playing,
               let currentURL,
               resourceLoader?.isBurned(url: currentURL) == true,
               let link = recastLink,
               let host = currentHost,
               !recastAttemptedURLs.contains(current),
               !expiredTokenURLs.contains(current),
               (startupRecastCountByLink[link] ?? 0) < 2 {
                startupRecastCountByLink[link] = (startupRecastCountByLink[link] ?? 0) + 1
                recastAttemptedURLs.insert(current)
                failedURLs.insert(current)
                status = .loading
                failureReason = nil
                let generation = playGeneration
                Task { await attemptNonKeyRecast(
                    failedURL: current, link: link, host: host,
                    generation: generation, reason: reason,
                    stage: failureStage, statusCode: failureStatusCode,
                    resumeSeconds: nil
                ) }
                return
            }
            if hintIsHLSJS {
                // hls.js 失败 → Native HLS 兼容实现（拦截器），只试一次。
                if currentEngine == .hlsjs, !hasTriedFallback(url: current, engine: .nativeIntercepted) {
                    markFallbackTried(url: current, engine: .nativeIntercepted)
                    engineOverrides[current] = .nativeIntercepted
                    if let line = currentLine {
                        routeLine(line)
                        return
                    }
                }
                // 拦截器失败 → hls.js 重试同一条线一次（分片需头 -12881 也走这条：
                // 拦截器覆盖不了分片，hls.js 经 XHR 能给分片带头）。
                // 只对 .m3u8 线：hlsjs+MP4 线走拦截器失败后不再送 hls.js（P1-7）。
                if currentEngine == .nativeIntercepted,
                   currentIsHLS,
                   canFallbackToHLSJS,
                   PlaybackCapabilities.hasHLSJS,
                   !hasTriedFallback(url: current, engine: .hlsjs) {
                    markFallbackTried(url: current, engine: .hlsjs)
                    engineOverrides[current] = .hlsjs
                    resourceLoader = nil
                    noteLedgerEngine(.hlsjs)
                    currentEngine = .hlsjs
                    status = .loading
                    failureReason = nil
                    return
                }
            }
            // P 失败 → J：代理也失败了，hlsjs 线、hls.js 可用、还没试过 hls.js 时，
            // 切 hls.js 再试一次（一步）；不是 hlsjs 线或 hls.js 已试过，直接走下面切线。
            if currentEngine == .proxy,
               hintIsHLSJS,
               currentIsHLS,
               canFallbackToHLSJS,
               PlaybackCapabilities.hasHLSJS,
               !hasTriedFallback(url: current, engine: .hlsjs) {
                markFallbackTried(url: current, engine: .hlsjs)
                engineOverrides[current] = .hlsjs
                resourceLoader = nil
                releaseProxy()
                noteLedgerEngine(.hlsjs)
                currentEngine = .hlsjs
                status = .loading
                failureReason = nil
                return
            }
            // D 失败 → P：回环代理升级（梯子 D → P → J 里的一级）。
            // 只在代理能帮上忙的信号下升级：分片需头（.segmentFetch / -12881，
            // 拦截器覆盖不了分片）或拦截被绕过（errorLog 指向原始 https 地址）；
            // 其他失败直接切线，不白跑代理。代理起监听失败过（sticky）也不再试。
            // 升级后由 routeLine 走 setCurrent(.proxy) 起监听；监听就绪才交回环地址给播放器。
            if (currentEngine == .nativeIntercepted || currentEngine == .hlsjs),
               !PlaybackCapabilities.loopbackProxyBindFailed,
               !hasTriedFallback(url: current, engine: .proxy),
               (failureStage == .segmentFetch || lastBypassSignal) {
                markFallbackTried(url: current, engine: .proxy)
                engineOverrides[current] = .proxy
                // item 7④棘轮：直连 host 在播中被看门狗判死（segmentFetch），
                // 本次会话内强制走代理——重建的 loader 按这张表把该 host 的段
                // 改回环，不再直连试错。host 取看门狗给的失败 URL（多半是卡住
                // 的分片），没有就取线路 URL 的 host。只加不减，会话内不清。
                if let host = (failedURL ?? URL(string: current))?.host?.lowercased() {
                    proxyForcedHosts.insert(host)
                }
                if let line = currentLine {
                    routeLine(line)
                    return
                }
            }
            // 裸连失败升级拦截器：只对明文静态线（无签名、无自定义头、无 Cookie），
            // 同一条线只升级一次；带 token 的线不重试同一条（不消费一次性 token）。
            if currentEngine == .native,
               let line = currentLine,
               PlaybackEngine.isPlainStaticLine(line),
               !hasTriedFallback(url: current, engine: .nativeIntercepted) {
                markFallbackTried(url: current, engine: .nativeIntercepted)
                engineOverrides[current] = .nativeIntercepted
                routeLine(line)
                return
            }
            // .nativeIntercepted 失败 → WebView 兜底（P0-2）：拦截器拿到的是
            // HTML 嵌页（dood /d/xxx 这类无 hint 嵌页经路由记忆/旧覆盖走了
            // 拦截器），AVPlayer 解析失败。直链（.m3u8/.mp4）与显式直链 hint
            // 的线不走这条（它们不是嵌页）；同一条线只回退一次。
            // 注意：无扩展名、无 hint 的直链与嵌页在此分不出——按任务约定，
            // 拦截器已失败的前提下优先当嵌页回 WebView（解流解不出仍会落到
            // 页内 WebView，不会静默丢线）。
            // P 通道（CF 墙 v3）：host 学到的模式是 browser_required / degraded 时，
            // 直链也不走“不是嵌页”的排除——WKWebView 原生播 .m3u8/.mp4，是终局回退
            //（routeLine 里 P 通道会跳过解流、直接进页内 WebView）。
            // 门控：P 通道只认“取流层失败”（播单/分片拉取失败，或分层未知）——
            // 播放器本身失败（.playback）不是墙的问题，不许借 P 通道绕过去；
            // 404/FairPlay/密钥过期在上面已经提前 return 了，到这里的都是
            // 非 404 的失败。
            // C6：P 通道查的是真正失败的那个 URL——分片失败时失败的是分片/CDN
            // host，不是播单 host。
            // P-lane 探针优先级（P2-3.2）：① 播放器 errorLog 的 URI——
            // 它是 AVPlayer 实际请求失败的地址（直连分片失败不走拦截器，
            // 只有它知道真正失败的分片/CDN 地址；每线重置、每次失败现记，
            // 同一线内不会串到别的线）；② 调用方传来的 failedURL（重铸/
            // 视图传的是线路 URL；回环地址除外——127.0.0.1 探不出墙）；
            // ③ 拦截器快照的失败 URL（取流层失败时）；④ 当前线路 URL。
            // 注意：errorLog URI 不能塞进 failedURL 参数——markFailed 顶部
            // 的护栏会把“failedURL ≠ currentURL”的调用当旧回调直接拦掉，
            // 失败会被整个吞掉；所以走 ViewModel 里已存的 lastPlayerErrorURI。
            let pLaneProbeURL: String
            if let errorURI = lastPlayerErrorURI,
               let errorURL = URL(string: errorURI), !Self.isLoopbackURL(errorURL) {
                pLaneProbeURL = errorURL.absoluteString
            } else if let failed = failedURL, !Self.isLoopbackURL(failed) {
                pLaneProbeURL = failed.absoluteString
            } else if failureStage == .playlistFetch || failureStage == .segmentFetch || failureStage == .keyFetch,
                      let failed = loaderSnapshot?.url?.absoluteString {
                pLaneProbeURL = failed
            } else {
                pLaneProbeURL = current
            }
            let pLaneHost = CFSessionCoordinator.shared.shouldPreferWebViewPlayback(urlString: pLaneProbeURL)
            let pLaneFetchStage = failureStage == nil
                || failureStage == .playlistFetch || failureStage == .segmentFetch
            if currentEngine == .nativeIntercepted,
               ((pLaneHost && pLaneFetchStage) || !PlaybackEngine.isDirectMediaURL(current)),
               ((pLaneHost && pLaneFetchStage) || !["mp4", "direct", "avplayer", "hls", "m3u8", "native"].contains(
                   (currentLine?.playerHint ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())),
               !hasTriedFallback(url: current, engine: .webView),
               let line = currentLine {
                markFallbackTried(url: current, engine: .webView)
                engineOverrides[current] = .webView
                status = .loading
                failureReason = nil
                routeLine(line)
                return
            }
        }
        failedURLs.insert(current)
        if let next = lines.first(where: { !failedURLs.contains($0.url) }) {
            finalizeLedgerAttempt(outcome: isNotFound ? "主线 404，自动切备用线" : "失败，切下一条线", playedOK: false)
            if let line = currentLine {
                // 分层明确的失败才写路线记忆（分层不明不写，避免把偶然失败记成路线）。
                PlaybackLedger.shared.recordRouteFailure(key: routeMemoryKey(for: line), clearClass: failureStage != nil)
            }
            routeLine(next)
            return
        }
        if !PlaybackCapabilities.hasSoftwareDecoder, PlaybackEngine.isUnsupportedContainer(current) {
            let ext = URL(string: current)?.pathExtension.lowercased() ?? ""
            let unsupportedReason = "这条线路是 .\(ext) 格式，需要软解播放器，当前版本未集成软解"
            finalizeLedgerAttempt(outcome: unsupportedReason, playedOK: false)
            reportTerminalFailure(unsupportedReason)
            return
        }
        let terminalReason = layeredReason(stage: failureStage, statusCode: failureStatusCode, fallback: reason, diagnosis: loaderSnapshot?.diagnosis)
        finalizeLedgerAttempt(outcome: terminalReason, playedOK: false)
        if let line = currentLine {
            PlaybackLedger.shared.recordRouteFailure(key: routeMemoryKey(for: line), clearClass: failureStage != nil)
        }
        reportTerminalFailure(terminalReason)
    }

    /// 分层错误文案：播单/key/分片 + HTTP 状态码；没分层信息时退回原 reason。
    /// diagnosis：拦截器快照里带的可见诊断（主播单/变体播单、Referer 已带/未带、
    /// 缓存命中/未命中、落点 host），有就拼在文案后面、界面红字可见。
    private func layeredReason(stage: PlaybackFailureStage?, statusCode: Int?, fallback: String, diagnosis: String? = nil) -> String {
        let base: String
        switch stage {
        case .playlistFetch:
            if let statusCode {
                base = "播单拉取失败（HTTP \(statusCode)）"
            } else {
                base = "播单拉取失败"
            }
        case .keyFetch:
            if let statusCode {
                base = "密钥请求失败（HTTP \(statusCode)，签名可能已过期）"
            } else {
                base = "密钥请求失败（签名可能已过期）"
            }
        case .segmentFetch:
            if let statusCode {
                base = "分片拉取失败（HTTP \(statusCode)，分片可能需要请求头）"
            } else {
                base = "分片拉取失败（分片可能需要请求头）"
            }
        case .playback, nil:
            base = fallback
        }
        if let diagnosis {
            return "\(base) \(diagnosis)"
        }
        return base
    }

    /// 播放器出首帧后调（Views 层监听 AVPlayerItem status / 开始播放）。
    /// 终局：账本记“播放中”，走通的起手路线写进路线记忆（下次同模块+host+模板+hint 直接用它）。
    func markPlaying() {
        if case .failed = status { return }
        failureReason = nil
        status = .playing
        finalizeLedgerAttempt(outcome: "播放中", playedOK: true)
        if let current = currentURL?.absoluteString,
           let line = lines.first(where: { $0.url == current }) {
            PlaybackLedger.shared.recordRouteSuccess(
                key: routeMemoryKey(for: line),
                firstRoute: currentEngine,
                identityRecipe: identityRecipe(for: line),
                sniffType: currentSniffType()
            )
        }
    }

    /// 嵌入播放终局失败（run #20 F3，探针看门狗调）：嵌页一直没出画面，
    /// 不是直链失败——markFailed 走不通（currentURL 是 nil，会被它早退拦掉），
    /// 所以单开一条路：状态 .failed + 原因，嵌入 URL 记一次失败、账本终局，
    /// 但 webViewURL / lines 都留着（DetailView 的“重试嵌入播放”按钮靠它们重播）。
    func markEmbedFailed(_ reason: String) {
        assert(Thread.isMainThread)
        if let embedURL = webViewURL?.absoluteString {
            failedURLs.insert(embedURL)
        }
        failureReason = reason
        status = .failed(reason)
        finalizeLedgerAttempt(outcome: "嵌入播放失败", playedOK: false)
    }

    /// 重试嵌入播放（run #20 F3，DetailView 的“重试嵌入播放”按钮调）：
    /// 找到 webViewURL 对应的线，清掉它的失败/回退标记，重新走路由
    ///（→ playEmbedLine，探针看门狗重新开始计时）。
    func retryEmbed() {
        guard let embedURL = webViewURL else { return }
        let urlString = embedURL.absoluteString
        failedURLs.remove(urlString)
        clearFallbackState(for: urlString)
        failureReason = nil
        status = .loading
        // 探针重开：同一 URL 重试不触发 WebViewPlayerView 的 onChange(of: url)，
        // 靠这个计数让它把探针状态清掉重开（看门狗重新计时）。
        embedRetryNonce += 1
        if let line = lines.first(where: { $0.url == urlString }) {
            routeLine(line)
        } else {
            routeLine(PlayLine(name: "嵌入播放", url: urlString, description: "嵌页重试"))
        }
    }

    /// 离开详情页即停播：清 URL 与线路，旧的后台备线任务回来也会被 generation 拦住。
    /// 正在跑的解流也取消、WebView 也清掉（嵌入页不继续在后台跑）。
    /// 开着的账本尝试按停播终局（已终局过的是空操作）；代理随停播释放。
    /// lines 故意留着（run #20 F3）：切 Tab 回来/重进详情页时，线路表还在，
    /// 失败的嵌入线能重试；play() 开头会重置 lines，不会残留到下一部片。
    func stop() {
        finalizeLedgerAttempt(outcome: "停播", playedOK: false)
        backupTask?.cancel()
        backupTask = nil
        isBackupLoading = false
        deferredFailureReason = nil
        recastTask?.cancel()
        recastTask = nil
        embedTask?.cancel()
        embedTask = nil
        embedExtractor?.cancel()
        embedExtractor = nil
        webViewURL = nil
        isResolvingEmbed = false
        playGeneration = UUID()
        currentURL = nil
        currentHeaders = nil
        currentEngine = .native
        resourceLoader = nil
        releaseProxy()
        currentHost = nil
        currentRecastLink = nil
        currentRecastTitle = nil
        currentItemId = nil
        engineOverrides = [:]
        triedEngineFallbacks = []
        expiredTokenURLs = []
        recastAttemptedURLs = []
        startupRecastCountByLink = [:]
        // item 7④：停播清播单原文缓存（同 play()）；proxyForcedHosts 不清。
        playlistCache.clear()
        currentItemLink = nil
        status = .idle
        failureReason = nil
    }
}

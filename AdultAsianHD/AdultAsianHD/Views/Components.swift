// Components.swift — 共用小组件（v2 重建）

import CommonCrypto
import CryptoKit
import SwiftUI
import UIKit

// MARK: - 加密封面解码（黄果图床）

/// 黄果图床的图是密文：CDN 直接返回 binary/octet-stream、熵 8.0，
/// 明文 <img>/AsyncImage 解不出来（所以黄果网格全是灰框）。
/// 站方自己的解码协议公开下发在 crypto-image-protocol.js 里
/// （浏览器打开站页都会下载这份文件），key/IV 是站内静态值：
/// AES-128-CBC，key/IV 取这两个字符串的 UTF-8（各 16 字节），PKCS7。
/// 实测：神瞳觉醒封面解密后是正常 JPEG（FF D8 开头）。
/// 注意：如果站方轮换 key/IV，解密会失败、封面变回灰框——
/// 到时从同一份协议文件里取新值更新下面两行即可。
enum CryptoImage {
    static let keyString = "f5d965df75336270"
    static let ivString = "97b60394abc2fbe1"

    /// 一段字节是不是常见图片：只看文件头，不看 Content-Type
    /// （图床常把真图回成 application/octet-stream，如 javhdstream 的
    /// 封面是 WebP 字节冒充 .jpg + octet-stream，按字节认才不空白）。
    /// 覆盖 UIImage 在 iOS 17 能解的格式：JPEG/PNG/GIF/WebP/BMP/TIFF
    /// 与 ISO-BMFF 家族（AVIF/HEIC/HEIF，ftyp 盒 + 品牌名）。
    /// 每种格式按自己的文件头长度判，不再一刀切要求 ≥12 字节。
    static func looksLikeImage(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(12))
        if b.count >= 2 && b[0] == 0xFF && b[1] == 0xD8 { return true } // JPEG
        if b.count >= 4 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return true } // PNG
        if b.count >= 3 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return true } // GIF
        if b.count >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
            && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true } // WebP
        if b.count >= 4 && ((b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00)
            || (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A)) { return true } // TIFF
        // BMP 的 "BM" 只有 2 字节、太弱：再要求文件头里的小端总长
        // 与实际字节数一致（部分图床写 0，此时不认，靠调用方的
        // UIImage 直解兜底）。
        if b.count >= 6 && b[0] == 0x42 && b[1] == 0x4D {
            let declared = Int(b[2]) | (Int(b[3]) << 8) | (Int(b[4]) << 16) | (Int(b[5]) << 24)
            if declared == data.count { return true }
        }
        // AVIF/HEIC/HEIF：偏移 4 处 "ftyp" + 偏移 8 处品牌名。
        if b.count >= 12 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 {
            let brand = String(bytes: b[8..<12], encoding: .ascii) ?? ""
            if ["avif", "avis", "heic", "heix", "hevc", "hevx", "mif1", "mif2", "msf1"].contains(brand) {
                return true
            }
        }
        return false
    }

    /// AES-128-CBC 解密一段数据；失败返回 nil。
    static func decrypt(_ data: Data) -> Data? {
        let key = Data(keyString.utf8)
        let iv = Data(ivString.utf8)
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128,
              data.count > kCCBlockSizeAES128 else { return nil }
        var decrypted = Data(count: data.count + kCCBlockSizeAES128)
        // 注意：decrypted.count 必须在 withUnsafeMutableBytes 之前先取出来。
        // 在闭包里一边持有 decrypted 的可变访问、一边又读 decrypted.count，
        // 会触发 Swift 的排他访问检查（overlapping accesses），编不过。
        let decryptedCapacity = decrypted.count
        var decryptedLength = 0
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                data.withUnsafeBytes { dataPtr in
                    decrypted.withUnsafeMutableBytes { outPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, decryptedCapacity,
                            &decryptedLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, decryptedLength > 0 else { return nil }
        decrypted.count = decryptedLength
        return decrypted
    }

    /// 单字节 XOR 0x88 解密一段数据（海角图床协议）。
    /// 站内图床 aiai.tplxbj.cn 的封面是单字节 XOR 加密（密钥 0x88，
    /// 文件名带 `_xfile` 后缀）；实测 26 张真封面里 25 张回 200 但字节
    /// 不是真图，XOR 0x88 后 22/24 张变回合法 JPEG/PNG/WEBP
    ///（如 id 105892 解密后是合法 JPEG 800×538）。
    /// 仅当 URL 是海角 XOR 封面时尝试（见 isXORCoverURL），且解密后必须
    /// 通过 looksLikeImage 才算成功，误解密不了别的图。
    static func xorDecrypt88(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        for i in bytes.indices { bytes[i] ^= 0x88 }
        return Data(bytes)
    }

    /// 解码一张封面字节：本身是图片直接用；是海角 XOR 封面时先试单字节
    /// XOR 0x88（URL 已指明协议，别先拿黄果 AES 白解一遍——XOR 密文长度
    /// 恰为 16 倍数时 CCCrypt 还要做填充校验，纯浪费，理论上也有极小概率
    /// 解出假图头抢在真图前面）；其余按黄果协议 AES 解密一次。任一步解出
    /// 的字节必须过 looksLikeImage 才算成功；都不是返回 nil（灰色占位）。
    static func decodeCover(_ data: Data, urlString: String? = nil) -> Data? {
        if looksLikeImage(data) { return data }
        if let urlString, isXORCoverURL(urlString) {
            let xored = xorDecrypt88(data)
            if looksLikeImage(xored) { return xored }
        }
        if let plain = decrypt(data), looksLikeImage(plain) { return plain }
        return nil
    }

    /// 是不是海角图床的 XOR 封面：文件名带 `_xfile` 后缀，或 host 是
    /// aiai.tplxbj.cn（站内 JS 也认 `_file` 形态，且该图床只出加密封面——
    /// host 兜底，免得个别没后缀的封面漏解密）。
    /// 安全：调用方在前两步已排除明文图；XOR 结果必须过 looksLikeImage
    /// 才算成功，明文图永远走不到这里、也解密不出合法图头。
    static func isXORCoverURL(_ urlString: String) -> Bool {
        // 只看 path：query 串里的 `_xfile.` 不算（防误判）；`_xfile` 后不要求
        // 有点（`_xfile?x=1` / 末尾 `_xfile` 也算）。
        if let path = URL(string: urlString)?.path, path.contains("_xfile") { return true }
        guard let host = URL(string: urlString)?.host?.lowercased() else { return false }
        return host == "aiai.tplxbj.cn" || host.hasSuffix(".aiai.tplxbj.cn")
    }
}

// MARK: - 封面加载（带重试 + 解密 + 内存/磁盘二级缓存）

/// 封面二级缓存：
/// - L1 内存（NSCache，限 200 张 / 40MB，主线程零延迟命中）；
/// - L2 磁盘（Library/Caches/CoverImageCache/<sha256>.img，存已解密/解码后的图片字节，
///   重启或内存回收后直接读盘、不再抢视频带宽，且免去黄果封面重复 AES 解密）；
/// - 容量上限 100MB、最长保留 14 天，按访问时间 LRU 异步淘汰。
final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()

    static let maxDiskBytes: Int64 = 100 * 1024 * 1024 // 100 MB
    static let targetDiskBytes: Int64 = 80 * 1024 * 1024 // 淘汰回落到 80 MB，避免频繁触发
    static let maxDiskAge: TimeInterval = 14 * 24 * 3600 // 14 天

    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskDirectory: URL
    private let ioQueue = DispatchQueue(label: "com.liudehen.xiaoshipin.covercache.io", qos: .utility)
    private var writesSinceCleanup = 0

    private init() {
        memoryCache.countLimit = 200
        memoryCache.totalCostLimit = 40 * 1024 * 1024

        let cachesDir = XiaoShiPinEnv.cachesRoot
        self.diskDirectory = cachesDir.appendingPathComponent("CoverImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        // 启动后后台做一次过期/超容巡检（不挡首屏）
        ioQueue.async { [weak self] in
            self?.evictDiskIfNeeded()
        }
    }

    /// 同步查 L1 内存缓存（快速路径，无闪烁）。
    func image(for key: String) -> UIImage? {
        memoryCache.object(forKey: key as NSString)
    }

    /// 先查 L1 内存，未命中再异步读 L2 磁盘并回填 L1；均未命中返回 nil（调用方才发网络请求）。
    func cachedImage(for key: String) async -> UIImage? {
        if Task.isCancelled { return nil }
        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }
        let fileURL = diskFileURL(for: key)
        return await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let data = try? Data(contentsOf: fileURL),
                      var uiImage = UIImage(data: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                // 磁盘解出的图预渲染一次再回填 L1/上屏，避免主线程首次绘制卡顿。
                if let prepared = uiImage.preparingForDisplay() {
                    uiImage = prepared
                }
                // 更新修改时间用于 LRU 淘汰：只在文件超过 1 天没碰过时才写——
                // 每次磁盘命中都无条件写 contentModificationDate 是一次
                // 无谓的元数据写盘（高频封面命中时很浪费）；1 天粒度对
                // 14 天 TTL + 100MB 容量的 LRU 排序已足够。
                let lastAccess = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let staleAccess = lastAccess.map { Date().timeIntervalSince($0) > 24 * 3600 } ?? true
                if staleAccess {
                    var mutableURL = fileURL
                    var values = URLResourceValues()
                    values.contentModificationDate = Date()
                    try? mutableURL.setResourceValues(values)
                }

                self.memoryCache.setObject(uiImage, forKey: key as NSString, cost: Self.memoryCost(of: uiImage))
                continuation.resume(returning: uiImage)
            }
        }
    }

    /// 存 L1 内存 + 异步写 L2 磁盘。
    /// rawDecodedData：已解密/校验好的原图片字节（直接落盘，零重压缩损失）；未传时自动转 JPEG 0.85。
    func store(_ image: UIImage, rawDecodedData: Data? = nil, for key: String) {
        memoryCache.setObject(image, forKey: key as NSString, cost: Self.memoryCost(of: image))
        let fileURL = diskFileURL(for: key)
        ioQueue.async { [weak self] in
            guard let self else { return }
            let payload: Data? = rawDecodedData ?? image.jpegData(compressionQuality: 0.85)
            guard let payload, !payload.isEmpty else { return }
            try? FileManager.default.createDirectory(at: self.diskDirectory, withIntermediateDirectories: true)
            try? payload.write(to: fileURL, options: .atomic)
            self.writesSinceCleanup += 1
            if self.writesSinceCleanup >= 25 {
                self.writesSinceCleanup = 0
                self.evictDiskIfNeeded()
            }
        }
    }

    /// 兼容旧签名（直接存 UIImage）。
    func store(_ image: UIImage, for key: String) {
        store(image, rawDecodedData: nil, for: key)
    }

    /// 清空封面内存与磁盘缓存。
    func clearAll() {
        memoryCache.removeAllObjects()
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.diskDirectory)
            try? FileManager.default.createDirectory(at: self.diskDirectory, withIntermediateDirectories: true)
        }
    }

    private func diskFileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent(hex + ".img")
    }

    private static func memoryCost(of image: UIImage) -> Int {
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    /// 磁盘 LRU + TTL 淘汰（只在 ioQueue 调用）。
    private func evictDiskIfNeeded() {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        let now = Date()
        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0

        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            let modDate = values.contentModificationDate ?? .distantPast
            let size = Int64(values.fileSize ?? 0)
            if now.timeIntervalSince(modDate) > Self.maxDiskAge {
                try? fm.removeItem(at: url)
                continue
            }
            totalSize += size
            entries.append((url: url, size: size, date: modDate))
        }

        guard totalSize > Self.maxDiskBytes else { return }
        // 最久未访问的先删，直到回落至 targetDiskBytes 以下
        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard totalSize > Self.targetDiskBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}

/// 封面图：替代裸 AsyncImage。
/// 优先读 CoverImageCache（内存 → 磁盘），都未命中才走专用低并发 URLSession 拉图（不和视频抢带宽）；
/// 失败按类型重试（4xx/解码失败换无 Referer，5xx/网络错同 Referer 退避，见 load），
/// 拉到的字节过 CryptoImage.decodeCover（黄果 AES 密文、海角 XOR 0x88 密文自动解密，
/// Content-Type 不看、只认字节）后同时写入内存与磁盘；失败不写缓存。
struct CoverImage: View {
    let urlString: String?
    @State private var image: UIImage?

    /// 封面专用会话：限每域 4 并发（不抢视频分片带宽）、关掉 URLCache 避免和 CoverImageCache 重复写盘。
    /// 超时给 30/60 秒：慢图床单张 TTFB 就 ~1.5 秒（javhdstream 实测），
    /// 一页 24 张在 4 并发下排 6 波，排队中的任务若按 15 秒掐断就整页
    /// 后半空白且停在当前页不自愈；封面是异步占位、滑走即取消，
    /// 等久一点只会晚填上、不会挡列表。
    private static let imageSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// 图床域名 → 站点 Referer（按站配）。
    static func referer(for url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        if host.contains("qnlycc.cn") { return "https://huangguoai.com/" }
        if host.contains("imgswipe.org") || host.contains("imgswipe.com") { return "https://onlybokep.cam/" }
        if host.isEmpty { return "https://huangguoai.com/" }
        return "https://\(host)/"
    }

    /// 容错解析模块给的封面 URL：模块漏 encodeURI 时 URL(string:) 遇
    /// 空格/非 ASCII/{}| 等字符直接 nil、整张封面空白（模块侧教训的
    /// 宿主兜底）。先修剪首尾空白、协议相对地址补 https:，原样能解
    /// 且带 scheme+host 就用原样；否则逐字百分号编码非法字符，
    /// 已有的 %XX 保留不动（防 %20 二次编码成 %2520），URL 结构字符
    /// （:/?#[]@!$&'()*+,;=-._~）不编码。相对路径（无 host）救不了，
    /// 返回 nil 显示占位——那是模块没给全地址，宿主无从猜站点域名。
    static func coverURL(from urlString: String) -> URL? {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("//") { trimmed = "https:" + trimmed }
        if let url = URL(string: trimmed), url.scheme != nil, url.host != nil {
            return url
        }
        // % 不在结构集里：合法 %XX 已在下面先行保留，剩下的野 % 编成 %25。
        let structural = Set<Character>(":/?#[]@!$&'()*+,;=-._~")
        var encoded = ""
        encoded.reserveCapacity(trimmed.count)
        let scalars = Array(trimmed.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            // 已有合法 %XX 原样保留
            if scalar == "%", i + 2 < scalars.count,
               CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains(scalars[i + 1]),
               CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains(scalars[i + 2]) {
                encoded.unicodeScalars.append(scalars[i])
                encoded.unicodeScalars.append(scalars[i + 1])
                encoded.unicodeScalars.append(scalars[i + 2])
                i += 3
                continue
            }
            if scalar.isASCII,
               CharacterSet.alphanumerics.contains(scalar) || structural.contains(Character(scalar)) {
                encoded.unicodeScalars.append(scalar)
            } else {
                for byte in String(scalar).utf8 {
                    encoded += String(format: "%%%02X", byte)
                }
            }
            i += 1
        }
        guard let url = URL(string: encoded), url.scheme != nil, url.host != nil else {
            return nil
        }
        return url
    }

    var body: some View {
        Group {
            // 16:9 由组件自身保证：占位 Color 上挂 .aspectRatio(16/9, .fit)
            // 锁定 16:9 盒子，不靠调用方兜底；原图用 .scaledToFill()（按原图
            // 固有比例等比填满）放进 overlay 居中，不压扁竖图。竖图的
            // scaledToFill 布局尺寸会高出盒子（如 96×144 vs 96×54），它后面
            // 的 .clipped() 只按自身尺寸裁、裁不掉盒子外的溢出，故去掉；
            // 溢出改由外层 .clipped()（作用在 Color 的 16:9 布局框上）裁掉。
            Color(.systemGray5)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipped()
        }
        .task(id: urlString) { await load() }
    }

    private func load() async {
        guard let urlString, !urlString.isEmpty,
              let url = Self.coverURL(from: urlString) else {
            image = nil
            return
        }
        // 1. 同步查 L1 内存：命中立即显示；未命中先把旧图清掉（cell 复用时
        // 不闪上一张图的旧封面），再走异步 L2/网络路径。
        if let mem = CoverImageCache.shared.image(for: urlString) {
            image = mem
            return
        }
        image = nil
        // 2. L2 磁盘，命中直接显示，绝不发网络请求
        if let cached = await CoverImageCache.shared.cachedImage(for: urlString) {
            if !Task.isCancelled { image = cached }
            return
        }
        // 3. 缓存均未命中：带 UA 拉图，禁用 HTTP/3 规避无节点 UDP 443 卡顿。
        // Referer 先按 referer(for:) 给（黄果/onlybokep 有专配、同域图床
        // 靠它）；但通用图床拿到的是编造的 https://<图床域名>/，既不是
        // 站点 Referer 也不是空——不少 CDN 对陌生 Referer 回 403、对
        // 无 Referer 放行（javhdstream 站方自己就给封面标
        // referrerpolicy="no-referrer"），旧代码 4xx 直接放弃、整页
        // 空白且不自愈。故 4xx（408/429 除外）或解码失败时去掉 Referer
        // 再试一次；5xx/408/429/网络错是瞬时故障，同 Referer 退避重试
        // 一次。最多 3 发、只在失败路径多发，成功路径仍是 1 发。
        // 失败不写缓存（无负缓存），滑走滑回会重新拉。
        // 解码放 Task.detached（不占主线程），解完 preparingForDisplay 预渲染。
        var referer: String? = Self.referer(for: url)
        var triedWithoutReferer = false
        var transientRetried = false
        for _ in 0..<3 {
            if Task.isCancelled { return }
            do {
                var request = URLRequest(url: url, timeoutInterval: 30)
                request.assumesHTTP3Capable = false
                request.setValue(NetConstants.iPhoneUserAgent, forHTTPHeaderField: "User-Agent")
                if let referer {
                    request.setValue(referer, forHTTPHeaderField: "Referer")
                }
                let (data, response) = try await Self.imageSession.data(for: request)
                if Task.isCancelled { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                // 2xx 全收（200/201/206 等）：Content-Type 一概不看，
                // octet-stream 的真图靠字节签名 + UIImage 解码认。
                if (200..<300).contains(status) {
                    // 解密放后台：CryptoImage.decodeCover 是 AES 解密，.task 在主线程跑，
                    // 原来直接调等于主线程解密；解完再预渲染（同一次 detached，少一次 hop）。
                    let decodedImage = await Task.detached(priority: .userInitiated) { () -> (Data, UIImage)? in
                        if let decoded = CryptoImage.decodeCover(data, urlString: urlString),
                           let img = UIImage(data: decoded) {
                            return (decoded, img.preparingForDisplay() ?? img)
                        }
                        // 签名表没覆盖的格式（新格式/怪文件头）直解兜底：
                        // UIImage 真能解才算数，错误页/密文解不出图、
                        // 不会误收；黄果 AES、海角 XOR 已在上面先走完。
                        if let img = UIImage(data: data) {
                            return (data, img.preparingForDisplay() ?? img)
                        }
                        return nil
                    }.value
                    if let (decoded, uiImage) = decodedImage {
                        CoverImageCache.shared.store(uiImage, rawDecodedData: decoded, for: urlString)
                        if !Task.isCancelled { image = uiImage }
                        return
                    }
                    // 解码失败（挑战页/截断/密文）：还有无 Referer 一发就换
                    // 着试（500ms 退避防连打），都试过就留占位。
                    if !triedWithoutReferer {
                        triedWithoutReferer = true
                        referer = nil
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                    return
                }
                if (400..<500).contains(status), status != 408, status != 429 {
                    // 4xx：多半 Referer 门或图真不存在。没试过无 Referer
                    // 就立刻换着试（确定性失败，退避没意义），试过就放弃。
                    if !triedWithoutReferer {
                        triedWithoutReferer = true
                        referer = nil
                        continue
                    }
                    return
                }
                // 5xx/408/429/非 HTTP 响应：瞬时故障，同 Referer 退避重试一次。
                if transientRetried { return }
                transientRetried = true
                try? await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                if Task.isCancelled { return }
                if transientRetried { return }
                transientRetried = true
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
}

/// 封面卡片：封面（16:9，灰底占位）+ 标题两行截断 + 收藏星标。
/// 点卡片本身由调用方包 NavigationLink；星标是独立按钮，不触发跳转。
struct VideoCard: View {
    let item: VideoItem
    let sourceId: String
    @EnvironmentObject private var favorites: FavoritesStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                CoverImage(urlString: item.coverURL)
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Button {
                    favorites.toggle(item: item, sourceId: sourceId)
                } label: {
                    Image(systemName: favorites.isFavorite(itemId: item.id, sourceId: sourceId) ? "star.fill" : "star")
                        .foregroundColor(favorites.isFavorite(itemId: item.id, sourceId: sourceId) ? .yellow : .white)
                        .padding(6)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(6)
            }

            Text(item.title)
                .font(.subheadline)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 国家框 / 列表分区的小标题。
struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 宽屏内容容器：窄屏贴边，宽屏（展开的 Duo 内屏 / 横屏）内容限宽 700pt 居中，
/// 两边不再是大黑边。只限宽、不改内容本身；配 systemGroupedBackground 底色，
/// 深色下是柔和深灰而不是纯黑空洞。
struct WideContent<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            content.frame(maxWidth: 700)
            Spacer(minLength: 0)
        }
        .background(Color(.systemGroupedBackground))
    }
}

/// 空态：标题 + 说明 + 可选操作按钮。
/// 上下 Spacer 让内容在可用高度里真正居中（原来只有 minHeight 400 顶在上方，
/// 高屏上就是黑底里一小坨）；图标和标题放大一号，窄屏也不显寒酸。
/// 在 ScrollView 这类无限高度的容器里 Spacer 会缩到 0，内容自然排布，不会撑高。
struct EmptyState: View {
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 12) {
                Image(systemName: "tray")
                    .font(.system(size: 52))
                    .foregroundColor(.secondary)
                Text(title)
                    .font(.title3)
                    .fontWeight(.semibold)
                Text(message)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                }
            }
            .padding()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 底部留白：iOS 26 的悬浮 Tab 栏盖在内容上面。窗口矮的时候（Duo 展开横屏、
        // 浮动窗口）居中后的按钮会正好落到 Tab 栏底下被盖住，留 90pt 把内容顶上去。
        .padding(.bottom, 90)
    }
}

/// 加载中：转圈 + 一行文字。
struct LoadingView: View {
    var text = "正在加载…"

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

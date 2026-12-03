import Foundation

/// MP4 moov 解析（item 14 首帧预取用）：从文件头字节里找出 moov box 的
/// 位置，并从 moov 的 stbl 里算出第一个关键帧（sync sample）所在的
/// 文件字节范围。纯函数、无网络、无状态；任何一步解析失败返回 nil，
/// 调用方按“没有 moov 信息”处理（只预取文件头，不阻塞起播）。
enum MP4MoovParser {

    /// moov box 在文件里的 [offset, offset+size)。
    /// head: 文件头一段字节（至少含 ftyp + moov 头；通常取前 64KB）。
    /// moov 可能超出 head（大 moov）：只要 box 头在头里、尺寸合法就返回
    /// 完整范围，调用方按需 Range 取完整 moov。
    /// MP4 修复 H1：moov 在文件尾时也返回——walk 到头尾时，若最后见到的
    /// box 是有限尺寸 mdat 且 fileLength 已知，返回 mdatEnd..<fileLength
    /// 作尾部候选 range（调用方取回后按 moov 自身声明的尺寸截断，见
    /// trimmedMoovBox）。size==0 的 mdat 仍回 nil（伸到 EOF，后面不可能有 moov）。
    /// 返回 nil = 头里没找到 moov（moov 在文件尾但 fileLength 未知、或头不够长、
    /// 或 box 尺寸异常）——调用方只留头，不阻塞起播。
    static func moovRange(in head: Data, fileLength: Int? = nil) -> Range<Int>? {
        // Data 下标切片的 startIndex 可能非 0（切片保留原索引基）；本文件
        // 全按 0 起算，非 0 时先拷一份归零（平时零拷贝——调用方目前传的都
        // 是 subdata/新取的 Data，startIndex 恒为 0）。
        let head = head.startIndex == 0 ? head : Data(head)
        var offset = 0
        // 最后见到的有限 mdat 的末尾（walk 到头尾时 moov 就从这里开始）。
        // F9：只在 mdat 时更新、moof 时清掉；free/skip/wide/meta 等填充/
        // 元数据 box 不清——尾部候选是“最后一个 mdat 的末尾”，填充不改变它。
        // （旧代码是“非 mdat 即清”，小 mdat + free + 卡在 64KB 边界的 moov
        // 头会把尾部候选丢掉。）
        var lastMdatEnd: Int?
        while offset <= head.count, head.count - offset >= 8 {
            var size = Int(u32(head, at: offset) ?? 0)
            let type = boxType(head, at: offset)
            var headerSize = 8
            if size == 1 {
                // 64 位 largesize。F41：UInt64 → Int 必须先验（> Int.max
                // 的 largesize 直接 trap）；offset + size 也用 checked 加法
                // ——损坏文件里 size 接近 Int.max 时 offset + size 会溢出 trap。
                guard let large = u64(head, at: offset + 8), large <= UInt64(Int.max) else { return nil }
                size = Int(large)
                headerSize = 16
            } else if size == 0 {
                // box 到文件尾：moov 不可能在头里了。
                return nil
            }
            if type == "moov" {
                guard size >= headerSize else { return nil }
                let end = offset.addingReportingOverflow(size)
                guard !end.overflow else { return nil }
                // F41：已知文件长时 moov 不能伸出文件尾（moov 超出 head 是
                // 正常的，超出文件是不可能的——损坏文件才这样）。
                if let fileLength, end.partialValue > fileLength { return nil }
                return offset..<end.partialValue
            }
            guard size >= headerSize else { return nil }
            let next = offset.addingReportingOverflow(size)
            guard !next.overflow else { return nil }
            // F9：只记最后一个 mdat 的末尾；moof（fMP4 分片）出现时清掉——
            // moof 后不可能直接跟 moov。free/skip/wide/meta 等不碰它。
            if type == "mdat" {
                lastMdatEnd = next.partialValue
            } else if type == "moof" {
                lastMdatEnd = nil
            }
            offset = next.partialValue
        }
        // MP4 修复 H1：walk 到头尾、最后是有限 mdat——moov 在文件尾。
        if let end = lastMdatEnd, let fileLength, end < fileLength {
            return end..<fileLength
        }
        return nil
    }

    /// 尾部候选 range 的 moov 本体截断（MP4 修复 H1：尾部候选
    /// mdatEnd..<fileLength 可能含 moov 后的尾部 box）：读前 4 字节 size，
    /// 类型是 moov 且尺寸合法（≥8 且 ≤ data.count）时只留前 size 字节；
    /// 否则原样返回（调用方再解析，失败即无 moov 信息）。
    static func trimmedMoovBox(_ data: Data) -> Data {
        // 同 moovRange：非 0 起始的切片先归零（见上）。
        let data = data.startIndex == 0 ? data : Data(data)
        guard data.count >= 8,
              boxType(data, at: 0) == "moov",
              let size = u32(data, at: 0),
              size >= 8, Int(size) <= data.count else { return data }
        return data.subdata(in: 0..<Int(size))
    }

    /// moov box 的 body 范围（去掉外层头）：普通 size → 8..<count；largesize
    /// （size==1）→ 16..<count；size==0（到文件尾）→ 8..<count。
    /// 输入须是含头的 moov box；不是 moov、头不完整、尺寸非法时返回 nil
    /// （调用方按无 moov 信息处理）。
    /// （ChatGPT v6 P2：videoCodec/firstKeyframeRange 原先写死从 8 开始，
    /// largesize moov 的子 box 从 16 开始，从 8 读会把 largesize 尾巴当
    /// box 头、hev1 漏判；durationSeconds 原先从 0 开始扫，第一个读到
    /// 的就是外层 moov 自身、mvhd 永远找不到。）
    /// 外层尺寸校验（ChatGPT v7）：声明尺寸须 ≥ 实际字节数——声明比数据
    /// 小（声明 box 之后还有尾巴字节）时返回 nil，绝不把 box 外的字节当
    /// moov body 解析；声明比数据大（截断头）时允许，因为探针本来就只传
    /// 64KB 截断头进来（headMoov），截断的判断交给 videoCodec 的不确定
    /// 性聚合 + stsdEntries 的“entry 必须完整落进已取字节”——截断头只有
    /// stsd entry 本身完整时才能探出 hev1，不会误报。注意不能要求声明
    /// == 实际长度，那会把所有截断头都挡掉、hev1 再也探不到。
    private static func moovBodyRange(_ moov: Data) -> Range<Int>? {
        guard moov.count >= 8, boxType(moov, at: 0) == "moov",
              let size32 = u32(moov, at: 0) else { return nil }
        if size32 == 1 {
            guard moov.count >= 16,
                  let large = u64(moov, at: 8),
                  large >= 16, large <= UInt64(Int.max),
                  large >= UInt64(moov.count) else { return nil }
            return 16..<moov.count
        }
        guard size32 == 0 || (size32 >= 8 && Int(size32) >= moov.count) else { return nil }
        return 8..<moov.count
    }

    /// 外层 moov 是否截断：声明尺寸 > 实际字节数（调用方只传了头的一部分）。
    /// size==0（到文件尾）无法判断，按不截断计——探针里 size==0 的 moov
    /// 根本到不了 videoCodec（moovRange 遇 size==0 直接回 nil）。
    /// （ChatGPT v8 X1：截断安全性的最后一块——可用字节恰好落在 box 边界
    /// 时各层遍历都报完整，不靠这个判断就看不出后面还藏着轨。）
    private static func moovTruncated(_ moov: Data) -> Bool {
        guard moov.count >= 8, boxType(moov, at: 0) == "moov",
              let size32 = u32(moov, at: 0) else { return false }
        if size32 == 1 {
            guard moov.count >= 16,
                  let large = u64(moov, at: 8) else { return false }
            return large > UInt64(moov.count)
        }
        if size32 == 0 { return false }
        return Int(size32) > moov.count
    }

    /// 文件头合理性检查（ChatGPT v5 P1-1，hev1 探针用）：首个 box 结构须合法——
    /// size ≥ 8、type 为 4 个 ASCII 字母/数字、size 不超出已取到的字节数。
    /// 挑战页/登录页/错误页（HTML 体，如 "<!DO"/"<htm"）首字节不是合法 box，
    /// 直接判假；合法 MP4（ftyp/moov/free 开头）判真。
    /// 边界：size==1（largesize）与 size==0（到文件尾）按假处理——64KB 头里
    /// 首 box 若是这两种，探针多走一次 App 传输/回 unknown 即可，不回归；
    /// 首 box 比已取字节还大的合法文件同样判假（只损失一次探针机会）。
    static func looksLikeMP4Head(_ data: Data) -> Bool {
        let data = data.startIndex == 0 ? data : Data(data)
        guard data.count >= 8,
              let size = u32(data, at: 0),
              size >= 8, Int(size) <= data.count else { return false }
        let type = boxType(data, at: 0)
        guard type.count == 4 else { return false }
        return type.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Round 2：从完整 moov 字节读 mvhd 的 timescale/duration，算视频时长（秒）。
    /// 用于自适应取回窗口的媒体码率估计（码率 = 文件总长 / 时长）。mvhd 缺失、
    /// 版本不是 0/1、timescale 为 0 或 duration 为 0 时返回 nil（调用方按
    /// “码率未知”处理，只用吞吐量定窗口）。
    static func durationSeconds(in moov: Data) -> Double? {
        // 同 moovRange：非 0 起始的切片先归零（见上）。
        let moov = moov.startIndex == 0 ? moov : Data(moov)
        guard let body = moovBodyRange(moov),
              let mvhd = childBoxes(of: moov, range: body, type: "mvhd").first,
              mvhd.count >= 4 else { return nil }
        let version = moov[mvhd.lowerBound]
        let timescale: UInt64
        let duration: UInt64
        if version == 0 {
            // v0: version/flags(4) + creation(4) + modification(4) + timescale(4) + duration(4)
            guard mvhd.count >= 20,
                  let ts = u32(moov, at: mvhd.lowerBound + 12),
                  let dur = u32(moov, at: mvhd.lowerBound + 16) else { return nil }
            timescale = UInt64(ts)
            duration = UInt64(dur)
        } else if version == 1 {
            // v1: version/flags(4) + creation(8) + modification(8) + timescale(4) + duration(8)
            guard mvhd.count >= 32,
                  let ts = u32(moov, at: mvhd.lowerBound + 20),
                  let dur = u64(moov, at: mvhd.lowerBound + 24) else { return nil }
            timescale = UInt64(ts)
            duration = dur
        } else {
            return nil
        }
        guard timescale > 0, duration > 0 else { return nil }
        return Double(duration) / Double(timescale)
    }

    /// 视频编解码 sample entry 分类（hev1 探针用，MP4VideoCodec）。
    /// 读 moov 里全部视频轨的 stsd sample entry 类型：任一视频 entry 是
    /// hev1 即判 hev1（保守——多 entry 时只查第一个会漏，见 ChatGPT/Gemini
    /// 评审）；全是 hvc1 判 hvc1，全是 avc1 判 avc1；其它组合判 other；
    /// 解析不出（无视频轨/无 stsd/表损坏）判 unknown（调用方按“没探到”
    /// 处理，回现有路由）。纯函数、无网络；stsd 提取与 stsz/stco 有无
    /// 无关（fMP4 的 stsd 仍在）；encv 不当 hev1（它是加密 entry，类型
    /// 本身不是编解码，判 other 让调用方按现有路由走）。
    enum MP4VideoCodec: Equatable {
        case avc1
        case hvc1
        case hev1
        case other(String)
        case unknown
    }

    /// moov 里全部视频轨的 stsd sample entry 分类（见 MP4VideoCodec）。
    /// 用 partialChildBoxes 走（moov 可能只取了一段——stsd 靠前时不必取
    /// 完整 moov；box 伸出缓冲时 body 按缓冲截断，仍能找到靠前的孩子）。
    /// 每条轨的 stsd 必须完整读完（parsedCount == entry_count，且每个 entry
    /// 的完整 box 落进 stsd 体内），否则该轨不计入（ChatGPT 审 bug P1-3：
    /// 截断的 stsd 不能出确定性结论，缓存了错误分类会影响后续路由）。
    /// 不确定性聚合（ChatGPT 终审 P1-1）：单条轨 fail-closed 不够，整体也
    /// 必须 fail-closed——任一轨没法完整分类（缺 mdia、hdlr 缺失/不完整、
    /// minf/stbl/stsd 缺失、entry 读不全），且没确认 hev1 时，整体回
    /// .unknown，不能拿另一条完整轨的 avc1/hvc1 当定论（截断的那条可能
    /// 就是 hev1）。明确非视频的轨（hdlr 完整且不是 vide）可安全忽略；
    /// 任一完整视频轨确认 hev1 可直接回 .hev1（软解通吃，不怕他轨是啥）。
    /// 子 box 遍历完整性（ChatGPT v5 P1-2）：任一层遍历不完整（残缺头/非法 size/
    /// 尾部余字节），未确认 hev1 时整体回 .unknown——后面可能藏着 hev1 轨。
    /// 空 stsd 须 body 恰好 8 字节才算完整（ChatGPT v5 P2-2）。
    static func videoCodec(in moov: Data) -> MP4VideoCodec {
        // 同 moovRange：非 0 起始的切片先归零（见上）。
        let moov = moov.startIndex == 0 ? moov : Data(moov)
        // moov → trak（视频轨）→ mdia → minf → stbl → stsd。
        guard let body = moovBodyRange(moov) else { return .unknown }
        var found: [String] = []
        // 有没有没法完整分类的轨（见上）。
        var uncertain = false
        // 顶层遍历不完整（残缺头/非法 size/尾部余字节）：后面可能藏着 hev1 轨，
        // 非 hev1 结论不可信（ChatGPT v5 P1-2）。已找到的轨仍照常看 hev1。
        let (traks, traksComplete) = partialChildBoxes(of: moov, range: body, type: "trak")
        if !traksComplete { uncertain = true }
        for trak in traks {
            let (mdias, mdiasComplete) = partialChildBoxes(of: moov, range: trak, type: "mdia")
            if !mdiasComplete { uncertain = true }
            guard let mdia = mdias.first else {
                uncertain = true
                continue
            }
            // hdlr 须明确说 vide 才认（缺失/不完整 = 未知，不认——ChatGPT 审 bug P1-2）。
            // false = 明确非视频轨，安全忽略；nil = 缺失/不完整，不确定。
            let video = isVideoTrackPartial(moov, mdia: mdia)
            if video == false { continue }
            guard video == true else {
                uncertain = true
                continue
            }
            let (minfs, minfsComplete) = partialChildBoxes(of: moov, range: mdia, type: "minf")
            if !minfsComplete { uncertain = true }
            guard let minf = minfs.first else {
                uncertain = true
                continue
            }
            let (stbls, stblsComplete) = partialChildBoxes(of: moov, range: minf, type: "stbl")
            if !stblsComplete { uncertain = true }
            guard let stbl = stbls.first else {
                uncertain = true
                continue
            }
            let (stsds, stsdsComplete) = partialChildBoxes(of: moov, range: stbl, type: "stsd")
            if !stsdsComplete { uncertain = true }
            guard let stsd = stsds.first else {
                uncertain = true
                continue
            }
            // stsd body：version/flags(4) + entry_count(4) + entries。
            guard stsd.count >= 8,
                  let count = u32(moov, at: stsd.lowerBound + 4) else {
                uncertain = true
                continue
            }
            // entry 数为 0：body 恰好 8 字节（version/flags + entry_count）才算
            // 完整空表，跳过该轨；带多余字节的“空表”是损坏结构（ChatGPT v5 P2-2）。
            if count == 0 {
                if stsd.count == 8 { continue }
                uncertain = true
                continue
            }
            // entry 数上限：一个 entry 至少 8 字节，超了按损坏处理。
            guard count <= 1024 else {
                uncertain = true
                continue
            }
            // 该轨的 entries：必须全部完整读完才计入（截断/损坏 → 该轨不确定）。
            guard let entries = stsdEntries(moov, stsd: stsd, count: Int(count)) else {
                uncertain = true
                continue
            }
            found.append(contentsOf: entries)
        }
        // 确认 hev1 优先（软解通吃，不怕他轨不确定）。
        if found.contains("hev1") { return .hev1 }
        // 任一轨不确定 → 非 hev1 的结论不可信（截断的那条可能是 hev1）。
        // 截断头也一样：可用字节恰好落在 box 边界时各层遍历都报完整，
        // 但声明尺寸之外的轨可能藏着 hev1——非 hev1 结论一样不可信
        // （ChatGPT v8 X1：补上这最后一块，截断安全性才算闭环）。
        if uncertain || moovTruncated(moov) { return .unknown }
        if !found.isEmpty, found.allSatisfy({ $0 == "hvc1" }) { return .hvc1 }
        if !found.isEmpty, found.allSatisfy({ $0 == "avc1" }) { return .avc1 }
        if !found.isEmpty { return .other(found.joined(separator: ",")) }
        return .unknown
    }

    /// 一条轨的 stsd sample entry 全读：返回全部 entry 类型；任一 entry
    /// 截断/损坏/越界（或 largesize 读不出）返回 nil（该轨不计入）。
    /// 每个 entry 的完整 box 必须落进 stsd 体内（且在缓冲内）。
    /// 读完 count 个 entry 后，最终 offset 必须正好落在 stsd 体末尾
    /// （ChatGPT 终审 P2-6：entry 后的多余字节是结构损坏，不能当完整 stsd）。
    private static func stsdEntries(_ data: Data, stsd: Range<Int>, count: Int) -> [String]? {
        var out: [String] = []
        var offset = stsd.lowerBound + 8
        let bodyEnd = stsd.upperBound
        for _ in 0..<count {
            // entry 头：size(4) + type(4)；largesize（size==1）再读 u64。
            guard offset <= bodyEnd, bodyEnd - offset >= 8, offset <= data.count, data.count - offset >= 8,
                  let size32 = u32(data, at: offset) else { return nil }
            var size = Int(size32)
            var headerSize = 8
            if size32 == 1 {
                guard offset <= bodyEnd, bodyEnd - offset >= 16, offset <= data.count, data.count - offset >= 16,
                      let large = u64(data, at: offset + 8),
                      large >= 16, large <= UInt64(Int.max) else { return nil }
                size = Int(large)
                headerSize = 16
            }
            guard size >= headerSize else { return nil }
            let type = boxType(data, at: offset)
            guard !type.isEmpty else { return nil }
            // 完整 box 必须落进 stsd 体内（且在缓冲内）。
            let next = offset.addingReportingOverflow(size)
            guard !next.overflow, next.partialValue > offset,
                  next.partialValue <= bodyEnd, next.partialValue <= data.count else { return nil }
            out.append(type)
            offset = next.partialValue
        }
        // 最终 offset 必须正好是体末尾（多余尾巴 = 损坏）。
        guard offset == bodyEnd else { return nil }
        return out
    }

    /// 该 trak 是不是视频轨（partial 版，三态）：mdia 下 hdlr 的 handler_type == "vide"。
    /// - true：hdlr 完整且明确是 vide。
    /// - false：hdlr 完整且明确不是 vide。
    /// - nil：hdlr 缺失或不完整（moov 截断/损坏）——未知，不认（ChatGPT 审 bug P1-2：
    ///   缺失 hdlr 不能当成视频轨的证据；探针宁可判 unknown 回 AVPlayer，也不误判）。
    private static func isVideoTrackPartial(_ data: Data, mdia: Range<Int>) -> Bool? {
        let (hdlrs, _) = partialChildBoxes(of: data, range: mdia, type: "hdlr")
        // hdlr 找到即定论，不看遍历完整性（ChatGPT v5 P1-2 的完整性只管“藏着的
        // 同类 box”：hdlr 在 mdia 开头，残缺只可能藏后面的 minf，不藏 hdlr 本身；
        // 若残缺在 hdlr 之前，hdlr 根本找不到，走下面的 nil）。
        // 注意：这里不能像 videoCodec 各层那样把不完整当不确定——头内 moov
        // 截断时 minf 必然伸出缓冲，遍历恒不完整；一刀切会把正常截断头的
        // 视频轨也判未知，hev1 再也探不到（v6 镜像 SOE-312 实测抓到的回归）。
        guard let hdlr = hdlrs.first else { return nil }
        guard hdlr.count >= 12 else { return nil }
        let handler = String(bytes: data[(hdlr.lowerBound + 8)..<(hdlr.lowerBound + 12)], encoding: .ascii) ?? ""
        return handler == "vide"
    }

    /// 部分数据里的直接子 box（moov 可能只取了一段）：容器 box 的 body
    /// 按缓冲与范围末尾截断（不要求 box 完整落进缓冲），让 stsd 这类靠前的
    /// 孩子在 moov 超大时仍能被找到；尺寸异常/越界时停住，不 trap。
    /// 与 childBoxes 的区别：childBoxes 要求 box 完整落进范围（firstKeyframeRange
    /// 要完整表），这里只找 stsd，允许 box 伸出缓冲。
    /// 返回完整性（ChatGPT v5 P1-2）：complete 为真当且仅当子 box 恰好铺满
    /// 整个范围（offset 走到 range.upperBound）。残缺头、非法 size、越界 box、
    /// box 声明 end 伸出范围、尾部余字节都会让 complete 为假——调用方
    /// （videoCodec）须把不完整遍历当不确定，不能拿已找到的轨当定论
    /// （后面可能还藏着一条 hev1 轨）。缓冲截断同样算不完整：头内 moov
    /// 没取全时 videoCodec 本来就会因 moov 门限走补取，不回归。
    private static func partialChildBoxes(of data: Data, range: Range<Int>, type: String? = nil) -> (boxes: [Range<Int>], complete: Bool) {
        var out: [Range<Int>] = []
        var offset = range.lowerBound
        while offset <= range.upperBound, range.upperBound - offset >= 8, offset <= data.count, data.count - offset >= 8 {
            var size = Int(u32(data, at: offset) ?? 0)
            var headerSize = 8
            if size == 1 {
                guard let large = u64(data, at: offset + 8),
                      large <= UInt64(Int.max),
                      range.upperBound - offset >= 16 else { break }
                size = Int(large)
                headerSize = 16
            } else if size == 0 {
                size = range.upperBound - offset
            }
            guard size >= headerSize else { break }
            let end = offset.addingReportingOverflow(size)
            guard !end.overflow else { break }
            // body 按缓冲与范围末尾截断（box 可伸出缓冲，body 只取已有的部分）。
            let bodyEnd = min(min(end.partialValue, data.count), range.upperBound)
            let bodyStart = offset + headerSize
            guard bodyEnd >= bodyStart else { break }
            let t = boxType(data, at: offset)
            if type == nil || t == type {
                out.append(bodyStart..<bodyEnd)
            }
            // 下一个 box 从声明的 end 起（不是截断的 bodyEnd）——
            // 声明 end 伸出缓冲时，循环条件会停住。
            offset = end.partialValue
        }
        return (out, offset == range.upperBound)
    }

    /// 尾部后缀里的 moov box 定位（MP4 修复 H1 回退：head walk 推不出
    /// range 时用——mdat size==0 / 多 mdat / fMP4 / 非法边界）。
    /// suffix: 文件尾一段字节；suffixStart: 它在文件里的起始偏移；
    /// fileLength: 文件总长。扫 "moov" box 头，返回 moov 的文件范围；
    /// 找不到返回 nil。
    /// F11：候选须过 validatedMoovRange（内含 mvhd 或 trak 子 box 才认）——
    /// 媒体数据里偶然撞上 "moov" 四字节时，尺寸校验挡不掉的余量由它挡；
    /// 假候选一旦接受会停掉 4MB→8MB 的渐进、还会把假 range 推进缓存。
    static func moovRangeFromTailSuffix(_ suffix: Data, suffixStart: Int, fileLength: Int) -> Range<Int>? {
        // 同 moovRange：非 0 起始的切片先归零（见上）。
        let suffix = suffix.startIndex == 0 ? suffix : Data(suffix)
        guard suffix.count >= 8, suffixStart >= 0, fileLength > suffixStart else { return nil }
        // "moov" 类型字段至少从偏移 4 起（前面 4 字节是 box 尺寸）。
        var q = 4
        while q <= suffix.count, suffix.count - q >= 4 {
            if boxType(suffix, at: q - 4) == "moov" {
                let (boxStart, startOverflow) = suffixStart.addingReportingOverflow(q - 4)
                guard !startOverflow else { return nil }
                if let range = validatedMoovRange(suffix, boxStart: boxStart, suffixStart: suffixStart, fileLength: fileLength) {
                    return range
                }
            }
            q += 1
        }
        return nil
    }

    /// 候选 moov 校验（F11）：返回校验过的 moov 文件范围，nil = 不是真 moov。
    /// 要求内含 mvhd 或 trak 子 box（mvhd 是 moov 的第一个子 box，trak 随后）；
    /// largesize（size==1）读 u64 真实尺寸，不再按 1 字节算。
    private static func validatedMoovRange(_ suffix: Data, boxStart: Int, suffixStart: Int, fileLength: Int) -> Range<Int>? {
        let local = boxStart - suffixStart
        guard local >= 0, local <= suffix.count, suffix.count - local >= 8 else { return nil }
        var size = Int(u32(suffix, at: local) ?? 0)
        var headerSize = 8
        if size == 1 {
            guard let large = u64(suffix, at: local + 8),
                  large <= UInt64(Int.max), large >= 16 else { return nil }
            size = Int(large)
            headerSize = 16
        }
        guard size >= headerSize else { return nil }
        let (end, overflow) = boxStart.addingReportingOverflow(size)
        guard !overflow, end > boxStart, end <= fileLength else { return nil }
        let bodyStart = local + headerSize
        let bodyEnd = local + size
        guard bodyEnd <= suffix.count, bodyEnd > bodyStart else { return nil }
        guard !childBoxes(of: suffix, range: bodyStart..<bodyEnd, type: "mvhd").isEmpty
            || !childBoxes(of: suffix, range: bodyStart..<bodyEnd, type: "trak").isEmpty else { return nil }
        return boxStart..<end
    }

    /// moov box 内第一个关键帧样本的文件字节范围。
    /// moov: moov box 的完整字节（含 box 头）。
    /// fileLength: 已知文件总长时传（头响应的 Content-Length / Content-Range；
    /// 不知道就传 nil，跳过文件长校验）。已知时样本范围必须落在文件内。
    /// 返回 nil = 解析失败（无视频轨/无 stbl/表损坏）——调用方只预取 moov，
    /// 不阻塞起播。无 stss 的轨全是关键帧，取第 1 个样本。
    static func firstKeyframeRange(in moov: Data, fileLength: Int? = nil) -> Range<Int>? {
        // 同 moovRange：非 0 起始的切片先归零（见上）。
        let moov = moov.startIndex == 0 ? moov : Data(moov)
        // moov 不足 8 字节时 8..<moov.count 会 trap——先挡掉。
        guard let body = moovBodyRange(moov) else { return nil }
        // moov → trak（视频轨）→ mdia → minf → stbl。
        for trak in childBoxes(of: moov, range: body, type: "trak") {
            guard let mdia = childBoxes(of: moov, range: trak, type: "mdia").first else { continue }
            guard isVideoTrack(moov, mdia: mdia) else { continue }
            guard let minf = childBoxes(of: moov, range: mdia, type: "minf").first,
                  let stbl = childBoxes(of: moov, range: minf, type: "stbl").first else { continue }
            return firstKeyframeRange(in: moov, stbl: stbl, fileLength: fileLength)
        }
        return nil
    }

    // MARK: - stbl 解析

    private static func firstKeyframeRange(in data: Data, stbl: Range<Int>, fileLength: Int? = nil) -> Range<Int>? {
        let stss = childBoxes(of: data, range: stbl, type: "stss").first
        let stsz = childBoxes(of: data, range: stbl, type: "stsz").first
        let stsc = childBoxes(of: data, range: stbl, type: "stsc").first
        let stco = childBoxes(of: data, range: stbl, type: "stco").first
        let co64 = childBoxes(of: data, range: stbl, type: "co64").first
        guard let stsz, let stsc else { return nil }
        guard let chunkOffsets = chunkOffsets(in: data, stco: stco, co64: co64),
              !chunkOffsets.isEmpty else { return nil }
        // F41：已知文件长时所有 chunk 偏移必须落在文件内（chunk 偏移是文件
        // 偏移，指向文件外的就是损坏表；不等算出样本范围再挡）。
        if let fileLength {
            guard chunkOffsets.allSatisfy({ $0 >= 0 && $0 < fileLength }) else { return nil }
        }
        // 首个关键帧样本号（1-based）：stss 首条；无 stss = 全是关键帧，取 1。
        var firstKeySample = 1
        if let stss {
            guard let first = entryU32(in: data, range: stss, entryIndex: 0) else { return nil }
            firstKeySample = Int(first)
        }
        guard firstKeySample >= 1 else { return nil }
        // 样本尺寸表。
        guard let sampleSizes = sampleSizes(in: data, stsz: stsz) else { return nil }
        guard firstKeySample <= sampleSizes.count else { return nil }
        // 样本 → chunk（stsc）。
        guard let entries = sampleToChunkEntries(in: data, stsc: stsc),
              !entries.isEmpty else { return nil }
        var sampleCursor = 1 // 当前 entry 覆盖的首个样本号
        for i in entries.indices {
            let entry = entries[i]
            let nextFirst = (i + 1 < entries.count) ? entries[i + 1].firstChunk : chunkOffsets.count + 1
            let chunkCount = nextFirst - entry.firstChunk
            guard chunkCount > 0, entry.samplesPerChunk > 0 else { return nil }
            // F41：chunkCount 与 samplesPerChunk 都来自 u32（各 ≤ 42 亿），
            // 相乘可超 Int.max——checked 乘法，溢出按损坏处理。
            let mul = chunkCount.multipliedReportingOverflow(by: entry.samplesPerChunk)
            guard !mul.overflow else { return nil }
            let samplesInEntry = mul.partialValue
            let cursorEnd = sampleCursor.addingReportingOverflow(samplesInEntry)
            guard !cursorEnd.overflow else { return nil }
            if firstKeySample < cursorEnd.partialValue {
                let offsetInEntry = firstKeySample - sampleCursor
                let chunkIndex = entry.firstChunk + offsetInEntry / entry.samplesPerChunk
                let sampleIndexInChunk = offsetInEntry % entry.samplesPerChunk
                guard chunkIndex >= 1, chunkIndex <= chunkOffsets.count else { return nil }
                // 该 chunk 的首个样本号。
                let chunkMul = (chunkIndex - entry.firstChunk).multipliedReportingOverflow(by: entry.samplesPerChunk)
                guard !chunkMul.overflow else { return nil }
                let firstSample = sampleCursor.addingReportingOverflow(chunkMul.partialValue)
                guard !firstSample.overflow else { return nil }
                let firstSampleOfChunk = firstSample.partialValue
                let lastSample = firstSampleOfChunk.addingReportingOverflow(sampleIndexInChunk)
                guard firstSampleOfChunk >= 1,
                      !lastSample.overflow, lastSample.partialValue <= sampleSizes.count else { return nil }
                var sampleOffset = chunkOffsets[chunkIndex - 1]
                for s in 0..<sampleIndexInChunk {
                    let add = sampleOffset.addingReportingOverflow(sampleSizes[firstSampleOfChunk - 1 + s])
                    guard !add.overflow else { return nil }
                    sampleOffset = add.partialValue
                }
                let sampleSize = sampleSizes[firstKeySample - 1]
                guard sampleSize > 0 else { return nil }
                let sampleEnd = sampleOffset.addingReportingOverflow(sampleSize)
                guard !sampleEnd.overflow else { return nil }
                // F41：已知文件长时样本范围必须落在文件内。
                if let fileLength, sampleEnd.partialValue > fileLength { return nil }
                return sampleOffset..<sampleEnd.partialValue
            }
            let nextCursor = sampleCursor.addingReportingOverflow(samplesInEntry)
            guard !nextCursor.overflow else { return nil }
            sampleCursor = nextCursor.partialValue
        }
        return nil
    }

    /// 该 trak 是不是视频轨：mdia 下 hdlr 的 handler_type == "vide"。
    /// hdlr 缺失时认这条轨（极少数 muxer 省 hdlr；stbl 解析失败会再挡一次）。
    private static func isVideoTrack(_ data: Data, mdia: Range<Int>) -> Bool {
        guard let hdlr = childBoxes(of: data, range: mdia, type: "hdlr").first else { return true }
        // hdlr body：version/flags(4) + pre_defined(4) + handler_type(4)。
        guard hdlr.count >= 12 else { return false }
        let handler = String(bytes: data[(hdlr.lowerBound + 8)..<(hdlr.lowerBound + 12)], encoding: .ascii) ?? ""
        return handler == "vide"
    }

    /// stsz 样本尺寸表（定长时全表同值；变长时逐项读）。
    /// 样本数上限 200 万——超了按损坏处理（不为损坏文件分配巨表）。
    private static func sampleSizes(in data: Data, stsz: Range<Int>) -> [Int]? {
        guard stsz.count >= 12,
              let fixed = u32(data, at: stsz.lowerBound + 4),
              let count = u32(data, at: stsz.lowerBound + 8),
              count > 0, count <= 2_000_000 else { return nil }
        if fixed != 0 { return Array(repeating: Int(fixed), count: Int(count)) }
        guard stsz.count >= 12 + Int(count) * 4 else { return nil }
        var out: [Int] = []
        out.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            guard let size = u32(data, at: stsz.lowerBound + 12 + i * 4) else { return nil }
            out.append(Int(size))
        }
        return out
    }

    /// chunk 偏移表：stco（32 位）或 co64（64 位），有其一即可。
    /// 表长上限 200 万（F41，与 stsz 同款——超了按损坏处理，不为损坏
    /// 文件分配巨表）。
    private static func chunkOffsets(in data: Data, stco: Range<Int>?, co64: Range<Int>?) -> [Int]? {
        if let stco {
            guard stco.count >= 8,
                  let count = u32(data, at: stco.lowerBound + 4),
                  count > 0, count <= 2_000_000, stco.count >= 8 + Int(count) * 4 else { return nil }
            var out: [Int] = []
            out.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                guard let offset = u32(data, at: stco.lowerBound + 8 + i * 4) else { return nil }
                out.append(Int(offset))
            }
            return out
        }
        guard let co64,
              co64.count >= 8,
              let count = u32(data, at: co64.lowerBound + 4),
              count > 0, count <= 2_000_000, co64.count >= 8 + Int(count) * 8 else { return nil }
        var out: [Int] = []
        out.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            // F41：co64 是 UInt64，> Int.max 的偏移直接 trap——先验再转。
            guard let offset = u64(data, at: co64.lowerBound + 8 + i * 8),
                  offset <= UInt64(Int.max) else { return nil }
            out.append(Int(offset))
        }
        return out
    }

    /// stsc 样本→chunk 表：每项（first_chunk, samples_per_chunk, sample_description_index）。
    /// 表长上限 200 万（F41，与 stsz 同款）。表项必须严格递增（first_chunk
    /// 是 1-based 的 chunk 号，按 chunk 顺序排）且 samples_per_chunk ≥ 1——
    /// 乱序/0 起始/0 样本的表是损坏表（旧代码在循环里算 chunkCount ≤ 0
    /// 才挡，提前挡更干净，且不改变任何合法文件的结果）。
    private static func sampleToChunkEntries(in data: Data, stsc: Range<Int>) -> [(firstChunk: Int, samplesPerChunk: Int)]? {
        guard stsc.count >= 8,
              let count = u32(data, at: stsc.lowerBound + 4),
              count > 0, count <= 2_000_000, stsc.count >= 8 + Int(count) * 12 else { return nil }
        var out: [(firstChunk: Int, samplesPerChunk: Int)] = []
        out.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            let base = stsc.lowerBound + 8 + i * 12
            guard let firstChunk = u32(data, at: base),
                  let samplesPerChunk = u32(data, at: base + 4),
                  firstChunk >= 1, samplesPerChunk >= 1,
                  out.isEmpty || Int(firstChunk) > out[out.count - 1].firstChunk else { return nil }
            out.append((Int(firstChunk), Int(samplesPerChunk)))
        }
        return out
    }

    /// version/flags(4) + entry_count(4) + 定长条目表的第 entryIndex 项（4 字节）。
    private static func entryU32(in data: Data, range: Range<Int>, entryIndex: Int) -> UInt32? {
        guard range.count >= 8,
              let count = u32(data, at: range.lowerBound + 4),
              entryIndex >= 0, entryIndex < Int(count) else { return nil }
        return u32(data, at: range.lowerBound + 8 + entryIndex * 4)
    }

    // MARK: - box 遍历与读写

    /// 某范围内的直接子 box（返回 body 范围，不含 8/16 字节头；type 为 nil 时全返）。
    /// 尺寸异常/越界时停住（返回已扫到的），不 trap。
    private static func childBoxes(of data: Data, range: Range<Int>, type: String? = nil) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var offset = range.lowerBound
        while offset <= range.upperBound, range.upperBound - offset >= 8, offset <= data.count, data.count - offset >= 8 {
            var size = Int(u32(data, at: offset) ?? 0)
            var headerSize = 8
            if size == 1 {
                // F41：largesize 同 moovRange——先验 UInt64 ≤ Int.max 再转，
                // offset + size 用 checked 加法。
                guard let large = u64(data, at: offset + 8),
                      large <= UInt64(Int.max),
                      range.upperBound - offset >= 16 else { break }
                size = Int(large)
                headerSize = 16
            } else if size == 0 {
                // box 到父范围尾。
                size = range.upperBound - offset
            }
            guard size >= headerSize else { break }
            let end = offset.addingReportingOverflow(size)
            guard !end.overflow,
                  end.partialValue <= data.count,
                  end.partialValue <= range.upperBound else { break }
            let t = boxType(data, at: offset)
            if type == nil || t == type {
                out.append((offset + headerSize)..<end.partialValue)
            }
            offset = end.partialValue
        }
        return out
    }

    private static func boxType(_ data: Data, at offset: Int) -> String {
        guard offset >= 0, offset <= data.count, data.count - offset >= 8 else { return "" }
        return String(bytes: data[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? ""
    }

    /// 大端读 4 字节（手动拼字节，不依赖对齐；越界返回 nil）。
    private static func u32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset <= data.count, data.count - offset >= 4 else { return nil }
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    /// 大端读 8 字节（手动拼字节，不依赖对齐；越界返回 nil）。
    private static func u64(_ data: Data, at offset: Int) -> UInt64? {
        guard offset >= 0, offset <= data.count, data.count - offset >= 8 else { return nil }
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return value
    }
}

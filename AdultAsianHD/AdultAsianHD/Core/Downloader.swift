import Foundation

/// 下载任务状态
enum DownloadState: String {
    case downloading
    case completed
    case failed
}

/// 一条下载任务
struct DownloadTask: Identifiable {
    let id: UUID
    let title: String
    var progress: Double
    var state: DownloadState
    var fileURL: URL?
    var errorMessage: String?

    /// 界面层用的中文状态文案（MyView 直接读 task.status）。
    var status: String {
        switch state {
        case .downloading: return "下载中"
        case .completed: return "已完成"
        case .failed: return errorMessage ?? "下载失败"
        }
    }
}

/// HLS / MP4 下载到 Documents/Downloads/。
/// 不限 Wi-Fi（不设 allowsCellularAccess = false，移动数据也能下）；
/// 能下就做、不能下就不做、不强求——失败留中文错误信息。
@MainActor
final class Downloader: ObservableObject {
    /// 进程级单例：插件 UI 关闭重开不丢下载任务列表；独立 App 同样用它。
    static let shared = Downloader()

    @Published private(set) var tasks: [DownloadTask] = []

    private let fileManager = FileManager.default

    /// 在途下载句柄登记（item 9）：taskId → 该任务的 DownloadRaceBox。
    /// delete() 用它取消在途 MP4 下载（box.finish(cancelTask: true) 同步取消
    /// 底层 URLSessionDownloadTask）；任务结束时 downloadOnce 的 defer 注销。
    /// HLS 没有底层 downloadTask：取消靠取消墓碑（见 cancelledTaskIds），
    /// 分片循环每次取分片前查墓碑，取消后不再拉新分片。
    private var inFlightBoxes: [UUID: DownloadRaceBox] = [:]
    /// 在途 HLS 取数取消句柄（F43）：taskId → 取消当前那一次 fetch 的闭包。
    /// delete() 调它取消在途的 DiagnosticHTTPClient.data() 请求（播单/init/
    /// 分片任一在途），不必等它 30 秒预算跑完；墓碑仍在，作第二道防线
    /// （取消与取数竞速时）。取数结束（正常/失败/取消）时 defer 注销。
    private var inFlightHLSCancels: [UUID: () -> Void] = [:]
    /// 已取消的任务 id 墓碑（item 9）：delete() 写入；下载完成路径（MP4 落盘后 /
    /// HLS 拼完后）查到墓碑就删文件、不标完成；外层函数退出时 defer 清掉，
    /// 不长期占内存。墓碑只防“取消与落盘竞速”的窗口，不当永久黑名单。
    private var cancelledTaskIds: Set<UUID> = []

    private var downloadsDirectory: URL {
        let documents = XiaoShiPinEnv.documentsRoot
        let dir = documents.appendingPathComponent("Downloads", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 下载请求头（F42，与播放同款构造）

    /// 下载用的请求头：与播放的 interceptedHeaders（Playback.swift）同款
    /// 构造——iPhone UA + Referer（线 referer，缺失时用帖页 itemLink 兜底）
    /// + Cookie（line.cookie），再与模块自定义头合并（模块的为准，
    /// NetConstants.mergeHeaders 大小写不敏感合并）。
    /// 旧的下载调用点只拼 line.headers + line.referer：缺 line.cookie（凭据头
    /// 没带去，要 Cookie 的站下不下来），且没帖页兜底。调用方改成调这个
    /// helper 即可（DetailView.downloadCurrent 不在本轮文件内，跟进见
    /// 报告；helper 本身已就绪，行为与播放的头完全一致）。
    /// 纯函数，不碰任何状态——nonisolated，任何执行上下文都能调。
    nonisolated static func downloadHeaders(for line: PlayLine, itemLink: String?) -> [String: String] {
        var base: [String: String] = ["User-Agent": NetConstants.iPhoneUserAgent]
        if let referer = line.referer, !referer.isEmpty {
            base["Referer"] = referer
        } else if let referer = itemLink, !referer.isEmpty {
            base["Referer"] = referer
        }
        if let cookie = line.cookie, !cookie.isEmpty {
            base["Cookie"] = cookie
        }
        return NetConstants.mergeHeaders(base: base, overrides: line.headers ?? [:])
    }

    /// 按目标 URL 派生下载请求头（C-P1d）：Cookie / Authorization 是凭据头，
    /// 只发给播单原站（downloadHLS 的入站 URL 那个 host）；播单里指到的
    /// 其它 host（分片/变体播单常在别的 CDN 上）只拿 Referer/UA 与其它
    /// 模块头。line.cookie 是请求头字符串、没有 domain/path 元数据，
    /// “匹配”只能按原站 host 认（精确 host，不含子域——没有元数据支撑
    /// 放宽到子域）；放宽等于把凭据交给播单内容指定的任意 host。
    /// 播放时分片本来就不带凭据（AVPlayer 直接拉，拦截器只管播单/key），
    /// 所以收紧不影响能播的站下不下来。
    /// 其余模块头（Referer 等）原样透传：播单来自模块自己信任的源，
    /// Referer 是 CDN 常要的校验项；凭据类只认 Cookie / Authorization。
    /// 纯函数，不碰任何状态——nonisolated。
    nonisolated static func scopedHeaders(_ headers: [String: String]?, for target: URL, origin: URL) -> [String: String]? {
        guard let headers, !headers.isEmpty else { return headers }
        guard target.host?.lowercased() != origin.host?.lowercased() else { return headers }
        var scoped = headers
        for key in headers.keys where key.lowercased() == "cookie" || key.lowercased() == "authorization" {
            scoped.removeValue(forKey: key)
        }
        return scoped
    }

    // MARK: - HLS：抓 m3u8，分片逐个下载拼成单个文件

    /// 登记一次在途取数并等它（F43）：delete() 取消登记的句柄即取消这次
    /// 取数；外层任务取消时也取消内层任务（withTaskCancellationHandler）。
    /// 注册与等它之间没有挂起点（都在 MainActor 上同步跑完），delete()
    /// 不会卡进“任务已建、句柄未登记”的窗口。
    private func awaitCancellable<T>(id: UUID, task: Task<T, Error>) async throws -> T {
        inFlightHLSCancels[id] = { task.cancel() }
        defer { inFlightHLSCancels.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// post-await 屏障（C-F43）：每次 awaitCancellable 回来后、解析/写盘/发下一个
    /// 请求之前都查一次——取消与取数竞速时，取数可能恰好在取消前完成并返回数据，
    /// 不查就直接写盘了。Task 取消与墓碑双查：外层任务取消走前者，delete() 走后者。
    private func checkNotCancelled(id: UUID) throws {
        try Task.checkCancellation()
        guard !cancelledTaskIds.contains(id) else { throw CancellationError() }
    }

    /// 抓 m3u8，解析分片 URL（相对转绝对），逐个下载拼成单个 .ts（或 .mp4）存到
    /// Documents/Downloads/。进度按已下载分片数算；失败留错误信息。
    /// fMP4（分片是 .m4s）要先写 #EXT-X-MAP 的 init.mp4，再拼分片，拼出来是可播的 .mp4；
    /// .ts 分片直接拼成 .ts。
    /// headers（item 9）：模块给的头（Referer 等），播单/分片/init 全程带上。
    func downloadHLS(_ url: URL, title: String, headers: [String: String]? = nil) async {
        let id = UUID()
        tasks.append(DownloadTask(id: id, title: title, progress: 0, state: .downloading, fileURL: nil, errorMessage: nil))
        // item 9：取消墓碑在本函数退出时清掉（见 cancelledTaskIds）。
        defer { cancelledTaskIds.remove(id) }
        // destURL 放 do 外面：失败时 catch 里要删残文件（P1-8）。
        var destURL: URL?
        do {
            // F43：播单取数也在途可取消（delete() 取消在途的那一次 fetch）。
            let (playlistURL, playlistText) = try await awaitCancellable(id: id, task: Task { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.resolveMediaPlaylist(from: url, headers: headers)
            })
            // C-F43：post-await 屏障——取数恰好在取消前完成时，不解析、不建文件。
            try checkNotCancelled(id: id)
            let (segments, initURL) = try parsePlaylist(playlistURL, text: playlistText)
            guard !segments.isEmpty else {
                throw DownloadError.emptyPlaylist
            }
            let isFMP4 = segments.first?.pathExtension.lowercased() == "m4s"
            let ext = isFMP4 ? "mp4" : "ts"
            let dest = uniqueFileURL(for: title, ext: ext)
            destURL = dest
            _ = fileManager.createFile(atPath: dest.path, contents: nil)
            let handle = try FileHandle(forWritingTo: dest)
            defer { try? handle.close() }
            var done = 0
            if let initURL {
                // C-P1d：init 分片按目标 URL 派生头——跨站时不带凭据头。
                // 6.2：原站按重定向后的媒体播单 URL 认（playlistURL），分片按它解析，
                // 入口 url 302 到别的 host 时凭据不能跟着入口走。
                let initData = try await awaitCancellable(id: id, task: Task { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.fetchData(from: initURL, headers: Self.scopedHeaders(headers, for: initURL, origin: playlistURL))
                })
                // C-F43：post-await 屏障——取数恰好在取消前完成时，不写盘。
                try checkNotCancelled(id: id)
                try handle.write(contentsOf: initData)
            }
            for segment in segments {
                // item 9：在途取消——delete() 置了墓碑就停，不再拉新分片；
                // 已在途的那一次 fetchData 回来后循环顶也会查到墓碑。
                // F43：delete() 还会直接取消在途的那一次 fetch（见
                // awaitCancellable），不必等它 30 秒预算跑完。
                guard !cancelledTaskIds.contains(id) else { throw CancellationError() }
                // C-P1d：分片按目标 URL 派生头——跨站时不带凭据头。
                // 6.2：原站按重定向后的媒体播单 URL 认（playlistURL），与 :167 同理。
                let data = try await awaitCancellable(id: id, task: Task { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.fetchData(from: segment, headers: Self.scopedHeaders(headers, for: segment, origin: playlistURL))
                })
                // C-F43：post-await 屏障——取数恰好在取消前完成时，不写盘；
                // 下一次循环顶的墓碑检查拦不住本次写盘（写在检查之前）。
                try checkNotCancelled(id: id)
                try handle.write(contentsOf: data)
                done += 1
                updateTask(id: id) { $0.progress = Double(done) / Double(segments.count) }
            }
            // item 9：取消与拼完竞速——最后一片下完、标完成前又被删了，
            // 文件不能留（UI 条目已由 delete() 摘掉，updateTask 会是 no-op，
            // 但文件会成孤儿）。
            if cancelledTaskIds.contains(id) {
                try? fileManager.removeItem(at: dest)
                return
            }
            updateTask(id: id) {
                $0.progress = 1
                $0.state = .completed
                $0.fileURL = destURL
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateTask(id: id) {
                $0.state = .failed
                $0.errorMessage = message
            }
            // 失败不留残文件（P1-8）：分片已拼了一半的 destURL 删掉。
            // （defer 已先关了 FileHandle，删文件是安全的。）
            if let destURL {
                try? fileManager.removeItem(at: destURL)
            }
        }
    }

    /// 如果给的是 master 播单（含 #EXT-X-STREAM-INF），跟一层 variant（取最大码率），
    /// 拿到真正的媒体播单；本身就是媒体播单的直接返回。
    /// 返回媒体播单最终 URL + 已取到的播单文本：媒体播单只 GET 一次（P1-8），
    /// 文本直接复用，不再由 parsePlaylist 重取一次；相对地址一律按重定向后
    /// 的最终 URL 解析，不按原始 URL。
    private func resolveMediaPlaylist(from url: URL, headers: [String: String]? = nil) async throws -> (url: URL, text: String) {
        let (finalURL, text) = try await fetchTextAndFinalURL(from: url, headers: headers)
        guard text.contains("#EXTM3U") else { throw DownloadError.notPlaylist }
        let variants = parseVariants(text, base: finalURL)
        guard let best = variants.max(by: { $0.bandwidth < $1.bandwidth }) else {
            return (finalURL, text)
        }
        // C-P1d：变体播单按目标 URL 派生头——跨站时不带凭据头。
        // 6.2：原站按 master 取回后的最终 URL 认（finalURL），变体地址按它解析，
        // 入口 url 302 到别的 host 时凭据不能跟着入口走。
        return try await fetchTextAndFinalURL(from: best.url, headers: Self.scopedHeaders(headers, for: best.url, origin: finalURL))
    }

    private func parseVariants(_ text: String, base: URL) -> [(bandwidth: Int, url: URL)] {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var out: [(bandwidth: Int, url: URL)] = []
        var pendingBandwidth = 0
        var pending = false
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBandwidth = bandwidth(from: line)
                pending = true
            } else if pending, !line.isEmpty, !line.hasPrefix("#") {
                if let resolved = URL(string: line, relativeTo: base)?.absoluteURL {
                    out.append((bandwidth: pendingBandwidth, url: resolved))
                }
                pending = false
            }
        }
        return out
    }

    private func bandwidth(from line: String) -> Int {
        guard let range = line.range(of: "BANDWIDTH=") else { return 0 }
        let digits = line[range.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits) ?? 0
    }

    /// 解析媒体播单：#EXT-X-MAP 的 init 地址 + 所有分片地址（相对转绝对）。
    /// AES-128 / SAMPLE-AES 加密的播单直接 throw（下不了，明说，不硬拼）。
    /// #EXT-X-BYTERANGE 的播单也 throw：分片是同一文件的字节范围，
    /// 不能按“每行一个独立分片 URL”逐个全量下载拼合。
    /// 文本由调用方一次取好传进来，不再自己重取（P1-8：媒体播单双 GET）；
    /// 相对地址按传入的最终 URL（已跟完重定向）解析。
    private func parsePlaylist(_ url: URL, text: String) throws -> (segments: [URL], initURL: URL?) {
        guard text.contains("#EXTM3U") else { throw DownloadError.notPlaylist }
        if text.contains("#EXT-X-KEY")
            && (text.contains("METHOD=AES-128") || text.contains("METHOD=SAMPLE-AES")) {
            throw DownloadError.encrypted
        }
        if text.contains("#EXT-X-BYTERANGE") {
            throw DownloadError.unsupported("这个播单用了分片字节范围（BYTERANGE），暂不支持下载")
        }
        var initURL: URL?
        var segments: [URL] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = quotedURI(from: line),
                   let resolved = URL(string: uri, relativeTo: url)?.absoluteURL {
                    initURL = resolved
                }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let resolved = URL(string: line, relativeTo: url)?.absoluteURL {
                    segments.append(resolved)
                }
            }
        }
        return (segments, initURL)
    }

    private func quotedURI(from line: String) -> String? {
        guard let start = line.range(of: "URI=\"") else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    // MARK: - MP4：直接下载，系统级断点续传

    /// URLSession 直接下载到 Documents/Downloads/。
    /// 断点续传靠系统：下载失败时 URLSession 会在 error 里给 resumeData，
    /// 用它重试一次（Range 续传）；重试也失败就报失败。
    /// headers（item 9）：模块给的头（Referer 等），经 downloadOnce 放请求上。
    func downloadMP4(_ url: URL, title: String, headers: [String: String]? = nil) async {
        let id = UUID()
        tasks.append(DownloadTask(id: id, title: title, progress: 0, state: .downloading, fileURL: nil, errorMessage: nil))
        // item 9：取消墓碑在本函数退出时清掉（见 cancelledTaskIds）。
        defer { cancelledTaskIds.remove(id) }
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
        let destURL = uniqueFileURL(for: title, ext: ext)
        do {
            // P0-4：落盘已在 downloadOnce 的 completion handler 返回前同步完成
            //（见 finishDownload），这里拿到的就是最终地址，不再 await 返回后
            // 才 moveItem——临时文件那时可能已被系统删掉。
            let finalURL = try await downloadFileWithResume(from: url, taskId: id, destURL: destURL, headers: headers)
            // item 9：取消与落盘竞速——delete() 已置墓碑时文件不能留
            //（UI 条目已摘，updateTask 会是 no-op，但文件会成孤儿）。
            if cancelledTaskIds.contains(id) {
                try? fileManager.removeItem(at: finalURL)
                return
            }
            updateTask(id: id) {
                $0.progress = 1
                $0.state = .completed
                $0.fileURL = finalURL
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateTask(id: id) {
                $0.state = .failed
                $0.errorMessage = message
            }
        }
    }

    private func downloadFileWithResume(from url: URL, taskId: UUID, destURL: URL, headers: [String: String]? = nil) async throws -> URL {
        var resumeData: Data?
        var lastError: Error?
        for _ in 0..<2 { // 最多下两次：第一次 + 一次 resume 重试
            do {
                return try await downloadOnce(from: url, resumeData: resumeData, taskId: taskId, destURL: destURL, headers: headers)
            } catch let failure as ResumeFailure {
                if let data = failure.resumeData {
                    resumeData = data
                    lastError = failure.underlying
                    continue
                }
                throw failure.underlying
            }
        }
        throw lastError ?? DownloadError.network("下载失败")
    }

    /// 一次 downloadTask。进度用 task.progress 的 KVO（fractionCompleted），
    /// 观察者由完成盒持有、完成/取消时释放；取消经 withTaskCancellationHandler
    /// 同步取消底层任务（P0-5：旧实现用可变 var timer，被 @Sendable 的完成回调
    /// 捕获并跨线程读写，是数据竞争 + Swift 6 硬编译错，且取消停不掉任务）。
    private func downloadOnce(from url: URL, resumeData: Data?, taskId: UUID, destURL: URL, headers: [String: String]? = nil) async throws -> URL {
        let box = DownloadRaceBox()
        // item 9：在途句柄登记——delete() 用它取消底层 downloadTask；
        // 本函数退出（成功/失败/取消任一路径）时 defer 注销。
        inFlightBoxes[taskId] = box
        defer { inFlightBoxes.removeValue(forKey: taskId) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                // 父任务在进 continuation 前已被取消时 onCancel 先跑、盒子已 finish，
                // installContinuation 返回 false 并已把 pending 结果补恢复——
                // 直接返回，什么都不创建（同 NetworkDiagnostics.URLSessionRaceBox 的 F25）。
                guard box.installContinuation(continuation) else { return }
                let finish: (URL?, URLResponse?, Error?) -> Void = { location, response, error in
                    Self.finishDownload(location: location, response: response, error: error, destURL: destURL, box: box)
                }
                let task: URLSessionDownloadTask
                if let resumeData {
                    task = URLSession.shared.downloadTask(withResumeData: resumeData, completionHandler: finish)
                } else {
                    // MP4 直下也带 iPhone UA（P1-8；与 fetchData 同款）：
                    // 部分 CDN 拒默认 UA。item 9：模块给的头（Referer 等）
                    // 经 downloadMP4(headers:) 传进来，放请求上；续传重试
                    // 用 resumeData 时不重建请求（系统自己带原请求头续传）。
                    var request = URLRequest(url: url)
                    request.setValue(NetConstants.iPhoneUserAgent, forHTTPHeaderField: "User-Agent")
                    if let headers {
                        for (key, value) in headers {
                            request.setValue(value, forHTTPHeaderField: key)
                        }
                    }
                    task = URLSession.shared.downloadTask(with: request, completionHandler: finish)
                }
                box.installTask(task)
                let observation = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor in
                        self?.updateTask(id: taskId) { $0.progress = fraction }
                    }
                }
                box.installObservation(observation)
                task.resume()
            }
        } onCancel: {
            box.finish(.failure(CancellationError()), cancelTask: true)
        }
    }

    /// completion handler 内同步落盘：临时 location 只在 handler 返回前有效，
    /// moveItem 必须在这里做，不能等 continuation 恢复后再由调用方移
    ///（P0-4：MP4 下载 100% 落盘时 No such file）。落盘失败直接报失败，
    /// 绝不把已失效的临时 location 交回去。
    /// nonisolated（ChatGPT P1-3）：Downloader 是 @MainActor，但本方法在
    /// URLSession completion handler（后台线程可执行）里调；体内只操作
    /// FileManager 与 DownloadRaceBox，不碰 Downloader 的主线程状态。
    nonisolated private static func finishDownload(location: URL?, response: URLResponse?, error: Error?, destURL: URL, box: DownloadRaceBox) {
        let result: Result<URL, Error>
        // 本次 completion 是否已取得落盘提交权（见下面 location 分支）：
        // 取得后才调 box.finish(isCommit: true)，取消路径的 finish 抢不走它。
        var claimedCommit = false
        if let error {
            // 失败时 URLSession 会在 userInfo 里给 resumeData（能续传时）
            if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                result = .failure(ResumeFailure(resumeData: resumeData, underlying: error))
            } else {
                result = .failure(DownloadError.network(error.localizedDescription))
            }
        } else if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            // downloadTask 的 HTTP 错误不走 error，得自己看 statusCode
            //（404 也会“成功”返回一个装着错误页的临时文件）。
            result = .failure(DownloadError.httpStatus(http.statusCode))
        } else if let location {
            // 落盘前先原子取得提交权（P2-2 TOCTOU）：原来 guard !box.isFinished
            // 只是加锁读一个 Bool，解锁后取消仍可在删旧文件/moveItem 之前抢到
            // 完成权，completion 却继续把临时文件移到目标路径，最后 finish
            // 返回 false 再删 destURL——同名新下载已用同一 dest 时会误删它的文件。
            // beginCommit 让落盘与取消竞争同一个完成权：取消先获胜时这里直接
            // 返回，不再碰目标文件；取得提交权后取消的 finish 会失败，落盘必成。
            guard box.beginCommit() else { return }
            claimedCommit = true
            do {
                // 目标已存在（同名残留）先清掉：moveItem 不覆盖已存在文件。
                if FileManager.default.fileExists(atPath: destURL.path) {
                    try? FileManager.default.removeItem(at: destURL)
                }
                try FileManager.default.moveItem(at: location, to: destURL)
                result = .success(destURL)
            } catch {
                result = .failure(DownloadError.network("下载完成但保存失败：\(error.localizedDescription)"))
            }
        } else {
            result = .failure(DownloadError.network("下载完成但没拿到文件"))
        }
        // 取消与完成竞态（ChatGPT P2-2 = Gemini P2-5）：box.finish 返回
        // false 表示取消路径已先抢到完成权——文件虽已落盘，UI 却显示取消，
        // 把刚落盘的 destURL 删掉，不留孤儿文件。取得提交权后取消抢不走，
        // 这里恒为 true，这段清理只是防卫（非提交路径的 result 不是 success，
        // 也走不到删文件）。
        let wonRace = box.finish(result, cancelTask: false, isCommit: claimedCommit)
        if !wonRace, case .success = result {
            try? FileManager.default.removeItem(at: destURL)
        }
    }

    // MARK: - 小工具

    /// 取播单文本 + 重定向后的最终 URL（P1-8：相对地址按最终 URL 解析）。
    private func fetchTextAndFinalURL(from url: URL, headers: [String: String]? = nil) async throws -> (url: URL, text: String) {
        let (data, response) = try await fetchDataWithResponse(from: url, headers: headers)
        guard let text = String(data: data, encoding: .utf8) else {
            throw DownloadError.badResponse
        }
        return (response.url ?? url, text)
    }

    private func fetchData(from url: URL, headers: [String: String]? = nil) async throws -> Data {
        try await fetchDataWithResponse(from: url, headers: headers).data
    }

    private func fetchDataWithResponse(from url: URL, headers: [String: String]? = nil) async throws -> (data: Data, response: URLResponse) {
        var request = URLRequest(url: url)
        request.setValue(NetConstants.iPhoneUserAgent, forHTTPHeaderField: "User-Agent")
        // item 9：模块给的头（Referer 等）放请求上；DiagnosticHTTPClient 的
        // preservedHeaders 在重定向时原样补回（同源敏感头除外）。
        if let headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        request.timeoutInterval = 60
        do {
            // item 9：走 DiagnosticHTTPClient（DoH 优先 + 节点回落 + 断路器），
            // 与播放同一条传输；source 记 "downloader"。播单文本 tier .playlist
            //（4MB 上限），分片/init tier .segment（64MB）。
            // 注意：data() 把 timeout 钳到 30 秒——单次取分片/播单预算由 60 秒
            // 变 30 秒（传输层“一本账”上限）；整文件下载走 downloadOnce 磁盘路，
            // 不受影响。
            let (data, response) = try await DiagnosticHTTPClient.shared.data(
                for: request, source: "downloader",
                preservedHeaders: headers ?? [:], timeout: 60,
                tier: url.pathExtension.lowercased() == "m3u8" ? .playlist : .segment
            )
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw DownloadError.httpStatus(http.statusCode)
            }
            return (data, response)
        } catch let error as DownloadError {
            throw error
        } catch {
            throw DownloadError.network(error.localizedDescription)
        }
    }

    private func updateTask(id: UUID, _ change: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
    }

    /// 从列表里去掉一条任务（UI 清理用，不删文件）。
    func removeTask(_ task: DownloadTask) {
        tasks.removeAll { $0.id == task.id }
    }

    /// delete 是 removeTask 的别名（界面层 MyView 调 downloader.delete(task)，
    /// 左滑 destructive“删除”）。
    /// （P1-8：已落盘的文件一起删掉，不留孤儿文件。item 9：在途也能停了——
    /// MP4 的 DownloadRaceBox 句柄在 inFlightBoxes 里，finish(cancelTask:)
    /// 同步取消底层 downloadTask；HLS 置取消墓碑，分片循环下一次取分片前
    /// 停下；取消与落盘竞速时完成路径查墓碑删文件、不标完成。F43：HLS 还
    /// 多一步——在途的那一次 fetch（播单/init/分片）当场取消，不必等它
    /// 30 秒预算跑完；墓碑仍在，作第二道防线。）
    func delete(_ task: DownloadTask) {
        // item 9：先置墓碑、再取消句柄——墓碑在先保证取消与落盘的竞速窗口
        // 里完成路径一定能看到取消（box.finish 抢不到提交权时墓碑兜底）。
        cancelledTaskIds.insert(task.id)
        // F43：在途 HLS 取数当场取消（播单/init/分片任一在途）。
        if let cancel = inFlightHLSCancels.removeValue(forKey: task.id) {
            cancel()
        }
        if let box = inFlightBoxes.removeValue(forKey: task.id) {
            // 提交进行中（commitClaimed）时 finish 返回 false、不取消任务——
            // 文件已在落盘，墓碑会让 downloadMP4 的完成路径把它删掉。
            _ = box.finish(.failure(CancellationError()), cancelTask: true)
        }
        if let fileURL = task.fileURL {
            try? fileManager.removeItem(at: fileURL)
        }
        removeTask(task)
    }

    private func uniqueFileURL(for title: String, ext: String) -> URL {
        let base = sanitizedTitle(title)
        var candidate = downloadsDirectory.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = downloadsDirectory.appendingPathComponent("\(base)-\(n).\(ext)")
            n += 1
        }
        return candidate
    }

    private func sanitizedTitle(_ title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        var name = title.components(separatedBy: illegal).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "未命名视频" }
        if name.count > 100 { name = String(name.prefix(100)) }
        return name
    }
}

// MARK: - 下载错误（全部中文人话）

enum DownloadError: Error, LocalizedError {
    case notPlaylist
    case emptyPlaylist
    case encrypted
    case unsupported(String)
    case badResponse
    case httpStatus(Int)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .notPlaylist: return "这个链接不是 m3u8 播单，下不了"
        case .emptyPlaylist: return "播单里没有分片，下不了"
        case .encrypted: return "这个视频加密了，暂不支持下载"
        case .unsupported(let reason): return reason
        case .badResponse: return "服务器返回的数据看不懂"
        case .httpStatus(let code): return "下载失败（服务器返回 HTTP \(code)）"
        case .network(let reason): return "下载失败：\(reason)"
        }
    }
}

/// downloadTask 失败时带的 resumeData + 原始错误（供重试一次用）。
private struct ResumeFailure: Error {
    let resumeData: Data?
    let underlying: Error
}

/// downloadOnce 的一次性完成盒（与 NetworkDiagnostics.URLSessionRaceBox
/// 同款 pending 设计）：完成回调 / 父取消两路抢一个 continuation，只恢复一次；
/// 先到的结果在 continuation 还没装好时暂存 pending，装好立刻补恢复。
/// 锁保护全部状态；进度 KVO 观察者也由盒子持有，完成/取消时释放。
private final class DownloadRaceBox: @unchecked Sendable {
    typealias Completion = CheckedContinuation<URL, Error>

    private let lock = NSLock()
    private var continuation: Completion?
    private var pending: Result<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    private var finished = false
    /// 落盘提交权已被 completion 取得（P2-2）：beginCommit() 原子置起；
    /// 置起后取消路径的 finish（isCommit == false）直接失败，不再抢走
    /// 完成权——落盘（删旧文件/moveItem）与取消竞争的是同一个完成权，
    /// 不再是“先读 Bool、解锁后再动手”的 TOCTOU。
    private var commitClaimed = false

    /// 是否已终结（finish 已被调用过一次，取消或完成任一路径抢到完成权）。
    /// 落盘路径不再用它做“检查再动手”的门禁（那是 P2-2 的 TOCTOU），
    /// 改用 beginCommit() 原子取提交权；这里只保留状态查询。
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// 原子取得落盘提交权（P2-2）：同一把锁里同时查 finished 与 commitClaimed
    /// 再置起 commitClaimed，查与置之间取消插不进来。返回 false = 取消路径
    /// 已先抢到完成权（或已有一次提交在进行），调用方不得再碰目标文件，
    /// 直接返回；返回 true = 本次 completion 独占落盘，之后取消路径的
    /// finish 会因 commitClaimed 而失败，落盘必成、finish 必胜。
    /// 注意：取得提交权后调用方必须一路走到 finish(isCommit: true)——
    /// finishDownload 的 location 分支在 beginCommit 成功后没有任何提前
    /// return，所有路径都汇到同一个 finish 调用，不会悬住 continuation。
    func beginCommit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, !commitClaimed else { return false }
        commitClaimed = true
        return true
    }

    /// 装 continuation；已 finish 时返回 false（调用方什么都不创建直接返回）。
    /// false 时 pending 里的结果已在这里补恢复，continuation 不会悬空。
    @discardableResult
    func installContinuation(_ value: Completion) -> Bool {
        lock.lock()
        if finished {
            let result = pending
            lock.unlock()
            if let result {
                value.resume(with: result)
            } else {
                // 防御：finished 但 pending 为空不应发生（finish 总是把结果
                // 写进 pending）；真发生了也别让 continuation 永久挂住。
                value.resume(throwing: CancellationError())
            }
            return false
        }
        continuation = value
        lock.unlock()
        return true
    }

    /// 存 downloadTask；已 finish 时立即取消它（调用方在 install 后 resume，
    /// 已取消的任务 resume 后会立刻以 -999 完成，completion 里 finish 是 no-op）。
    func installTask(_ value: URLSessionDownloadTask) {
        lock.lock()
        let cancel = finished
        if !cancel {
            task = value
        }
        lock.unlock()
        if cancel {
            value.cancel()
        }
    }

    /// 存进度 KVO 观察者；已 finish 时立即释放它（不再收进度回调）。
    func installObservation(_ value: NSKeyValueObservation) {
        lock.lock()
        let invalidate = finished
        if !invalidate {
            observation = value
        }
        lock.unlock()
        if invalidate {
            value.invalidate()
        }
    }

    /// 完成：取消时 cancelTask == true，同步取消底层 downloadTask。
    /// 返回是否抢到完成权（true = 本次调用的结果被采纳；false = 已有别的
    /// 结果先完成，本次结果被丢弃——调用方据此决定要不要清理已落盘文件）。
    /// isCommit：落盘路径传 true（已先调 beginCommit 取得提交权）；取消与
    /// 其余路径传 false。提交进行中（commitClaimed）时非提交调用直接失败，
    /// 不抢走完成权、不取消已完成的任务；提交路径的 finish 必胜。
    @discardableResult
    func finish(_ result: Result<URL, Error>, cancelTask: Bool, isCommit: Bool = false) -> Bool {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return false
        }
        guard !commitClaimed || isCommit else {
            lock.unlock()
            return false
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let task = self.task
        self.task = nil
        let observation = self.observation
        self.observation = nil
        if continuation == nil {
            pending = result
        }
        lock.unlock()
        observation?.invalidate()
        if cancelTask {
            task?.cancel()
        }
        continuation?.resume(with: result)
        return true
    }
}

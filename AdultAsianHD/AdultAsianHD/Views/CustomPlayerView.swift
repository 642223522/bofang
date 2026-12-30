import AVFoundation
import Combine
import SwiftUI
import UIKit

// MARK: - 播放层（AVPlayerLayer，不用 AVPlayerViewController）

/// AVPlayerLayer 的 UIView 封装：只负责出画面，不带任何系统控制条。
/// 不用 AVPlayerViewController，就不会触发系统的 Now Playing，
/// 灵动岛 / 控制中心不会再挂“正在播放”媒体卡。
/// 也不设 MPNowPlayingInfoCenter、不用 Live Activities、不激活 playback 音频会话。
final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    /// F2 Phase 2：首帧信号的落点——controller 的 playerLayer 指向这里的层。
    /// 强引用无环（controller 不反指本视图；struct 里不能声明 weak）。
    /// 声明不带默认值（带默认值 + 显式 init 里再赋值会报 immutable value
    /// may only be initialized once，run #113 的教训；默认值在 init 参数上）。
    let controller: CustomPlayerController?

    /// 显式 init：构建证实合成 memberwise init 不接受 controller: 参数
    ///（run #111：extra argument 'controller' in call），手写 init 是定论。
    init(player: AVPlayer, controller: CustomPlayerController? = nil) {
        self.player = player
        self.controller = controller
    }

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView()
        view.playerLayer.player = player
        controller?.playerLayer = view.playerLayer
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        // 全屏进出会换层：每次更新都把 controller 指回当前这层。
        controller?.playerLayer = uiView.playerLayer
    }
}

// MARK: - 自定义播放器控制器

/// 直链自定义播放器的状态机（ObservableObject，@MainActor）。
/// 只管 AVPlayer 本身：换项、自动播、播放/暂停、快进、画质、缓冲、失败上报、全屏与控制条显隐。
/// 线路、验线竞速、markPlaying/markFailed 仍走 PlayerViewModel（Playback.swift），这里不重写。
@MainActor
final class CustomPlayerController: ObservableObject {
    let player: AVPlayer
    let viewModel: PlayerViewModel

    /// F2 Phase 2：出画面的 AVPlayerLayer（PlayerLayerView 挂上去）——
    /// 看门狗读 isReadyForDisplay 判首帧，不再用“在播或时间走了”当代理。
    /// weak：layer 是视图的，controller 只读不持有。
    weak var playerLayer: AVPlayerLayer?

    /// 真实播放状态：timeControlStatus == .playing 才为 true（按钮据此显示暂停/播放）。
    @Published var isPlaying = false
    /// 当前播放秒数（拖进度条时由周期观察暂停更新，拖动位置由滑块本地显示）。
    @Published var currentTime: Double = 0
    /// 总时长秒数（未知为 0）。
    @Published var duration: Double = 0
    /// 已缓冲到的秒数（进度条浅灰段）。
    @Published var bufferedEnd: Double = 0
    /// 正在等数据/缓冲（round #37 第 15 项起不再显示任何缓冲提示；此值只作
    /// 内部状态与 isBuffering 参数用，不再渲染转圈或文字）。
    @Published var isLoading = false
    /// 控制条是否可见（播时 3 秒无操作自动藏，暂停时常显，点画面切换）。
    @Published var controlsVisible = true
    /// 是否在全屏呈现里（按钮图标据此切全屏/退出全屏）。
    @Published var isFullscreen = false
    /// 画质选项（从 viewModel.lines 推导）与当前档位。
    @Published var qualityOptions: [QualityOption] = []
    @Published var currentQualityLabel: String = "自动"

    /// 用户意图：true=想播（自动播/点播放），false=点了暂停。
    /// 新 URL 时重置为 true；只有用户点暂停才变 false。
    /// 就绪回调与卡住兜底只认它，不会盖掉用户刚点的暂停。
    private var shouldPlay = true
    private var lastURL: URL?
    private var lastHeaders: [String: String]?
    /// 上次见到的引擎（viewModel.currentEngine）：变了=同一 URL 换了播放路径
    /// （裸连→拦截器，或拦截器→HLS.js 回退再回来），要重建 item、清掉失败标记。
    private var lastEngine: PlayerEngine?
    /// 当前 item 在用的拦截器（强持有，item 活着它就活着；换项/拆项时释放）。
    /// ViewModel 的 resourceLoader 只管“当前线路该用哪个”，这里管“当前 item 在用哪个”。
    private var activeResourceLoader: HLSResourceLoader?
    /// 上次见到的播放会话代际（PlayerViewModel.playGeneration）：
    /// 变了=新片/新一集（从 0:00 起），没变=同片切线（保当前进度）。
    private var lastGeneration: UUID?
    /// 切线时要恢复的进度（同 generation 才有值）。
    private var pendingResumeAt: CMTime?
    /// pendingResumeAt 是不是模块声明的正片起点（跳片头）：是才在
    /// handleItemStatus 里做“skip ≥ 总时长 → 从 0:00 播”的守卫；
    /// 续播/切线/拖动的目标不走这条。随 pendingResumeAt 同生同灭。
    private var pendingResumeIsContentStart = false
    private var didMarkPlayingURL: URL?
    private var didMarkFailedURL: URL?
    private var currentItem: AVPlayerItem?
    /// 拖进度条前是不是在播（松手后据此恢复）。
    private var wasPlayingBeforeScrub = false
    /// 当前是否正在拖动进度条（拖动时不发 AVPlayer.seek，周期时间回调也不回写 currentTime）。
    private var isScrubbing = false
    /// 当前是否有一次精确 seek 在途（完成或取消前不让周期回调把时间跳回旧位置）。
    private var isSeekingInFlight = false
    /// Seek 操作代际号：一次用户操作（松手 seek / 切线恢复 seek）一个号；新操作使旧回调与旧看门狗失效。
    private var seekGeneration: UInt64 = 0
    /// Seek 阶段令牌：同一次操作内的每次尝试（初次/重试/重建后）各一个号；旧尝试的回调与看门狗失效。
    private var seekPhaseToken: UInt64 = 0
    /// 当前 seek 阶段（nil = 不在 seek 恢复流程里）。
    private var seekPhase: SeekPhase?
    /// 当前 seek 的目标时间（看门狗重试/重建时复用）。
    private var seekTarget: CMTime = .zero
    /// 本次 seek 实际使用的容差（秒）：completeSeek 的落点校验与踢活窗口都用它。
    private var seekAppliedToleranceSeconds: Double = 1.0
    /// 观测到的分片时长（秒）：正常播放时 bufferedEnd 每次跳变的步长；
    /// 供 seek 容差用（见 seekToleranceSeconds()）。
    private var observedSegmentDurationSeconds: Double?
    /// 上次 updateBuffered 记下的缓冲末端（算跳变步长用）。
    private var lastBufferedEnd: Double = 0
    /// Stage 2 重建 item 后待执行的 seek 尝试次数（非 nil = 正在做 seek 卡死恢复，不是新片）。
    private var pendingSeekRecoveryAttempt: Int?
    /// 前台才计时的 seek 看门狗（DispatchWorkItem；后台暂停计时，回前台续计剩余时间）。
    private var seekWatchdogWorkItem: DispatchWorkItem?
    /// 看门狗到期时刻（ProcessInfo.systemUptime 计），后台时据此算剩余时间。
    private var seekWatchdogDeadline: TimeInterval?
    /// 看门狗剩余秒数（后台暂停时冻结，start 时重置为本次预算）。
    private var seekWatchdogRemaining: TimeInterval = 0
    /// App 是否在前台（seek 看门狗只在前台计时）。
    private var seekAppIsActive = true
    /// 前后台切换监听（seek 看门狗暂停/续计用）。
    private var seekLifecycleObservers: [NSObjectProtocol] = []
    /// 看门狗进展基线（seek 发起时采样）与上一次 2 秒采样快照、最近一次
    /// 观测到进展的时刻（systemUptime）。快照只供死管道判定作差分——
    /// 任何信号增长都只证明管道还活着，绝不当 seek 进展、绝不延长看门狗。
    private var seekProgressBaseline: SeekProgressSnapshot?
    private var seekPreviousProgressSnapshot: SeekProgressSnapshot?
    private var seekLastProgressUptime: TimeInterval = 0
    /// 本次用户 seek 的绝对起点（systemUptime）：自适应预算与 60 秒总硬上限
    /// 都从这里算；重试/踢活/重建一律不重置（Claude：rebuild 不得重置 deadline）。
    private var seekStartUptime: TimeInterval = 0
    /// 本次 seek 的自适应预算（秒）：attempt 1 时按实测网速算出（见 adaptiveSeekTimeout），
    /// 之后一律不刷新（重试/踢活/重建都不刷新；死管道阈值按它算）。
    private var seekBudgetSeconds: TimeInterval = 0
    /// 本次 seek 的单次尝试截止时刻（systemUptime）：踢活/重试复用它，重建/回退重设它。
    private var seekAttemptDeadlineUptime: TimeInterval = 0
    /// 本次 seek 的总硬上限截止时刻（systemUptime = 起点 + 60 秒）：含重建与回退，
    /// 任何路径不得超过；切后台时随后台时长顺延（只计前台时间）。
    private var seekHardDeadlineUptime: TimeInterval = 0
    /// 切后台的时刻（systemUptime）：回前台时把两条 deadline 各顺延后台时长。
    private var seekBackgroundedUptime: TimeInterval?
    /// 上一个好位置（秒）：新用户 seek 发起时记当前播放点，seek 成功时记实际落点；
    /// 看门狗放弃时回退到这里。初始 0 = 还没有好位置。
    private var seekLastGoodSeconds: Double = 0
    /// 本次 seek 是否已用过重建（最多一次）、是否已踢过（最多一次）、是否正在回退。
    private var seekRebuildUsed = false
    private var seekKicked = false
    private var seekReverting = false
    /// 新用户 seek 发起时 errorLog 已有条数（seek-404 修复轮）：终端失败
    /// 判定只认这之后新增的事件——errorLog 是 item 生命周期内累积的，
    /// 不设基线会把上一次 seek/起播的陈旧 403/404 算到这次 seek 头上
    /// 误回退。用条数不用事件 date：条数是本文件已在用的 API
    ///（captureProgressSnapshot 同款），不引入未验证的 AVFoundation 字段。
    /// 重建换新 item 后 errorLog 从零累积、条数小于基线，判定侧把这种情况
    /// 当“全部是新事件”处理（见 seekHasTerminalHTTPFailure）。
    private var seekErrorLogBaselineCount = 0
    /// 死管道：快照信号（事件数/字节/缓冲）在阈值窗口内完全无变化（负证据专用；
    /// 有变化只说明管道还活着，绝不当 seek 进展——见 sampleSeekProgress）。
    private var seekDeadPipe = false
    /// 目标持续已覆盖的起始时刻（systemUptime）：覆盖超 3 秒且 completion 不来
    /// 就轻踢一次；目标一脱离覆盖就清零。
    private var seekCoveredSinceUptime: TimeInterval?
    /// 自适应看门狗预算（秒）：按实测 observedBitrate 估算 2 个分片下载 +
    /// 建连余量，钳制在 [seekMinTimeoutSeconds, seekMaxTimeoutSeconds]；
    /// 没有 observedBitrate 时默认 seekDefaultTimeoutSeconds。
    /// 固定 10 秒一刀切已删：慢网上 10 秒必误杀正在下的分片。
    /// 钳制 [22, 45] 落在 Claude 拍板的 [20, 45] 区间内（22 是 ChatGPT 收敛值，
    /// 由 memojav 实测定，不另改公式）。
    private static let seekMinTimeoutSeconds: TimeInterval = 22
    private static let seekDefaultTimeoutSeconds: TimeInterval = 30
    private static let seekMaxTimeoutSeconds: TimeInterval = 45
    /// 总硬上限（秒）：一次用户 seek 从发起算起、含重建与回退，绝不超过 60 秒。
    private static let seekHardCapSeconds: TimeInterval = 60
    /// 回退 seek 的等待上限（秒）：回退目标的缓冲通常还在，8 秒足够；
    /// 同时受总硬上限约束。
    private static let seekRevertTimeoutSeconds: TimeInterval = 8
    /// 目标已缓冲时 waitingForPlayback 的等待上限（秒）：已缓冲还卡 waiting
    /// 说明不是下载慢，是起播卡住了，8 秒后踢活/恢复接手。
    private static let seekBufferedWaitTimeoutSeconds: TimeInterval = 8
    /// Stage 1 playImmediately 踢活的观察窗口（秒）：给异步切到 .playing 留时间，
    /// 绝不紧接着同步重 seek 把踢活打断。
    private static let seekKickGraceSeconds: TimeInterval = 2.5
    /// 目标已覆盖但 completion 迟迟不来时轻踢的等待阈值（秒）：超过就当播放器
    /// 状态问题，cancelPendingSeeks 后重发一次 seek（不重建）。
    private static let seekCoveredKickThresholdSeconds: TimeInterval = 3.0
    /// 从后台回前台时的最小宽限秒数：避免刚回前台网络/解码器未苏醒就被 0.1 秒剩余时间误杀。
    private static let foregroundResumeMinGraceSeconds: TimeInterval = 3.0

    /// Seek 恢复完整阶段（attempt：1 = 首次 seek；2 = 仅 finished==false 时的
    /// 立刻重试；3 = 重建 item 后的 seek）：
    /// seeking(1) -> (finished) waitingForPlayback(1)
    /// -> (看门狗到期) kickingPlayback（仅目标已缓冲）/ 重建一次 / 回退 lastGood
    /// -> waitingForReplacement -> seeking(3) -> waitingForPlayback(3) -> 终端。
    private enum SeekPhase: Equatable {
        case seeking(attempt: Int)
        case kickingPlayback(attempt: Int)
        case waitingForReplacement
        case waitingForPlayback(attempt: Int)
    }

    /// AVPlayerItem 可观测的真实进展快照（全为公开 AVFoundation API）：
    /// accessLog 是按分片完成刷新的累计值，必须自己做差分；
    /// loadedTimeRanges 在单个分片下载途中纹丝不动、分片完成时才跳变，
    /// 所以“总时长增长”只能证明“有分片落袋”，不能证明“单片下载中”——
    /// 单片下载中的唯一保护是按实测网速算出的自适应预算，不是 2 秒采样。
    private struct SeekProgressSnapshot {
        let totalBytesTransferred: Int64
        let totalMediaRequests: Int
        let bufferedDuration: Double
        let bufferedNearTarget: Double
        let errorLogCount: Int
    }

    private var timeObserver: Any?
    private var timeControlObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var loadedRangesObservation: NSKeyValueObservation?
    private var failureObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var hideTask: Task<Void, Never>?
    private var stallKickTask: Task<Void, Never>?
    /// 起播码率封顶的放开计时：播稳 12 秒后把 preferredPeakBitRate/720p 封顶撤掉。
    /// 四家 AI 一致：起播先封顶（800Kbps + 720p）防 4G 下一上来就抢高码率变体饿死，
    /// 播稳后再放开吃满画质。每个新 item 重新封顶、重新计时。
    private var capLiftTask: Task<Void, Never>?
    private var capsLifted = false
    /// accessLog 采样计数（周期回调 0.25 秒一次，每 8 次≈2 秒采一次，
    /// 只记数、不动播放；DEBUG 下打印，供定位“到底是带宽还是首字节延迟”）。
    private var accessLogSampleCount = 0
    private var cancellables = Set<AnyCancellable>()

    init(player: AVPlayer, viewModel: PlayerViewModel) {
        self.player = player
        self.viewModel = viewModel
        // 不出灵动岛：不走 AirPlay（用户不要）。
        player.allowsExternalPlayback = false
        // 等缓冲再播（true，默认值）：四家 AI 一致纠正——设 false 会让播放器
        // 一有首帧就立即播，首片播完、下一片还没拉到就必卡（8 秒停就是这么来的）；
        // true 让 AVPlayer 按实测下载速度动态管起播缓冲阈值，起播稍慢一点、
        // 播起来不断。配合同一文件里 replaceItem 的 10 秒前向缓冲 + 起播码率封顶。
        // （首帧速度若真机回退明显，可再 A/B 测 false——ChatGPT 的保留意见。）
        player.automaticallyWaitsToMinimizeStalling = true
        setupPlayerObservations()
        installSeekLifecycleObservers()
        // 线路表是后台慢慢补的（loadResource），变了就重算画质选项。
        viewModel.$lines
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshQualityOptions() }
            .store(in: &cancellables)
        // 引擎监听：currentEngine 一变就跟进。
        // 变成非原生引擎（hlsjs/dash/软解/webView）→ 对应播放器接手，拆掉 AVPlayerItem；
        // 回到原生引擎 → 按当前 URL/头重建（同一 URL 换引擎时 onChange(of: url) 不触发，
        // 全靠这里重建，如裸连失败升级拦截器）。
        // .receive(on:) 让回调异步跑：setCurrent 里先建拦截器、再设 URL、最后设引擎，
        // 回调跑到时拦截器与新 URL 都已就位。
        viewModel.$currentEngine
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // playerURL：代理时为回环地址，否则为线路原地址。
                    self.load(url: self.viewModel.playerURL, headers: self.viewModel.currentHeaders)
                }
            }
            .store(in: &cancellables)
        // 播放配置版本号监听：setCurrent 最后 +1（URL/头/引擎/拦截器已全部提交），
        // 它是配置提交完成的权威触发——不依赖 SwiftUI .onChange(of: url/headers)
        // 与 $currentEngine 各自观测不同属性的时序（但不是字面唯一的触发：
        // 旧的两路触发保留，见下）。ChatGPT 原案的 .onChange(of: revision) 在这里
        // 不适用：CustomPlayerView 里的 viewModel 是 plain let、不是 @ObservedObject，
        // SwiftUI 收不到它的变化；控制器里的 Combine 订阅是等价的提交完成信号。
        // 与 $currentEngine 订阅同款异步跳步（.receive(on:) + Task @MainActor），
        // 读到的一定是提交后的完整配置；load() 的去重 guard 会拦住多路触发的
        // 重复调用。旧的两路触发保留：play()/playLine() 的 currentURL = nil 重置
        // 与 webView 分支的 currentEngine 直设不走 setCurrent，仍靠它们触发 unload。
        viewModel.$playbackRevision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.load(url: self.viewModel.playerURL, headers: self.viewModel.currentHeaders)
                }
            }
            .store(in: &cancellables)
        refreshQualityOptions()
    }

    deinit {
        timeControlObservation?.invalidate()
        itemStatusObservation?.invalidate()
        loadedRangesObservation?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        hideTask?.cancel()
        stallKickTask?.cancel()
        noProgressWatchdogTask?.cancel()
        neverReadyWatchdogTask?.cancel()
        capLiftTask?.cancel()
        seekWatchdogWorkItem?.cancel()
        for observer in seekLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - 换项与自动播

    /// 新 URL 到达时调（DetailView 传进来的 playerURL/headers 变化）。
    /// URL/请求头/引擎没变不重建，避免 SwiftUI 刷新打断正在播的 play()。
    /// 非原生引擎（hlsjs/dash/软解/webView）不归 AVPlayer：拆掉当前 item，
    /// 由视图层按 currentEngine 显示对应播放器。
    /// .proxy 时只认回环地址：监听就绪前 playerURL 还是原始 https 地址，
    /// 此时不建 asset（等 proxyURL 到来再建），免得裸播原地址、把代理绕过去；
    /// 代理时头由代理统一带，不挂到回环 asset 上。
    func load(url: URL?, headers: [String: String]?) {
        let engine = viewModel.currentEngine
        guard engine == .native || engine == .nativeIntercepted || engine == .proxy else {
            unloadCurrentItem()
            return
        }
        guard let url else {
            lastURL = nil
            lastHeaders = nil
            lastEngine = engine
            replaceItem(nil, headers: nil, resumeAt: nil)
            return
        }
        if engine == .proxy, url.host != "127.0.0.1" {
            // 回环监听还没就绪、playerURL 还是原地址：不建 asset（免得裸播原地址
            // 把代理绕过去）；上一引擎不是 proxy 时先拆旧 item，免得旧画面残留。
            if lastEngine != nil && lastEngine != .proxy {
                unloadCurrentItem()
            }
            return
        }
        // 代理时头由代理统一带（UA/Referer/模块头/Cookie），不挂到回环 asset 上；
        // 回环地址不需要头，挂了反而把身份暴露给 AVPlayer 的日志。
        let effectiveHeaders = engine == .proxy ? nil : headers
        let engineChanged = lastEngine != engine
        // run #36 P0-12：去重条件须纳入代际与失败态，否则同 URL/头/引擎的
        // 手动重试（switchLine）或同分集重播（playGeneration 已换）会直接早退，
        // status 永久卡在“正在解析播放线路…”。拦截器路还要比 resourceLoader 身份：
        // ViewModel 换了新拦截器实例时，当前 item 绑的还是旧的，必须重建。
        // HLSResourceLoader 是 class（final class，NSObject 子类），!== 合法。
        let loaderChanged = engine == .nativeIntercepted
            && viewModel.resourceLoader !== activeResourceLoader
        guard lastURL != url || lastHeaders != effectiveHeaders || engineChanged
            || viewModel.playGeneration != lastGeneration || didMarkFailedURL != nil
            || loaderChanged else { return }
        if engineChanged {
            // 同一 URL 换引擎：失败只认一次的标记要清掉，
            // 否则同一 URL 换路径后的第二次失败报不上去（markFailed 会认成重复）。
            didMarkPlayingURL = nil
            didMarkFailedURL = nil
        }
        // 新片/新一集（generation 变了）从 0:00 起；同片切线保当前进度。
        // §0 窄门控（2026-11-29 20:44，用户定）+ C-P1c：通用路径只对
        // .readyToPlay 的前项续播；.failed 的前项只认 Playback 的待消费重铸
        // 续播点（pendingRecastResumeSeconds）——那是 403/401 重铸专用的显式
        // 标志，只有 attemptNonKeyRecast 成功、切到重铸线时才置（秒数 + 重铸线
        // URL 一起记，load() 只在加载这条重铸线时才消费一次）；重铸失败走梯子
        // 时不置，梯子线从 0:00 起。旧的 item.status != .unknown 放宽已收掉
        //（它连 .failed 的非 403 失败也续播，分不清重铸恢复和普通失败）。
        let generation = viewModel.playGeneration
        let isNewSession = generation != lastGeneration
        lastGeneration = generation
        if isNewSession {
            // 新会话：重铸标志作废（不是同一部片/同一集的失败恢复）。
            viewModel.clearPendingRecastResume()
        }
        var resumeAt: CMTime? = nil
        var resumeIsContentStart = false
        if !isNewSession {
            if let item = player.currentItem, item.status == .readyToPlay {
                let t = player.currentTime()
                if t.seconds.isFinite && t.seconds > 1 {
                    resumeAt = t
                }
            } else if let seconds = viewModel.consumePendingRecastResume(for: url) {
                // 403/401 重铸恢复：失败点就是续播点（handleItemFailure 算的
                // 失败时刻；前项已被拆掉时也一样，标志里存的就是失败点）。
                resumeAt = CMTime(seconds: seconds, preferredTimescale: 600)
            }
        }
        // item 18 方案 A（MissAV 片头跳过）——§0 评估（2026-11-29 20:44，
        // 用户定“有更好就改”，三候选比过）：
        // (1) 现状（pendingResumeAt 精确 seek）就是最优：replaceItem
        // 在 resumeAt == nil 时才 play()，有 resumeAt 时等 readyToPlay
        // 后先 seek 再 play，0:00 的帧从不呈现——(2)“起播前定位”在
        // AVFoundation 里没有独立的初始位置 API，起播前 seek 就是这条
        // 路，两者是同一回事，不是两种实现；(3) 改名 contentStartSeconds
        // 要改 Models.swift（字段）+ Playback.swift（skipToSecondsForCurrentLine）
        // + WidgetHost.swift（解析）+ missav 模块，不在本轮文件内——
        // 合同收窄的部分已在这里落地：≥1 秒（skip > 1）、仅新会话
        // （isNewSession）、恢复/续播绝不用（resumeAt == nil 时才取），
        // 小于总时长由 handleItemStatus 的内容起点守卫在 seek 时核对
        // （skip ≥ duration 时从 0:00 播，不夹到尾部半秒）。
        // seek 失败时 finishSeek(false) 恢复意图、从当前位置播，即静默回落到 0:00。
        // resumeAt 已有时（同片切线/失败恢复）不抢——失败前位置通常已过片头，续播优先。
        if resumeAt == nil, isNewSession,
           let skip = viewModel.skipToSecondsForCurrentLine, skip > 1 {
            resumeAt = CMTime(seconds: skip, preferredTimescale: 600)
            resumeIsContentStart = true
        }
        shouldPlay = true
        lastURL = url
        lastHeaders = effectiveHeaders
        lastEngine = engine
        refreshQualityOptions()
        let loader = engine == .nativeIntercepted ? viewModel.resourceLoader : nil
        replaceItem(url, headers: effectiveHeaders, resumeAt: resumeAt, resourceLoader: loader, resumeIsContentStart: resumeIsContentStart)
    }

    /// 拆掉当前 AVPlayerItem（引擎切走时调）：清掉 URL/头/引擎记忆，
    /// 下次回到原生引擎、同一 URL 也会重建，不会被 load() 的去重 guard 拦住。
    func unloadCurrentItem() {
        lastURL = nil
        lastHeaders = nil
        lastEngine = nil
        didMarkPlayingURL = nil
        didMarkFailedURL = nil
        shouldPlay = false
        // 全屏开着时引擎切走：全屏模态是顶层 present 的，视图卸载不会自动关；
        // 不主动关会留黑屏模态（与软解 teardown 调 dismissActive 同款）。
        if isFullscreen {
            isFullscreen = false
            FullscreenPlayerPresenter.dismissActive()
        }
        replaceItem(nil, headers: nil, resumeAt: nil)
    }

    /// 请求头大小写不敏感取值（模块可能给 "user-agent" 等写法）。
    private static func headerValue(_ headers: [String: String]?, _ name: String) -> String? {
        headers?.first(where: { $0.key.lowercased() == name.lowercased() })?.value
    }

    /// 换播项：带请求头的 AVURLAsset（nmcorp 签名 MP4 用）或普通 item；
    /// 小 forward buffer + 不等待攒缓冲，首帧越快越好。
    /// resourceLoader 非 nil 时（拦截线路）：URL 的 scheme 换成 hlsloader:// 建 asset
    /// 并挂 delegate，播单/密钥走拦截器代发（分片 AVPlayer 直接拉，拦截器管不到）；nil 时走现有逻辑，
    /// pornjav 的 native 线完全不受影响。拦截器接手后 headers 参数不再经
    /// AVURLAssetHTTPHeaderFieldsKey 传（只作用于建 asset 那一次调用，管不到子请求），
    /// 头由拦截器给每个子请求带。
    private func replaceItem(_ url: URL?, headers: [String: String]?, resumeAt: CMTime?, resourceLoader: HLSResourceLoader? = nil, preserveSeekRecovery: Bool = false, reuseAsset: AVAsset? = nil, resumeIsContentStart: Bool = false) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        loadedRangesObservation?.invalidate()
        loadedRangesObservation = nil
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
            self.failureObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        stallKickTask?.cancel()
        stallKickTask = nil
        stopNoProgressWatchdog()
        stopNeverReadyWatchdog()
        capLiftTask?.cancel()
        capLiftTask = nil
        if !preserveSeekRecovery {
            // 新片/切线换项：旧 seek 操作作废（代际号+1 使旧回调与旧看门狗失效），
            // 拖动标志与 Stage 2 恢复标记清掉；Stage 2 重建 item 时跳过这里，
            // 让 pendingSeekRecoveryAttempt 活到新 item 就绪。
            invalidateSeekOperation()
            isScrubbing = false
            pendingSeekRecoveryAttempt = nil
        }
        capsLifted = false
        accessLogSampleCount = 0
        didMarkPlayingURL = nil
        didMarkFailedURL = nil
        pendingResumeAt = resumeAt
        pendingResumeIsContentStart = resumeIsContentStart && resumeAt != nil
        isLoading = url != nil
        guard let url else {
            currentItem = nil
            activeResourceLoader = nil
            player.replaceCurrentItem(with: nil)
            isPlaying = false
            currentTime = 0
            duration = 0
            bufferedEnd = 0
            return
        }
        let item: AVPlayerItem
        if let reuseAsset {
            // Seek 卡死重建：复用旧 item 的 asset（Claude）——只丢 item 状态，
            // 保留已解析的播单与密钥；delegate 早挂在该 asset 上，不用重设。
            // 拦截线路仍记下同一个 loader 实例（activeResourceLoader 的 bookkeeping 不变）。
            activeResourceLoader = resourceLoader
            item = AVPlayerItem(asset: reuseAsset)
        } else if let resourceLoader {
            // 拦截线路：scheme 换成 hlsloader://，delegate 接管播单/密钥请求。
            // asset 只认这个自定义 scheme 的 URL；currentURL 本身仍保持 https 原地址。
            // UA 走公开 API（AVURLAssetHTTPUserAgentKey，等值字面量——该常量在
            // Xcode 27.2 / iOS 27 SDK 的 Swift 接口里不可见，见下 headers 分支同款处理）：
            // 分片是 AVPlayer 直接拉的，UA 必须在 asset 层换，拦截器管不到分片。
            let loaderURL = HLSResourceLoader.loaderURL(for: url)
            let asset = AVURLAsset(url: loaderURL, options: ["AVURLAssetHTTPUserAgentKey": PlaybackEngine.iPhoneUserAgent])
            asset.resourceLoader.setDelegate(resourceLoader, queue: resourceLoader.delegateQueue)
            activeResourceLoader = resourceLoader
            item = AVPlayerItem(asset: asset)
        } else if let headers {
            // AVURLAssetHTTPHeaderFieldsKey 在 Xcode 27.2 / iOS 27 SDK 的 Swift 接口里不可见，
            // 改用等值字面量（该常量的字符串值就是它自己的名字，运行时等价）。
            // UA 同样走公开 API AVURLAssetHTTPUserAgentKey（等值字面量），不要只塞进
            // header 字典——header 只作用于建 asset 那一次调用，UA 键才管 asset 全程请求。
            let userAgent = Self.headerValue(headers, "User-Agent") ?? PlaybackEngine.iPhoneUserAgent
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers,
                "AVURLAssetHTTPUserAgentKey": userAgent,
            ])
            activeResourceLoader = nil
            item = AVPlayerItem(asset: asset)
        } else {
            activeResourceLoader = nil
            item = AVPlayerItem(url: url)
        }
        // 前向缓冲 10 秒（约 2~3 个分片）：memojav 分片 4~8 秒、码率约 2.1Mbps，
        // 4G 下拉一个分片要几秒；只留 2 秒缓冲的话，播到第一片末尾（8.34 秒）
        // 才开始拉下一片、根本来不及，必定在 8 秒处饿死。10 秒让播放器一边播
        // 一边提前拉 2~3 片，4G 下也有余量；起播缓冲阈值由
        // automaticallyWaitsToMinimizeStalling=true 交给 AVPlayer 按实测速度管。
        item.preferredForwardBufferDuration = 10
        // 起播码率封顶（四家 AI 一致）：先 800Kbps + 720p 起播，防 4G 下一上来
        // 就抢最高码率变体、首片没播完就饿死；播稳 12 秒后放开（见 capLiftTask）。
        // 蜂窝单独封顶（preferredPeakBitRateForExpensiveNetworks），WiFi 走通用封顶。
        item.preferredPeakBitRate = 800_000
        item.preferredPeakBitRateForExpensiveNetworks = 800_000
        item.preferredMaximumResolution = CGSize(width: 1280, height: 720)
        // 有合规变体就先播，不等最高码率变体就绪（首帧快一步）。
        item.startsOnFirstEligibleVariant = true
        // 预热：详情页打开、item 一建好就先 load isPlayable（不阻塞起播，
        // 只是让 asset 提前走完 TLS/重定向/签名校验，首个 play() 少等首字节）。
        Task { _ = try? await item.asset.load(.isPlayable) }
        currentItem = item
        // item 7④：新项建好就起无进展看门狗（旧项的已在 replaceItem 开头停掉）。
        startNoProgressWatchdog()
        // MP4 修复 H4：同款起 never-ready 看门狗（item 迟迟不到 ready 时判死）。
        startNeverReadyWatchdog()
        // 就绪后 play：自动播真正可靠的触发点。旧播放器只在 replace 后调一次 play()，
        // item 还没就绪时那次 play() 会丢，时间就停在 0:00:00 不走——这里就绪后再补一次。
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in self?.handleItemStatus(item) }
        }
        loadedRangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in self?.updateBuffered(item) }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleItemFailure(note.object as? AVPlayerItem) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDidPlayToEnd() }
        }
        player.replaceCurrentItem(with: item)
        // 若是 Stage 2 seek 卡死恢复或切线恢复进度，等 readyToPlay 后先 exact seek 再 play，
        // 避免新 item 先从 0:00 起播再和 seek 竞争。普通新片（resumeAt == nil）直接从 0:00 播。
        if resumeAt == nil && shouldPlay {
            player.play()
        }
    }

    private func handleItemStatus(_ item: AVPlayerItem) {
        guard item === currentItem else { return }
        switch item.status {
        case .readyToPlay:
            updateDuration(item)
            updateBuffered(item)
            // MP4 修复 H6：item 已 ready、等首帧（只在起播阶段推）。
            if viewModel.status == .loading {
                viewModel.loadingStage = .waitingFirstFrame
            }
            // 同片切线恢复进度 或 Stage 2 seek 卡死恢复：走统一的安全精确 seek；
            // 新片/新一集（resumeAt == nil）恒从 0:00 起播，不做自动续播。
            if let resumeAt = pendingResumeAt {
                pendingResumeAt = nil
                // §0 内容起点守卫（跳片头）：skip ≥ 总时长时不 seek——
                // clampToSeekable 会把它夹到 duration−0.5 秒，只播最后半秒
                // 就片尾；直接从 0:00 播更好（短片的片头比正片还长时）。
                // 只有模块声明的正片起点（contentStart）走这条；续播/切线
                // 的 resumeAt 不受影响（那是用户已看到的位置）。
                let isContentStart = pendingResumeIsContentStart
                pendingResumeIsContentStart = false
                if isContentStart, item.duration.seconds.isFinite,
                   resumeAt.seconds >= item.duration.seconds {
                    if shouldPlay { player.play() }
                    return
                }
                let recoveryAttempt = pendingSeekRecoveryAttempt
                pendingSeekRecoveryAttempt = nil
                if resumeAt.seconds > 1 || recoveryAttempt != nil {
                    // 不管是不是重建恢复，代际号都要 +1：重建恢复不 +1 时，
                    // 重建前那次 seek 的旧回调还能对上号、误触 completeSeek。
                    seekGeneration &+= 1
                    // 续播目标先夹进可 seek 范围（第 5 项 A 档：重铸回来的新线
                    // seek 回失败前位置前必须确认 seekableTimeRanges 包含该位置；
                    // VOD 的真正作用是夹到 duration - 0.5s，免得 seek 到尾部立即 ended）。
                    let clamped = clampToSeekable(resumeAt, for: item)
                    let isRebuildRecovery = recoveryAttempt != nil
                    performSeek(
                        to: clamped,
                        phase: .seeking(attempt: recoveryAttempt ?? 1),
                        isNewUserSeek: !isRebuildRecovery,
                        attemptBudget: isRebuildRecovery
                            ? min(adaptiveSeekTimeout(), remainingHardCapTime()) : nil
                    )
                } else if shouldPlay {
                    player.play()
                }
            } else if shouldPlay {
                player.play()
            }
        case .failed:
            // Stage 2 重建的 item 也失败：seek 恢复已穷尽，终端失败，不再走切线。
            if seekPhase == .waitingForReplacement {
                failSeek("Replacement item failed")
            } else {
                invalidateSeekOperation()
                handleItemFailure(item)
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    // MARK: - 播放状态监听

    private func setupPlayerObservations() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in self?.handleTimeControlStatus(player) }
        }
        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.handlePeriodicTime(time) }
        }
    }

    private func handleTimeControlStatus(_ player: AVPlayer) {
        switch player.timeControlStatus {
        case .playing:
            isPlaying = true
            stallKickTask?.cancel()
            // 仅在“seek 完成等起播”或“Stage 1 踢活”阶段解除看门狗，拦截拖动前排队的过时 .playing KVO
            //（旧代码无条件 playbackDidBecomeActive()，一次旧 .playing 就能把刚发起的 seek 误杀）。
            if let phase = seekPhase {
                switch phase {
                case .waitingForPlayback, .kickingPlayback:
                    playbackDidBecomeActive()
                case .seeking, .waitingForReplacement:
                    break
                }
            }
            if !isSeekingInFlight {
                isLoading = false
            }
            // 真正出帧 → markPlaying（“正在解析播放线路…”由此消失）。
            if let url = lastURL, didMarkPlayingURL != url {
                didMarkPlayingURL = url
                // 账本：首帧时把 AVPlayer 自身的 accessLog 记下来
                //（实际连到了哪台 IP、有没有换过服务器）。
                let accessEvent = currentItem?.accessLog()?.events.last
                viewModel.recordPlayerLogs(
                    errorURI: nil,
                    serverAddress: accessEvent?.serverAddress,
                    addressChanges: Int(accessEvent?.numberOfServerAddressChanges ?? 0)
                )
                viewModel.markPlaying()
            }
            showControlsTemporarily()
            // 播稳了就开始计 12 秒，满了放开起播码率封顶。
            scheduleCapLift()
        case .paused:
            isPlaying = false
            stallKickTask?.cancel()
            capLiftTask?.cancel()
            // seek 在途时别把 isLoading 清掉（周期回调与 isLoading 仍以 seek 状态为准）。
            if !isSeekingInFlight {
                isLoading = false
            }
            // 暂停时控制条常显，不自动藏。
            controlsVisible = true
        case .waitingToPlayAtSpecifiedRate:
            // 等数据/缓冲：不算在播（按钮显示“播放”）；round #37 第 15 项起画面不再转圈。
            isPlaying = false
            isLoading = true
            // 等缓冲不算播稳：放开计时取消，播起来再重计。
            capLiftTask?.cancel()
            // 精确 seek 在途时由 10 秒 seek 看门狗接管，不让 2 秒 stallKick 提前插手打断。
            if !isSeekingInFlight && !isScrubbing {
                scheduleStallKick()
            }
        @unknown default:
            break
        }
    }

    /// 卡住兜底：非 seek 期间等数据超过 2 秒还没播起来、且用户还想播，补一次 play()。
    /// 只认 shouldPlay，不会盖掉用户刚点的暂停；seek/拖动期间不插手（看门狗接管）。
    private func scheduleStallKick() {
        stallKickTask?.cancel()
        guard shouldPlay, !isScrubbing, !isSeekingInFlight,
              let item = currentItem, item.status == .readyToPlay else { return }
        stallKickTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            guard self.shouldPlay, !self.isScrubbing, !self.isSeekingInFlight,
                  self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                  self.player.currentItem === self.currentItem else { return }
            self.player.play()
        }
    }

    /// item 7④：无进展看门狗——直连分片黑洞的兜底（与 Batch 2 的 seek 看门狗
    /// 是两只不同的狗：那只管 seek 操作的死活，这只管“播着播着分片拉不到、
    /// 播放器不报错、无限缓冲”——AVPlayer 的 errorLog 在这种情况下不出错，
    /// handleItemFailure 永远等不到，梯子永远不触发）。每 5 秒看一次：
    /// 缓冲末端与播放位置 20 秒都不动、且播放器在等播
    /// （waitingToPlayAtSpecifiedRate）、item 已 ready、且不在 seek/拖动中
    /// → 判死，走 markFailed（stage:.segmentFetch），由 ViewModel 的
    /// D→P 棘轮把该 host 强制改走代理。replaceItem（建新项）时起，
    /// 换项/停播/deinit 时停。
    private var noProgressWatchdogTask: Task<Void, Never>?

    /// MP4 修复 H4：起播从未 ready 看门狗——never-ready 的 item 没有失败、
    /// 没有切线、无限等 0:00（stallKick 与 20 秒无进展看门狗都要求 item
    /// ready）。replaceItem（建新项）时起，换项/停播/deinit 时停。
    private var neverReadyWatchdogTask: Task<Void, Never>?

    private func startNoProgressWatchdog() {
        stopNoProgressWatchdog()
        noProgressWatchdogTask = Task { [weak self] in
            var lastBuffered: Double?
            var lastTime: Double?
            var lastAccessBytes: Int64?
            var stalledSince: Date?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled else { break }
                // 传输层字节（accessLog 累计 numberOfBytesTransferred）：
                // 播单/key/别处分片落袋时涨，缓冲末端不动时也能证明网络还活着。
                let accessBytes = self.currentItem?.accessLog()?.events.reduce(into: Int64(0)) { $0 += $1.numberOfBytesTransferred } ?? 0
                // F32：切后台时停表——后台时间不计入 20 秒（播放器切后台会
                // 暂停，时间/缓冲本来就冻着；不停表等于拿后台时间判死刑）。
                // 基线也一起刷新，回来后从新基线重新计时，不拿后台的旧值
                // 当“冻结”证据。
                if UIApplication.shared.applicationState != .active {
                    stalledSince = nil
                    lastBuffered = self.bufferedEnd
                    lastTime = self.currentTime
                    lastAccessBytes = accessBytes
                    continue
                }
                // 门：用户还想播、在等数据、item 已就绪、且不在 seek/拖动中。
                // 不在门里（暂停/播着/换项中）→ 计时清零，不误判。
                let gated = self.shouldPlay
                    && !self.isScrubbing
                    && !self.isSeekingInFlight
                    && self.seekPhase != .waitingForReplacement
                    && self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    && self.player.currentItem === self.currentItem
                    && self.currentItem?.status == .readyToPlay
                // F32：静默 alone 不判死——时间/缓冲冻住时还要传输层也静默
                // （accessLog 累计字节 5 秒内没涨）才算冻结；播单/key/别处
                // 分片落袋（字节涨、缓冲末端不动）会重置计时，不误杀。
                // 残留局限：单个分片下载途中 accessLog 也不刷新（见
                // captureProgressSnapshot 的注释），慢单片仍可能 20 秒判死；
                // 公开 API 里没有“单片在途”的信号，这是能拿到的最强佐证。
                let frozen = gated
                    && abs(self.bufferedEnd - (lastBuffered ?? self.bufferedEnd)) < 0.05
                    && abs(self.currentTime - (lastTime ?? self.currentTime)) < 0.05
                    && accessBytes == (lastAccessBytes ?? accessBytes)
                lastBuffered = self.bufferedEnd
                lastTime = self.currentTime
                lastAccessBytes = accessBytes
                if frozen {
                    if stalledSince == nil { stalledSince = Date() }
                    if let since = stalledSince, Date().timeIntervalSince(since) >= 20 {
                        // 判死：同 handleItemFailure 的 didMarkFailedURL 护栏，
                        // 同一 URL 只报一次；markFailed 的 D→P 棘轮接手。
                        guard let url = self.lastURL, self.didMarkFailedURL != url else { break }
                        self.didMarkFailedURL = url
                        self.viewModel.markFailed(
                            "分片拉取长时间没有进展（直连分片可能被卡住）",
                            stage: .segmentFetch, failedURL: url
                        )
                        break
                    }
                } else {
                    stalledSince = nil
                }
            }
        }
    }

    private func stopNoProgressWatchdog() {
        noProgressWatchdogTask?.cancel()
        noProgressWatchdogTask = nil
    }

    /// MP4 修复 H4：起播从未 ready 看门狗（1 秒一 tick）。
    /// 门：前台、当前 item、同一代际；瞬态门（暂停/拖动/seek/等替换）只刷新
    /// 基线继续等，不判死（F5——只有身份门才 break）。
    /// 信号：拦截线的 loader 起源字节（originBytesReceived，只记推进启动工作的
    /// 2xx 字节）或 bufferedEnd 增长（HLS 分片 AVPlayer 直接拉、不过 loader，
    /// 靠缓冲末端看进展）；accessLog 排除（403 重试也会让它涨）。
    /// 数：空闲 15 秒（> 12 秒 fetch 超时 + 3 秒余量）；绝对上限
    /// min(90, 45 + 剩余 moov 字节 / EWMA 吞吐 × 2)，45 秒是无吞吐
    /// 样本时的底；上限不追在最后有用字节后 3 秒内（解析宽限）；
    /// 吞吐只在字节开始流动后才参与 pacing（零字节时不给上限加分）。
    /// 上限从本线起播时刻算（viewModel.lineStartupAt，F12），且只累 Active
    /// 的 tick（activeElapsed，F14——后台时间不计入）。
    /// 第二阶段：readyToPlay 后 20 秒仍无首帧也判死——首帧以画面为准
    ///（playerLayer.isReadyForDisplay，F2 Phase 2；无视频轨的纯音频才退回
    ///“在播或时间走了”兜底），20 秒窗口从 ready 与最后有用字节较晚者起算。
    /// 账本已判烧完（isBurned）时不等空闲/上限，立刻判死（F4）。
    /// 判死时先读失败码、再 cancelAllPending（F4——cancel 会清快照），
    /// 再走 markFailed(stage:.segmentFetch)，同一 URL 只报一次。
    private func startNeverReadyWatchdog() {
        stopNeverReadyWatchdog()
        neverReadyWatchdogTask = Task { [weak self] in
            guard let item = self?.currentItem, let generation = self?.viewModel.playGeneration else { return }
            // F12/F14：上限从本线起播时刻算（setCurrent 时置），只累 Active tick。
            var activeElapsed: TimeInterval = max(0, Date().timeIntervalSince(self?.viewModel.lineStartupAt ?? Date()))
            var lastTickAt = Date()
            var lastUsefulByteAt = Date()
            var readySince: Date?
            var lastOriginBytes: Int64 = self?.activeResourceLoader?.originBytesReceived ?? 0
            var lastBuffered: Double = self?.bufferedEnd ?? 0
            // F13：起源字节采样的独立时间戳——吞吐分母只用起源字节两次采样之间
            // 的真实间隔，不混进缓冲末端进展的等待时间。
            var lastOriginSampleAt = Date()
            // EWMA 吞吐（字节/秒）：0.7/0.3；只在字节流动后才有样本。
            var ewmaBytesPerSecond: Double?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { break }
                let now = Date()
                // F14：先量本 tick 间隔；后台分支也刷新 lastTickAt，
                // 回来后不把后台时间算进上限。
                // F24：任务被挂起后回来（间隔远大于 1 秒 tick）——后台时间不计入：
                // 基线刷新到 now（否则 stale 的 lastUsefulByteAt 会立刻触发
                // 15 秒空闲误杀，Phase 2 窗口也会从旧 readySince 起算），
                // tickDelta 按 1 秒算（否则 activeElapsed 一次加进整个后台时长，
                // 回前台即撞上限）。正常 tick 约 1 秒，2 秒是挂起的判定线。
                let rawTickDelta = now.timeIntervalSince(lastTickAt)
                lastTickAt = now
                let tickDelta: TimeInterval
                if rawTickDelta > 2 {
                    lastUsefulByteAt = now
                    readySince = nil
                    lastOriginBytes = self.activeResourceLoader?.originBytesReceived ?? 0
                    lastBuffered = self.bufferedEnd
                    tickDelta = 1
                } else {
                    tickDelta = rawTickDelta
                }
                // F32 同款：切后台停表（后台时间不计入；基线刷新，回来重计）。
                if UIApplication.shared.applicationState != .active {
                    lastUsefulByteAt = now
                    readySince = nil
                    lastOriginBytes = self.activeResourceLoader?.originBytesReceived ?? 0
                    lastBuffered = self.bufferedEnd
                    continue
                }
                activeElapsed += tickDelta
                // F5：身份门（item/代际变了）才 break；瞬态门（暂停/拖动/seek/
                // 等替换）只刷新基线继续等——用户一松手/播一恢复就接着计，不判死。
                guard self.player.currentItem === item,
                      item === self.currentItem,
                      self.viewModel.playGeneration == generation else { break }
                if !self.shouldPlay || self.isScrubbing || self.isSeekingInFlight || self.seekPhase == .waitingForReplacement {
                    lastUsefulByteAt = now
                    lastOriginBytes = self.activeResourceLoader?.originBytesReceived ?? 0
                    lastBuffered = self.bufferedEnd
                    continue
                }
                // F4：账本已判烧完（isBurned）时不等 15 秒空闲/上限，立刻判死——
                // 预算烧完的首帧永远不会来，再等只是拖时间。
                if let loader = self.activeResourceLoader, let url = self.lastURL, loader.isBurned(url: url) {
                    self.failNeverReady(item: item, reason: "播放线路预算已烧完（连续 403）")
                    break
                }
                // 进展信号：拦截线看 loader 起源字节；缓冲末端增长也算进展
                //（HLS 分片不过 loader）。两者都没动才算静默。
                let originBytes = self.activeResourceLoader?.originBytesReceived ?? 0
                var progressed = false
                if originBytes > lastOriginBytes {
                    let delta = Double(originBytes - lastOriginBytes)
                    // F13：吞吐分母用起源字节采样的独立间隔。
                    let elapsed = max(1, now.timeIntervalSince(lastOriginSampleAt))
                    let sample = delta / elapsed
                    ewmaBytesPerSecond = ewmaBytesPerSecond.map { $0 * 0.7 + sample * 0.3 } ?? sample
                    lastOriginSampleAt = now
                    progressed = true
                }
                if self.bufferedEnd > lastBuffered + 0.05 {
                    progressed = true
                }
                if progressed { lastUsefulByteAt = now }
                lastOriginBytes = originBytes
                lastBuffered = self.bufferedEnd
                // Phase 2：已 ready 但 20 秒无首帧。
                if item.status == .readyToPlay {
                    if readySince == nil { readySince = now }
                    // F2 Phase 2：首帧以画面为准——playerLayer.isReadyForDisplay 为 true
                    // 即已出首帧。F22：层还没挂上（nil）是“不知道有没有首帧”，
                    // 不是“没有首帧”——退回旧代理（在播或时间走了），不误杀；
                    // 只有层已挂上且 isReadyForDisplay == false 才判无首帧。
                    // 无视频轨的纯音频也走旧代理。
                    let hasVideo = item.tracks.contains { $0.assetTrack?.mediaType == .video }
                    let hasFirstFrame: Bool
                    if hasVideo, let layer = self.playerLayer {
                        hasFirstFrame = layer.isReadyForDisplay
                    } else {
                        hasFirstFrame = self.player.timeControlStatus == .playing || self.player.currentTime().seconds > 0.5
                    }
                    if hasFirstFrame { break }
                    if let since = readySince {
                        // 20 秒窗口从 ready 与最后有用字节较晚者起算（字节还在流就不判死）。
                        // F25：有视频轨但层还没挂上——首帧状态未知，窗口不判死
                        //（层挂上后恢复；层为 nil 的窗口短暂，若长期为 nil 说明视图已拆、
                        // 代际守卫会停掉看门狗）。
                        let windowStart = max(since, lastUsefulByteAt)
                        if (!hasVideo || self.playerLayer != nil),
                           now.timeIntervalSince(windowStart) >= 20 {
                            self.failNeverReady(item: item, reason: "起播已就绪但 20 秒没有首帧")
                            break
                        }
                    }
                    continue
                }
                guard item.status == .unknown else { break }
                // 空闲 15 秒判死——但有在途取回时不判（F2：预算 moov 单次取回
                // 可长达 30 秒，期间 originBytes 不动；上限仍是 bound）。
                // Round 2：12 秒超时且 0 字节的取回是停滞进展，不是“在途取回”——
                // 最近一次零字节超时晚于最后有用字节时，在途取回不再压住
                // 空闲规则（否则一连串 12 秒零字节超时会让 hasLiveFetch
                // 永远为真、线路永远判不死）。15 秒数字不动。
                let zeroByteTimeoutStall: Bool = {
                    guard let loader = self.activeResourceLoader,
                          let t = loader.lastZeroByteTimeoutAt else { return false }
                    return t > lastUsefulByteAt
                }()
                // 30 秒无有用字节：只在取回真正停滞时判死，不杀慢启动。
                // 单次取回总预算上限 30 秒（data()/stream() 的 deadline 赛跑，
                // 默认 12 秒、moov 放大后封顶 30 秒），且字节只在取回完成时才记
                // （缓冲式取回）——一次 30 秒内的慢取回完成前零字节是正常的，
                // 不能只凭“30 秒零字节”判死。停滞的判定是最老在途取回的年龄：
                // 它已超过 30 秒（超过任何一次取回的最大死线），或根本没有
                // 在途取回，才说明启动已死。15 秒规则仍先行（无在途取回时
                // 15 秒即判死，这里只是它够不到的“在途取回假死”兜底）。
                // 例外：MP4 moov 预取单次可长达 30 秒（F2），有未取完的 moov 时
                // 不判，交给 45 秒绝对上限；HLS 线没有 moov，不受影响。
                // moov 范围还没定位时 remainingMoovBytes 为 nil——那段窗口由
                // 在途取回年龄兜底（定位用的头取回在途且未满 30 秒时不判死）。
                let moovRemaining: Int? = {
                    guard let loader = self.activeResourceLoader,
                          let url = self.lastURL else { return nil }
                    return loader.remainingMoovBytes(for: url)
                }()
                let moovOutstanding = (moovRemaining ?? 0) > 0
                // 调度器排队也不算停滞/空闲：预算取回在调度器里等前序或
                // 限速墙冷却时还没进 fetchUnscheduled，_liveFetchCount 与
                // 最老取回年龄都看不见它；但那不是“没事干”——冷却 ≤10 秒、
                // 前序取回 ≤30 秒死线、单键排队 ≤4 个。零字节超时停滞
                // （zeroByteTimeoutStall）仍压过排队：上一次取回已证实
                // 0 字节超时，排队的重试大概率撞同一堵墙。
                let hasPendingFetch = self.activeResourceLoader?.hasPendingFetch ?? false
                let oldestFetchAge: TimeInterval? = {
                    guard let loader = self.activeResourceLoader,
                          let startedAt = loader.oldestLiveFetchStartedAt else { return nil }
                    return now.timeIntervalSince(startedAt)
                }()
                let fetchStalled: Bool = {
                    if let age = oldestFetchAge { return age > 30 }
                    // 无在途取回：只有调度器里也没排队工作时才算停滞。
                    // 45–90 秒绝对上限仍是兜底。
                    return !hasPendingFetch
                }()
                if !moovOutstanding, fetchStalled, now.timeIntervalSince(lastUsefulByteAt) >= 30 {
                    print("[Watchdog] 30s no-progress fail: fetchAge=\(oldestFetchAge.map { "\(Int($0))s" } ?? "none") moovRemaining=\(moovRemaining.map { String($0) } ?? "nil") sinceLastByte=\(Int(now.timeIntervalSince(lastUsefulByteAt)))s sinceStartup=\(Int(now.timeIntervalSince(self.viewModel.lineStartupAt)))s")
                    self.failNeverReady(item: item, reason: "起播 30 秒没有收到有用数据")
                    break
                }
                if now.timeIntervalSince(lastUsefulByteAt) >= 15,
                   ((!(self.activeResourceLoader?.hasLiveFetch ?? false) && !hasPendingFetch) || zeroByteTimeoutStall) {
                    self.failNeverReady(item: item, reason: "起播长时间没有进展（15 秒无数据）")
                    break
                }
                // 绝对上限：45 秒 + 剩余 moov 字节 / EWMA 吞吐 × 2，封顶 90 秒；
                // 45 秒是无吞吐样本时的底；解析宽限：上限不追在最后有用字节后 3 秒内。
                let remaining = self.activeResourceLoader.flatMap { loader -> Int? in
                    guard let url = self.lastURL else { return nil }
                    return loader.remainingMoovBytes(for: url)
                }
                var ceiling: TimeInterval = 45
                if let remaining, let throughput = ewmaBytesPerSecond, throughput > 0 {
                    ceiling = min(90, 45 + Double(remaining) / throughput * 2)
                }
                // F12/F14：上限从线起播时刻算，只累 Active tick。
                if activeElapsed >= ceiling, now.timeIntervalSince(lastUsefulByteAt) >= 3 {
                    self.failNeverReady(item: item, reason: "起播长时间没有进展（超过起播上限）")
                    break
                }
            }
        }
    }

    private func stopNeverReadyWatchdog() {
        neverReadyWatchdogTask?.cancel()
        neverReadyWatchdogTask = nil
    }

    /// MP4 修复 H4：never-ready 看门狗判死——先读失败码、再取消 loader 的全部在途任务
    ///（旧请求的晚到回调不能再写回新线），再走 markFailed(stage:.segmentFetch)
    /// 复用现有失败路径（切线/重铸/终端都由 ViewModel 定）。同一 URL 只报一次
    ///（didMarkFailedURL 护栏，与 handleItemFailure 同款）。
    /// F4：码必须先读——账本优先（isBurned 判 403，否则读快照状态码），
    /// cancelAllPending 会清掉快照，读晚了就拿不到码，H5 重铸分支开不了。
    private func failNeverReady(item: AVPlayerItem, reason: String) {
        guard item === currentItem else { return }
        guard let url = lastURL, didMarkFailedURL != url else { return }
        didMarkFailedURL = url
        let ownCode: Int?
        if let loader = activeResourceLoader, loader.isBurned(url: url) {
            ownCode = 403
        } else {
            ownCode = activeResourceLoader?.failureSnapshot(for: url)?.statusCode
        }
        activeResourceLoader?.cancelAllPending()
        viewModel.markFailed(
            reason, stage: .segmentFetch,
            httpStatusCode: ownCode, ownHttpStatusCode: ownCode,
            failedURL: url
        )
    }

    /// 起播码率封顶的放开：连续播满 12 秒才放开（800Kbps + 720p → 不限），
    /// 中间一旦暂停/等缓冲就取消重计；每个新 item 重新封顶、重新计时。
    /// 放开只是撤掉“起播求稳”的上限，画质仍由 AVPlayer 按带宽自适应。
    private func scheduleCapLift() {
        guard !capsLifted, currentItem != nil else { return }
        capLiftTask?.cancel()
        capLiftTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled else { return }
            guard self.player.timeControlStatus == .playing,
                  let item = self.currentItem, item.status == .readyToPlay else { return }
            item.preferredPeakBitRate = 0
            item.preferredPeakBitRateForExpensiveNetworks = 0
            item.preferredMaximumResolution = .zero
            self.capsLifted = true
        }
    }

    /// accessLog 采样（DEBUG 日志用）：卡顿到底是带宽不够还是首字节延迟，
    /// 看 observedBitrate（实测带宽）和 numberOfStalls（卡顿次数）才知道，
    /// 不能只凭感觉加缓冲。采样本身不影响播放。
    /// errorLog 也被动采（PlaybackPreflight 的一部分）：只在有错误事件时打印，
    /// 供定位播单/key/分片是哪一层先死。
    private func sampleAccessLog(_ item: AVPlayerItem) {
        guard let event = item.accessLog()?.events.last else { return }
        #if DEBUG
        print("[HLS] observedBitrate=\(Int(event.observedBitrate)) indicatedBitrate=\(Int(event.indicatedBitrate)) stalls=\(event.numberOfStalls) uri=\(event.uri ?? "")")
        if let errorEvent = item.errorLog()?.events.last, errorEvent.errorStatusCode != 0 {
            print("[HLS] errorLog domain=\(errorEvent.errorDomain ?? "") code=\(errorEvent.errorStatusCode) comment=\(errorEvent.errorComment ?? "")")
        }
        #endif
    }

    private func handlePeriodicTime(_ time: CMTime) {
        // 拖动或精确 seek 在途时不回写 currentTime，免得滑块/时间码跳回旧位置。
        if !isScrubbing && !isSeekingInFlight, time.seconds.isFinite {
            currentTime = time.seconds
        }
        if let item = currentItem {
            updateDuration(item)
            updateBuffered(item)
            // 兜底：item 万一进了 failed、KVO/通知又没抓到（回调丢了），
            // 这里每 0.25 秒扫一次也能发现，立刻走失败切线；handleItemFailure
            // 自带“同一 URL 只认一次” guard，重复调无害。
            if item.status == .failed {
                // Stage 2 重建的 item 也失败：seek 恢复已穷尽，终端失败，不再走切线。
                if seekPhase == .waitingForReplacement {
                    failSeek("Replacement item failed")
                } else {
                    handleItemFailure(item)
                }
            }
            // 每 2 秒采一次 accessLog（8 次 × 0.25 秒），同时采 seek 进展
            //（只在前台走，切后台冻结，与看门狗一致）。
            accessLogSampleCount += 1
            if accessLogSampleCount >= 8 {
                accessLogSampleCount = 0
                sampleAccessLog(item)
                sampleSeekProgress(item)
            }
        }
        // MP4 修复 H6：起播阶段进度推送（DetailView 的状态文案用）——
        // 只在 viewModel.status == .loading 时推，只在值变了才写（免得
        // 每 0.25 秒都触发 SwiftUI 刷新）；.waitingFirstFrame 绝不被这里盖掉（F6）。
        // 分母是起播目标（64KB 头 + 已知 moov），不是整文件长；moov 未知时不设总长，
        // 只推字节数（F6）。
        if viewModel.status == .loading, viewModel.loadingStage != .waitingFirstFrame,
           let loader = activeResourceLoader, let url = lastURL {
            let bytes = loader.originBytesReceived
            let total: Int64? = loader.moovRange(for: url).map { Int64(65536 + $0.count) }
            if bytes > 0 && (viewModel.loadingProgressBytes != bytes || viewModel.loadingStage != .fetching || viewModel.loadingProgressTotalBytes != total) {
                viewModel.loadingProgressBytes = bytes
                viewModel.loadingStage = .fetching
                viewModel.loadingProgressTotalBytes = total
            }
        }
    }

    private func updateDuration(_ item: AVPlayerItem) {
        let d = item.duration.seconds
        if d.isFinite && d > 0 { duration = d }
    }

    private func updateBuffered(_ item: AVPlayerItem) {
        let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
        guard !ranges.isEmpty else {
            bufferedEnd = 0
            lastBufferedEnd = 0
            return
        }
        // 优先取包含当前播放点的区间（seek 后缓冲段会变），没有才取最后一段；
        // 直接赋值、不做 max，避免缓冲条卡在旧位置下不来。
        let refTime = CMTime(seconds: currentTime, preferredTimescale: 600)
        if let matching = ranges.first(where: { $0.containsTime(refTime) }) {
            let end = CMTimeAdd(matching.start, matching.duration).seconds
            if end.isFinite { bufferedEnd = end }
        } else if let last = ranges.last {
            let end = CMTimeAdd(last.start, last.duration).seconds
            if end.isFinite { bufferedEnd = end }
        }
        // 正常播放时缓冲末端的跳变步长 ≈ 一个分片时长（HLS 按完整分片提交区间）：
        // 只在非 seek/非拖动时采，跳变在 2–12 秒内才认（一次来两片会跳 16 秒以上，
        // 那不是单片时长，不采）。供 seek 容差用；采不到就走时长默认值。
        if !isSeekingInFlight && !isScrubbing, lastBufferedEnd > 0 {
            let jump = bufferedEnd - lastBufferedEnd
            if jump >= 2.0 && jump <= 12.0 {
                observedSegmentDurationSeconds = jump
            }
        }
        lastBufferedEnd = bufferedEnd
    }

    /// 播失败只认一次（同一条 URL）：KVO .failed 和失败通知可能先后都到，
    /// 重复报会把刚切上的下一条线也误标失败。走 viewModel.markFailed() 自动切下一条线。
    /// -12881 检测（分片需头信号）：拦截器只拦播单+key，分片是 AVPlayer 直接拉的；
    /// 分片要头时这里报 -12881，以 .segmentFetch 分层报给 markFailed，
    /// 由它回退 hls.js / 升级回环代理（见 markFailed 的 D → P → J）。
    /// 账本：失败时把 AVPlayer 自身的 errorLog URI 与 accessLog 记下来
    ///（绕过判定与分层诊断用），先记日志、再报失败。
    private func handleItemFailure(_ item: AVPlayerItem?) {
        // 拦截旧 item 的迟到失败回调；Stage 2 重建失败由 failSeek 接管，不误触发切线。
        guard let item, item === currentItem else { return }
        if seekPhase == .waitingForReplacement {
            failSeek("Replacement item failed")
            return
        }
        guard let url = lastURL, didMarkFailedURL != url else { return }
        didMarkFailedURL = url
        // 账本：把 AVPlayer 自身的 errorLog/accessLog 记下来（绕过判定与分层诊断用）。
        // errorLog 的 URI 是 AVPlayer 实际请求失败的地址；accessLog 的 serverAddress
        // 说明实际连到了哪台 IP、有没有换过服务器。
        let errorEvent = item.errorLog()?.events.last
        let accessEvent = item.accessLog()?.events.last
        viewModel.recordPlayerLogs(
            errorURI: errorEvent?.uri,
            serverAddress: accessEvent?.serverAddress,
            addressChanges: Int(accessEvent?.numberOfServerAddressChanges ?? 0)
        )
        // FairPlay（skd://）：拦截器或代理已在播单里见到，报明确错误，不走通用失败文案。
        if viewModel.resourceLoader?.encounteredFairPlay == true || viewModel.proxyEncounteredFairPlay {
            viewModel.markFailed("这条线路用了 FairPlay 加密（skd://），当前播放器不支持，请换一条线路", failedURL: url)
            return
        }
        let nsError = item.error as NSError?
        if nsError?.code == -12881 {
            viewModel.markFailed("播放数据拉取失败", stage: .segmentFetch, failedURL: url)
            return
        }
        // HTTP 状态码从 errorLog 取（404 这类 HTTP 失败 errorStatusCode 就是状态码，
        // 非 HTTP 错误时为 0）；拿不到就按失败 URL 查拦截器记的快照——先查
        // errorLog URI，再查本线 URL（R6-1：不再读“最近一次”失败状态码，
        // 那是本线最近一次失败 fetch 的记录，并发分片失败时会借到别的请求的
        // 状态码；两处都查不到就留 nil，404 判定走通用梯子）。
        // 传给 markFailed 做 404 判定：404 不走同线引擎升级，直接切备用线。
        let httpStatusCode = (errorEvent?.errorStatusCode).flatMap { $0 > 0 ? $0 : nil }
            ?? errorEvent?.uri.flatMap { URL(string: $0) }
                .flatMap { viewModel.resourceLoader?.failureSnapshot(for: $0)?.statusCode }
            ?? viewModel.resourceLoader?.failureSnapshot(for: url)?.statusCode
        // 本次失败自己的 HTTP 状态码（C-P1c）：errorLog 的 errorStatusCode 优先；
        // 拦截器线的失败 errorLog 里没有 HTTP 状态（loader finish 时给的是自定义域
        // NSError），这时取 item.error——domain 是 HLSResourceLoader 时 code 就是
        // 本次失败的 HTTP 状态（httpError/keyAuthError 构造时 code = status）。
        // 不用 loader 的 lastFailureStatusCode：那是本线最近一次失败 fetch 的记录，
        // 播单重载 403 被容忍后仍残留，会让之后无关的失败误走重铸。
        // 只传给 markFailed 的重铸判定用；404 判定仍用上面按失败 URL 查的那个。
        let ownStatusCode: Int? = {
            if let code = (errorEvent?.errorStatusCode).flatMap({ $0 > 0 ? $0 : nil }) { return code }
            if let nsError = item.error as NSError?, nsError.domain == "HLSResourceLoader", nsError.code > 0 {
                return nsError.code
            }
            return nil
        }()
        // 重铸续播候选点（C-P1c）：只算、不置——置不置由 markFailed 的重铸分支
        // 决定（见 Playback.pendingRecastResumeSeconds）：失败点只认 >1 秒的
        //（0:00 附近失败本来就从头播）。
        let recastCandidateSeconds: Double? = {
            let t = player.currentTime()
            return (t.seconds.isFinite && t.seconds > 1) ? t.seconds : nil
        }()
        let detail = item.error?.localizedDescription ?? "未知错误"
        viewModel.markFailed("这条线路播放失败（\(detail)）", httpStatusCode: httpStatusCode, ownHttpStatusCode: ownStatusCode, recastCandidateSeconds: recastCandidateSeconds, failedURL: url)
    }

    /// 播到片尾：停在 0:00（不循环、不续播），控制条常显，等用户再点播放。
    private func handleDidPlayToEnd() {
        invalidateSeekOperation()
        // 播完即用户意图 = 不播：不清 shouldPlay 的话，复位 seek 后一旦进
        // waiting，2 秒 stallKick 会按 shouldPlay 补 play()，违背“不自动续播”铁律。
        shouldPlay = false
        player.pause()
        stallKickTask?.cancel()
        stallKickTask = nil
        isPlaying = false
        isLoading = false
        controlsVisible = true
        player.currentItem?.cancelPendingSeeks()
        // 片尾复位是位置重置、不是用户快进：唯一保留在状态机之外的直接 seek。
        // 回调只认当初那一项、且不在拖动中：换片/拖动途中回来的旧回调把
        // currentTime 写 0 会打掉新片时间或用户刚拖到的位置。
        let finishedItem = currentItem
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentItem === finishedItem, !self.isScrubbing else { return }
                self.currentTime = 0
            }
        }
    }

    // MARK: - 播放 / 暂停 / 安全精确快进（Seek 状态机）

    func togglePlayPause() {
        if isPlaying {
            pauseByUser()
        } else {
            playByUser()
        }
    }

    /// 用户点暂停：只改意图并 pause，不取消在途 seek——seek 完成后
    /// completeSeek 按 live shouldPlay 决定不续播，seek 本身仍会落点。
    /// 例外：seek 已落点、仅在等起播/踢活时，用户主动暂停直接收尾，
    /// 不让看门狗在暂停态触发重建。
    func pauseByUser() {
        shouldPlay = false
        player.pause()
        if let phase = seekPhase {
            switch phase {
            case .waitingForPlayback, .kickingPlayback:
                invalidateSeekOperation()
            case .seeking, .waitingForReplacement:
                break
            }
        }
        isLoading = false
        controlsVisible = true
    }

    /// 用户点播放：只改意图；seek 在途时不直接 play()，等 seek 完成时
    /// completeSeek 按 live shouldPlay 续播，避免 play 与 seek 抢跑。
    /// 若此前因 failSeek 导致当前 item 处于 .failed，点播放时重建 item 恢复，避免永久死播。
    func playByUser() {
        shouldPlay = true
        if currentItem?.status == .failed, let url = lastURL {
            let target = currentTime > 1 ? CMTime(seconds: currentTime, preferredTimescale: 600) : nil
            let loader = (lastEngine == .nativeIntercepted) ? (activeResourceLoader ?? viewModel.resourceLoader) : nil
            replaceItem(url, headers: lastHeaders, resumeAt: target, resourceLoader: loader)
        } else if !isSeekingInFlight && !isScrubbing {
            player.play()
        }
        showControlsTemporarily()
    }

    /// 1. 开始拖进度条：记录意图、作废旧 seek 操作（含待恢复的重建定位）、暂停播放器，但绝不发 seek。
    func beginScrub() {
        isScrubbing = true
        wasPlayingBeforeScrub = shouldPlay
        invalidateSeekOperation()
        pendingResumeAt = nil
        pendingResumeIsContentStart = false
        pendingSeekRecoveryAttempt = nil
        stallKickTask?.cancel()
        hideTask?.cancel()
        controlsVisible = true
        player.pause()
    }

    /// 2. 拖动中：只更新 UI 时间显示，绝不调用 AVPlayer.seek（避免 60Hz 零容差请求风暴把 HLS 管线卡死）。
    func scrub(to seconds: Double) {
        guard duration > 0 else { return }
        let clamped = min(max(seconds, 0), duration)
        currentTime = clamped
    }

    /// 3. 松手：发出唯一一次精确 seek（自适应容差），仅在 seek 完成且用户仍想播时 play()，
    /// 并挂前台自适应预算看门狗（预算 22–45 秒、总账 60 秒封顶；到期只重建一次或回退，
    /// 缓冲信号绝不延长）。
    /// 若 item 仍在重建（.unknown）则更新 pendingResumeAt，等就绪后跳到最新目标，不丢用户操作；
    /// item 已 .failed 则重建 item 到目标时间。
    func endScrub(to seconds: Double) {
        isScrubbing = false
        let resume = wasPlayingBeforeScrub
        shouldPlay = resume
        let clamped = duration > 0 ? min(max(seconds, 0), duration) : max(seconds, 0)
        if duration > 0 {
            currentTime = clamped
        }
        guard let item = currentItem, duration > 0 else {
            if resume { player.play() }
            return
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        switch item.status {
        case .readyToPlay:
            seekGeneration &+= 1
            performSeek(to: target, phase: .seeking(attempt: 1), isNewUserSeek: true)
        case .unknown:
            pendingResumeAt = target
            pendingResumeIsContentStart = false // 用户拖动的目标，不是正片起点
            pendingSeekRecoveryAttempt = nil
            isLoading = true
        case .failed:
            if let url = lastURL {
                let loader = (lastEngine == .nativeIntercepted) ? (activeResourceLoader ?? viewModel.resourceLoader) : nil
                replaceItem(url, headers: lastHeaders, resumeAt: target, resourceLoader: loader)
            }
        @unknown default:
            break
        }
    }

    /// 执行单次串行精确 seek（自适应容差 + 代际号/阶段令牌防旧回调 +
    /// 前台自适应预算看门狗 + 2 秒进展采样）。
    /// 单一 seek 入口：除片尾复位外，所有 AVPlayer.seek 都走这里。
    /// 没有 5 秒兜底 Task：seek 回调 5 秒不回时强制 completeSeek 是本次
    /// 事故的根因之一——它用 player.currentTime() 发布的陈旧时间把进度条
    /// 打回旧位置，还会把未落点的 item 强制 play() 回 0:00；
    /// 回调不回时由看门狗 + 进展采样接管（重建/回退），不伪造完成。
    /// - isNewUserSeek：一次全新的用户 seek（松手/新一集续播）——重置绝对起点、
    ///   预算、总硬上限与重建/踢活/回退标志，并记 lastGood = 当前播放点；
    ///   重试/踢活/回退/重建后 seek 一律 false，绝对时间绝不重置。
    /// - attemptBudget：非 nil 时把单次尝试截止重设为 min(现在 + 该值, 总硬上限)
    ///   （重建后 seek 与回退 seek 用；重试/踢活传 nil，复用剩余尝试时间）。
    private func performSeek(
        to targetTime: CMTime, phase: SeekPhase,
        isNewUserSeek: Bool = false, attemptBudget: TimeInterval? = nil
    ) {
        let operation = seekGeneration
        let now = ProcessInfo.processInfo.systemUptime
        if isNewUserSeek {
            seekStartUptime = now
            seekBudgetSeconds = adaptiveSeekTimeout()
            seekAttemptDeadlineUptime = now + seekBudgetSeconds
            seekHardDeadlineUptime = now + Self.seekHardCapSeconds
            seekBackgroundedUptime = nil
            seekRebuildUsed = false
            seekKicked = false
            seekReverting = false
            seekDeadPipe = false
            seekCoveredSinceUptime = nil
            // 终端失败判定基线：只认本次 seek 之后新增的 errorLog 事件。
            seekErrorLogBaselineCount = player.currentItem?.errorLog()?.events.count ?? 0
            let current = player.currentTime()
            seekLastGoodSeconds = (current.isNumeric && current.seconds.isFinite) ? current.seconds : 0
        }
        if let attemptBudget {
            seekAttemptDeadlineUptime = min(now + attemptBudget, seekHardDeadlineUptime)
        }
        seekPhaseToken &+= 1
        let token = seekPhaseToken
        seekPhase = phase
        seekTarget = targetTime
        seekAppliedToleranceSeconds = seekToleranceSeconds()
        isSeekingInFlight = true
        isLoading = true

        // cancelPendingSeeks 只在新用户操作（attempt 1）时调用：
        // 重试（attempt 2）与重建后（attempt 3）路径不取消——
        // 前者回调已回、无在途 seek；后者是全新 item、无旧 seek 可取。
        if case .seeking(attempt: 1) = phase {
            player.currentItem?.cancelPendingSeeks()
        }

        // 看门狗基线：每次发 seek 都重采样，供死管道判定作起点。
        // 最近进展时刻初值 = 0（“还没观测到进展”）：2 秒采样发现增长才刷新。
        seekProgressBaseline = captureProgressSnapshot()
        seekPreviousProgressSnapshot = seekProgressBaseline
        seekLastProgressUptime = 0
        seekDeadPipe = false
        seekCoveredSinceUptime = nil

        // 看门狗按剩余尝试时间武装（不是每次都发满额预算）：
        // 剩余时间已耗尽时不发 seek（发了也没时间等），直接武装一个立即到期的
        // 看门狗，让 advanceSeekRecovery 当场决策重建/回退。
        let remaining = remainingAttemptTime()
        guard remaining > 0 else {
            startSeekWatchdog(operation: operation, token: token, timeout: 0)
            return
        }
        startSeekWatchdog(operation: operation, token: token, timeout: remaining)

        let tolerance = CMTime(seconds: seekAppliedToleranceSeconds, preferredTimescale: 600)
        player.seek(to: targetTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self,
                      self.seekGeneration == operation,
                      self.seekPhaseToken == token,
                      self.isSeekingInFlight,
                      self.seekPhase == phase,
                      !self.isScrubbing else { return }
                if finished {
                    self.completeSeek(operation: operation, fromPhase: phase)
                } else {
                    self.handleSeekReturnedFalse(operation: operation, phase: phase)
                }
            }
        }
    }

    /// seek 真实回调 finished==true：这就是成功（Claude）——落点只记日志，
    /// 不因落点离目标远就拒绝：finished==true 但落点超容差时，旧代码把进度条
    /// 锁在目标、只重武 3 秒看门狗，是早拖卡死的锁存器之一；现在直接接受，
    /// 把 UI 回写到真实 currentTime，用户不满意可以再拖。
    /// 播不播以 live shouldPlay 为准（用户在 seek 中途点暂停/播放都以最新意图为准）。
    /// 若用户仍想播，切到 .waitingForPlayback 并保持看门狗运行直到 timeControlStatus
    /// 真正进入 .playing（play() 后若卡在 waiting，看门狗按阶段升级兜底）。
    private func completeSeek(operation: UInt64, fromPhase: SeekPhase) {
        // 回退 seek 完成：用户那次 seek 本来就没成功，回退只是回到好位置——
        // 终端收尾（回写真实时间、按意图恢复播放/暂停），不再进 waitingForPlayback。
        if seekReverting {
            finishSeek(success: false)
            return
        }
        let actual = player.currentTime()
        let tol = seekAppliedToleranceSeconds
        if actual.isNumeric, actual.seconds.isFinite {
            #if DEBUG
            if abs(actual.seconds - seekTarget.seconds) > tol {
                print("[Seek] far landing (accepted): actual=\(actual.seconds) target=\(seekTarget.seconds) tol=\(tol)")
            }
            #endif
            currentTime = actual.seconds
            seekLastGoodSeconds = actual.seconds
        } else {
            currentTime = seekTarget.seconds
        }
        if shouldPlay && !isScrubbing {
            let attempt = attempt(of: fromPhase)
            seekPhaseToken &+= 1
            let token = seekPhaseToken
            seekPhase = .waitingForPlayback(attempt: attempt)
            isSeekingInFlight = true
            isLoading = true
            player.play()
            if player.timeControlStatus == .playing {
                playbackDidBecomeActive()
            } else {
                // 等起播的等待：重建后 seek（attempt 3）上限 8 秒（目标分片在重建前
                // 已确认下载过，已缓冲还卡 waiting 说明是起播卡住，不是下载慢）；
                // 初次/重试 seek至少给 8 秒起播宽限；一律受总硬上限约束。
                // 硬上限已耗尽时不再武装看门狗——seek 本身已成功，直接按已起播收尾，
                // 起播慢由 stallKick 接手，不把一次成功的 seek 回退掉。
                let playbackWait: TimeInterval
                if attempt == 3 {
                    playbackWait = min(Self.seekBufferedWaitTimeoutSeconds, remainingHardCapTime())
                } else {
                    playbackWait = min(max(remainingAttemptTime(), Self.seekBufferedWaitTimeoutSeconds), remainingHardCapTime())
                }
                if playbackWait > 0 {
                    startSeekWatchdog(operation: operation, token: token, timeout: playbackWait)
                } else {
                    playbackDidBecomeActive()
                }
            }
        } else {
            finishSeek(success: true)
        }
    }

    /// seek 真实回调 finished==false：代际有效却回 false，说明被 item 状态变化
    /// 或 replace 打断（Claude）——踢活一次（cancelPendingSeeks 后重发同一目标，
    /// 不重置绝对预算）；踢过一次还回 false 就直接回退，不再等看门狗。
    /// 回退 seek 回 false：回退本身失败，进终端收尾。
    private func handleSeekReturnedFalse(operation: UInt64, phase: SeekPhase) {
        guard operation == seekGeneration,
              isSeekingInFlight,
              seekPhase == phase else { return }
        if seekReverting {
            finishSeek(success: false)
            return
        }
        if case let .seeking(attempt: attempt) = phase, attempt == 1, !seekKicked {
            seekKicked = true
            player.currentItem?.cancelPendingSeeks()
            performSeek(to: seekTarget, phase: .seeking(attempt: 2))
        } else {
            giveUpSeek()
        }
    }

    /// 播放器真正进入 .playing 后由 handleTimeControlStatus 调用，解除 seek 看门狗。
    /// 正在播的位置就是好位置，记下来供下一次 seek 回退用。
    private func playbackDidBecomeActive() {
        isSeekingInFlight = false
        seekPhase = nil
        isLoading = false
        stopSeekWatchdog()
        let now = player.currentTime()
        if now.isNumeric, now.seconds.isFinite {
            seekLastGoodSeconds = now.seconds
        }
    }

    /// 作废当前 seek 操作：代际号与阶段令牌 +1（旧回调/旧看门狗失效）、停看门狗、
    /// 取消待处理 seek、清在途标志。不改 shouldPlay、不暂停播放器。
    private func invalidateSeekOperation() {
        seekGeneration &+= 1
        seekPhaseToken &+= 1
        stopSeekWatchdog()
        player.currentItem?.cancelPendingSeeks()
        isSeekingInFlight = false
        seekPhase = nil
        seekReverting = false
        seekDeadPipe = false
        seekCoveredSinceUptime = nil
    }

    /// 看门狗到期时的决策（Claude 的 onDeadline + 回退）：
    /// 延长分支已删——旧代码“最近 4 秒有进展就 +10 秒，不设上限”是早拖卡死的
    /// 放大器：首帧后几秒起播缓冲一直在旧播放点前方落袋，进展信号恒真，
    /// 看门狗永远走不到重建。缓冲信号现在只当负证据（死管道判定，见
    /// sampleSeekProgress），绝不当 seek 进展。
    /// 顺序：暂停态作废 → 终端 HTTP 失败（401/403/404/410）直接回退 →
    /// .seeking 阶段目标已覆盖且没踢过则轻踢一次 → 重建三条件（仅一次）
    /// → 其余一律回退到上一个好位置。
    private func advanceSeekRecovery(operation: UInt64, phase: SeekPhase, reason: String) {
        guard operation == seekGeneration,
              isSeekingInFlight,
              seekPhase == phase else { return }
        stopSeekWatchdog()

        // 暂停态：绝不触发重 seek/重建/踢活——直接作废这次 seek（停在当前位置，
        // 不清 shouldPlay、不暂停播放器；用户再点播放就从当前位置播，不挂死）。
        // 正常播放态才进下面的踢活/重建/回退。
        // 注意：pauseByUser 只在 .waitingForPlayback/.kickingPlayback 作废，
        // .seeking 阶段用户点暂停时 seek 还在途，所以这里必须再拦一道。
        guard shouldPlay else {
            #if DEBUG
            print("[Seek] watchdog expired while paused (\(reason)), abandoning seek")
            #endif
            invalidateSeekOperation()
            return
        }

        // 诊断先行：读 errorLog/accessLog，区分网络慢 vs 终端失败（Claude）。
        // 终端 HTTP 失败（401/403/404/410）时重建同一条线只会再撞一次，
        // 直接回退（seek-404 修复轮：404 以前不进这分支、看门狗认不出）。
        #if DEBUG
        if let errorEvent = player.currentItem?.errorLog()?.events.last {
            print("[Seek] watchdog expired: errorLog domain=\(errorEvent.errorDomain ?? "") code=\(errorEvent.errorStatusCode) uri=\(errorEvent.uri ?? "")")
        }
        if let accessEvent = player.currentItem?.accessLog()?.events.last {
            print("[Seek] watchdog expired: observedBitrate=\(Int(accessEvent.observedBitrate)) stalls=\(accessEvent.numberOfStalls)")
        }
        #endif
        if seekHasTerminalHTTPFailure() {
            giveUpSeek()
            return
        }

        let covered = isTimeBufferedNear(seekTarget)
        switch phase {
        case .seeking:
            // 目标已覆盖且没踢过 → 轻踢一次（cancelPendingSeeks 后重发同一目标），
            // 8 秒窗口且受总硬上限约束；踢过一次就不再踢。
            if covered, !seekKicked, !seekReverting, remainingHardCapTime() > Self.seekRevertTimeoutSeconds {
                seekKicked = true
                player.currentItem?.cancelPendingSeeks()
                performSeek(
                    to: seekTarget, phase: phase,
                    attemptBudget: min(Self.seekRevertTimeoutSeconds, remainingHardCapTime())
                )
                return
            }
            // 重建三条件（Claude）：item 已 failed / 死管道 / 目标已覆盖且踢过一次仍无完成。
            // 其余情况就是“数据到得慢”，重建只会把下了一半的分片丢掉重来——回退。
            if seekRebuildWorthIt(covered: covered),
               !seekRebuildUsed, !seekReverting,
               isTargetSeekable(), remainingHardCapTime() > 10 {
                seekRebuildUsed = true
                rebuildSeekItem(operation: operation, reason: reason)
                return
            }
            giveUpSeek()
        case .waitingForPlayback, .kickingPlayback:
            let attempt = attempt(of: phase)
            // seek 已落点、只是在等起播：目标已缓冲 → 踢活播放（playImmediately），
            // 已在踢活阶段且踢活没起效 → 不再重复踢活，进重建/回退。
            if covered {
                if case .kickingPlayback = phase {
                    if seekRebuildWorthIt(covered: covered),
                       !seekRebuildUsed, !seekReverting,
                       isTargetSeekable(), remainingHardCapTime() > 10 {
                        seekRebuildUsed = true
                        rebuildSeekItem(operation: operation, reason: reason)
                        return
                    }
                    giveUpSeek()
                    return
                }
                let kickTimeout = min(Self.seekKickGraceSeconds, remainingHardCapTime())
                guard kickTimeout > 0 else {
                    giveUpSeek()
                    return
                }
                seekPhaseToken &+= 1
                let token = seekPhaseToken
                seekPhase = .kickingPlayback(attempt: attempt)
                player.playImmediately(atRate: 1.0)
                if player.timeControlStatus == .playing {
                    playbackDidBecomeActive()
                } else {
                    startSeekWatchdog(operation: operation, token: token, timeout: kickTimeout)
                }
                return
            }
            // 目标未缓冲：seek 已落点但目标区间没缓冲，起播等不到数据——回退。
            giveUpSeek()
        case .waitingForReplacement:
            // 重建等就绪的窗口到期：新 item 没起来，终端失败。
            failSeek("Replacement item timed out: \(reason)")
        }
    }

    /// 重建 item（仅一次；调用方已按三条件判定值得重建，这里只执行）。
    /// 优先复用旧 item 的 asset（AVPlayerItem(asset: oldItem.asset)）：只丢 item
    /// 状态，保留已解析的播单与密钥；只有怀疑连接或 URL 本身有问题时才该换新
    /// AVURLAsset——本轮不做那档（死管道的重建也走复用：新 item 的加载请求
    /// 本来就是新的 URLSession 任务，有机会换连接）。
    /// 重建 item 也挂进展采样看门狗（handleItemStatus 就绪后 performSeek
    /// 会重建基线并重武预算；就绪窗口内未就绪则 failSeek）。
    private func rebuildSeekItem(operation: UInt64, reason: String) {
        guard let url = lastURL, let oldItem = currentItem else {
            failSeek("Seek stalled and no item to rebuild: \(reason)")
            return
        }
        seekPhaseToken &+= 1
        let token = seekPhaseToken
        seekPhase = .waitingForReplacement
        pendingSeekRecoveryAttempt = 3
        let loader = (lastEngine == .nativeIntercepted) ? (activeResourceLoader ?? viewModel.resourceLoader) : nil
        replaceItem(
            url,
            headers: lastHeaders,
            resumeAt: seekTarget,
            resourceLoader: loader,
            preserveSeekRecovery: true,
            reuseAsset: oldItem.asset
        )
        // 重建 item 的就绪窗口：自适应预算与剩余硬上限取小，绝不超 60 秒总账。
        startSeekWatchdog(
            operation: operation, token: token,
            timeout: min(adaptiveSeekTimeout(), remainingHardCapTime())
        )
    }

    /// 回退到上一个好位置（Claude 的 giveUp）：旧位置的缓冲通常还在，几乎瞬时；
    /// 回退再失败就进终端失败（finish，不再循环）。
    /// 好位置就是起点（≤1 秒）或硬上限已耗尽时不发回退 seek，直接终端收尾——
    /// 播放器本来就在起点附近，再 seek 一次没有意义。
    private func giveUpSeek() {
        guard !seekReverting, seekLastGoodSeconds > 1,
              let item = player.currentItem, remainingHardCapTime() > 0 else {
            finishSeek(success: false)
            return
        }
        seekReverting = true
        stopSeekWatchdog()
        item.cancelPendingSeeks()
        let attempt = seekPhase.map { attempt(of: $0) } ?? 1
        seekTarget = CMTime(seconds: seekLastGoodSeconds, preferredTimescale: 600)
        performSeek(
            to: seekTarget, phase: .seeking(attempt: attempt),
            attemptBudget: min(Self.seekRevertTimeoutSeconds, remainingHardCapTime())
        )
    }

    /// Seek 终局（Claude 的 finish）：确定性清状态、回写真实时间、按意图恢复播放/暂停。
    /// success==true 时更新 lastGood；回退完成时 success==false（用户那次 seek
    /// 本来就没成功，lastGood 本来就是回退目标，不用更新）。
    /// 从不擅自决定播或停：只恢复用户当时的意图（shouldPlay）。
    private func finishSeek(success: Bool) {
        stopSeekWatchdog()
        seekGeneration &+= 1
        seekPhaseToken &+= 1
        isSeekingInFlight = false
        seekPhase = nil
        seekReverting = false
        isLoading = false
        let now = player.currentTime()
        if now.isNumeric, now.seconds.isFinite {
            currentTime = now.seconds
            if success { seekLastGoodSeconds = now.seconds }
        }
        if shouldPlay { player.play() } else { player.pause() }
    }

    /// 剩余单次尝试时间（秒）：attempt 截止减现在；未设过时退回自适应预算（防御）。
    private func remainingAttemptTime() -> TimeInterval {
        guard seekAttemptDeadlineUptime > 0 else { return adaptiveSeekTimeout() }
        return max(0, seekAttemptDeadlineUptime - ProcessInfo.processInfo.systemUptime)
    }

    /// 剩余总硬上限时间（秒）：60 秒总账减已用；未设过时退回 60 秒（防御）。
    private func remainingHardCapTime() -> TimeInterval {
        guard seekHardDeadlineUptime > 0 else { return Self.seekHardCapSeconds }
        return max(0, seekHardDeadlineUptime - ProcessInfo.processInfo.systemUptime)
    }

    /// 重建值不值得（Claude 的三条件）：item 已 failed / 死管道 /
    /// 目标已覆盖且踢过一次仍无 completion。其余情况一律回退。
    private func seekRebuildWorthIt(covered: Bool) -> Bool {
        player.currentItem?.status == .failed || seekDeadPipe || (covered && seekKicked)
    }

    /// 目标在不在可 seek 范围内（Claude）：VOD 的 seekableTimeRanges 几乎恒真，
    /// 检查基本是空的；ranges 为空（item 未就绪）时不拦，由 performSeek 的
    /// clamp 兜底。
    private func isTargetSeekable() -> Bool {
        guard let item = player.currentItem else { return false }
        let ranges = item.seekableTimeRanges
        if ranges.isEmpty { return true }
        return ranges.contains { $0.timeRangeValue.containsTime(seekTarget) }
    }

    /// 把目标夹进可 seek 范围（Claude 的 clamp）：VOD 的真正用途是夹到
    /// duration - 0.5s，避免 seek 到尾部立即 ended；ranges 有值且目标不在
    /// 其中时，落到最近区间的端点。
    private func clampToSeekable(_ time: CMTime, for item: AVPlayerItem) -> CMTime {
        let seconds = time.seconds
        guard seconds.isFinite else { return .zero }
        let d = item.duration.seconds
        var s = d.isFinite ? min(max(0, seconds), max(0, d - 0.5)) : max(0, seconds)
        let ranges = item.seekableTimeRanges.map(\.timeRangeValue)
        if !ranges.isEmpty {
            let t = CMTime(seconds: s, preferredTimescale: 600)
            if !ranges.contains(where: { $0.containsTime(t) }) {
                if let range = ranges.filter({ $0.start.seconds <= s }).max(by: { $0.start.seconds < $1.start.seconds }) {
                    s = max(range.start.seconds, min(s, range.start.seconds + range.duration.seconds - 0.5))
                } else if let first = ranges.min(by: { $0.start.seconds < $1.start.seconds }) {
                    s = first.start.seconds
                }
            }
        }
        return CMTime(seconds: max(0, s), preferredTimescale: 600)
    }

    /// 本次 seek 是否撞上终端 HTTP 失败（seek-404 修复轮，原
    /// seekHasAuthFailure 只认 401/403）：401/403 授权失败、404/410
    /// 分片不存在/被门控（pornhub 分片无 Referer 回 404 即此类）——
    /// 重建同一条线、重发同一目标都只会再撞一次，直接回退上一个好位置，
    /// 不等看门狗把踢活/重建预算烧完。
    /// 只认本次 seek 发起后新增的事件（seekErrorLogBaselineCount 基线）：
    /// errorLog 在 item 生命周期内累积，陈旧事件不能算这次 seek 的账。
    /// 当前条数小于基线 = item 已重建、errorLog 从零累积，现有事件全是
    /// 本次 seek 操作内新增的，全部算数。新增事件里任一条是终端码即算
    ///（AVPlayer 重试同一分片会逐条记、也可能在 404 后再记别的码，
    /// 只看最后一条会漏）；误判代价只是回退到好位置（可再拖），不是
    /// 切线/终端，所以“任一”比“最后一条”更合适。
    private func seekHasTerminalHTTPFailure() -> Bool {
        guard let events = player.currentItem?.errorLog()?.events, !events.isEmpty else { return false }
        let startIndex = seekErrorLogBaselineCount <= events.count ? seekErrorLogBaselineCount : 0
        return events[startIndex...].contains { event in
            let code = event.errorStatusCode
            return code == 401 || code == 403 || code == 404 || code == 410
        }
    }

    /// Seek 终端失败：停看门狗、取消待处理 seek、停播、清意图，不再重试。
    /// 原因只打 DEBUG 日志（不弹用户可见报错，用户点播放可重试）。
    /// 终端时必须把显示时间恢复到真实 currentTime（此前缺这一步，进度条会
    /// 永远锁在 seek 目标位置）；拿不到真实时间才退回上一个好位置。
    private func failSeek(_ reason: String) {
        stopSeekWatchdog()
        let now = player.currentTime()
        if now.isNumeric, now.seconds.isFinite {
            currentTime = now.seconds
        } else if seekLastGoodSeconds > 0 {
            currentTime = seekLastGoodSeconds
        }
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        isSeekingInFlight = false
        isScrubbing = false
        shouldPlay = false
        seekPhase = nil
        seekReverting = false
        pendingResumeAt = nil
        pendingResumeIsContentStart = false
        pendingSeekRecoveryAttempt = nil
        seekGeneration &+= 1
        seekPhaseToken &+= 1
        isLoading = false
        #if DEBUG
        print("[Seek] terminal failure: \(reason)")
        #endif
    }

    /// 窗口化缓冲判定：任一缓冲区间与 [目标 − 容差, 目标 + 容差] 相交即算
    /// 目标已缓冲（旧 containsTime(目标) 在容差下会误判：落点可以不在目标点上，
    /// 只要在容差窗内就算落点有效、缓冲有效）。
    private func isTimeBufferedNear(_ time: CMTime) -> Bool {
        guard let ranges = player.currentItem?.loadedTimeRanges, !ranges.isEmpty else { return false }
        let tol = seekAppliedToleranceSeconds
        let windowStart = max(0, time.seconds - tol)
        let windowEnd = time.seconds + tol
        return ranges.contains { value in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite else { return false }
            return start <= windowEnd && start + duration >= windowStart
        }
    }

    /// [目标 − 容差, 目标 + 容差] 窗口内已缓冲的秒数（进展快照用）。
    private func bufferedForwardSecondsNear(_ time: CMTime) -> Double {
        guard let ranges = player.currentItem?.loadedTimeRanges else { return 0 }
        let tol = seekAppliedToleranceSeconds
        let windowStart = max(0, time.seconds - tol)
        let windowEnd = time.seconds + tol
        return ranges.reduce(0.0) { partial, value in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite else { return partial }
            let overlapStart = max(start, windowStart)
            let overlapEnd = min(start + duration, windowEnd)
            return partial + max(0, overlapEnd - overlapStart)
        }
    }

    /// 取 SeekPhase 的 attempt（1 = 首次 seek；2 = finished==false 的立刻重试；
    /// 3 = 重建 item 后的 seek；.waitingForReplacement 正在等重建，算 3）。
    private func attempt(of phase: SeekPhase) -> Int {
        switch phase {
        case .seeking(let attempt), .kickingPlayback(let attempt), .waitingForPlayback(let attempt):
            return attempt
        case .waitingForReplacement:
            return 3
        }
    }

    /// seek 容差与预算共用的分片时长（秒），来源链：
    /// 1) 拦截器解析到的播单 #EXT-X-TARGETDURATION（最准）；
    /// 2) 正常播放时观测到的 loadedTimeRanges 跳变步长；
    /// 3) 时长 > 60 秒的长视频默认 8.34 秒（memojav 实测）、短视频默认 2 秒。
    private func seekSegmentDurationSeconds() -> Double {
        if let targetDuration = viewModel.resourceLoader?.targetDurationSeconds, targetDuration > 0 {
            return targetDuration
        }
        if let observed = observedSegmentDurationSeconds, observed > 0 {
            return observed
        }
        return duration > 60 ? 8.34 : 2.0
    }

    /// 自适应 seek 容差：长视频（> 60 秒）= 分片时长/2 + 0.5 秒
    ///（8.34 秒分片 → 4.5 秒，覆盖“落点在段首、目标在段内”的情况）；
    /// 短视频 = 1.0 秒。容差太小（±1 秒）等于零容差：
    /// 8.34 秒分片里只有约 24% 的目标落在段首 ±1 秒内（2/8.34）。
    private func seekToleranceSeconds() -> Double {
        guard duration > 60 else { return 1.0 }
        return seekSegmentDurationSeconds() / 2.0 + 0.5
    }

    /// 自适应看门狗预算：2 个分片的下载时间 + 建连余量 8 秒，钳制 [22, 45]。
    /// 单分片下载时间 = 分片时长 × (媒体码率 / 实测网速)：实测网速是 accessLog
    /// 最近一次事件的 observedBitrate（网络侧实测吞吐），媒体码率是同一事件的
    /// indicatedBitrate。网速 ≥ 媒体码率时 1 个分片 ≤ 1 个分片时长；
    /// 网速只有媒体码率一半时 1 个分片要 2 个分片时长——预算跟着实测走。
    /// 没有 observedBitrate（还没播过、accessLog 为空）或 ≤ 50_000 bps 时默认 30 秒。
    /// 依据：memojav 沙箱实测——远 seek 只需 1 个 2.2 MB 分片（~4 秒纯网络），
    /// 慢手机上 10–20 秒是正常慢、不是卡死；固定 10 秒必误杀。
    private func adaptiveSeekTimeout() -> TimeInterval {
        guard let event = player.currentItem?.accessLog()?.events.last,
              event.observedBitrate.isFinite, event.observedBitrate > 50_000,
              event.indicatedBitrate.isFinite, event.indicatedBitrate > 0 else {
            return Self.seekDefaultTimeoutSeconds
        }
        let segment = seekSegmentDurationSeconds()
        let ratio = event.indicatedBitrate / event.observedBitrate
        let budget = 2.0 * segment * ratio + 8.0
        return min(max(budget, Self.seekMinTimeoutSeconds), Self.seekMaxTimeoutSeconds)
    }

    /// 采样当前可观测进展（公开 AVFoundation API；resourceLoader 字节
    /// 对 native/.nativeIntercepted 不可见，不作判据）：
    /// - accessLog 累计字节/事件数（分片完成时刷新，须做差分）；
    /// - loadedTimeRanges 总缓冲时长（分片完成时跳变）；
    /// - 目标附近缓冲时长（踢活“目标分片已落地、缓冲末端逼近目标”的信号）；
    /// - errorLog 条数（真故障信号：条数增加说明 item 在报错，不是下载慢）。
    private func captureProgressSnapshot() -> SeekProgressSnapshot {
        let item = player.currentItem
        let log = item?.accessLog()
        let totalBytes = log?.events.reduce(into: Int64(0)) { partial, event in
            partial += event.numberOfBytesTransferred
        } ?? 0
        let bufferedTotal = item?.loadedTimeRanges.reduce(0.0) { partial, value in
            let range = value.timeRangeValue
            let duration = range.duration.seconds
            return partial + (duration.isFinite ? duration : 0)
        } ?? 0
        let errorCount = item?.errorLog()?.events.count ?? 0
        return SeekProgressSnapshot(
            totalBytesTransferred: totalBytes,
            totalMediaRequests: log?.events.count ?? 0,
            bufferedDuration: bufferedTotal,
            bufferedNearTarget: bufferedForwardSecondsNear(seekTarget),
            errorLogCount: errorCount
        )
    }

    /// 两次快照之间是否有任何信号变化（任一信号增长即算）：
    /// loadedTimeRanges 总时长、accessLog 累计字节/事件数、目标附近缓冲。
    /// errorLog 条数增加不算进展——那是真故障信号。
    /// 注意：这里只当“管道还活着”的负证据（见 sampleSeekProgress 的死管道判定）；
    /// 任何信号增长都绝不当 seek 进展、绝不延长看门狗——旧代码拿它当延长依据，
    /// 首帧后起播缓冲在旧播放点前方落袋也会算进展，是早拖卡死的放大器。
    private func hasSeekProgress(since previous: SeekProgressSnapshot, current: SeekProgressSnapshot) -> Bool {
        current.bufferedDuration > previous.bufferedDuration
            || current.totalBytesTransferred > previous.totalBytesTransferred
            || current.totalMediaRequests > previous.totalMediaRequests
            || current.bufferedNearTarget > previous.bufferedNearTarget
    }

    /// 2 秒进展采样（handlePeriodicTime 每 2 秒调一次，仅前台）：
    /// 任一信号增长就刷新“最近进展时刻”；快照每次都更新作下轮差分基线。
    /// 注意：loadedTimeRanges/accessLog 只在分片完成时刷新，单个分片下载途中
    /// 纹丝不动——所以采样只能证明“有分片落袋”，不能证明“单片下载中”；
    /// 单片下载中的唯一保护是按实测网速算出的自适应预算，不是 2 秒采样。
    /// 采样还做三件事（Claude）：⓪ 终端 HTTP 失败（401/403/404/410）+
    /// 真 stall 时提前回退，不等看门狗（seek-404 修复轮）；① 目标持续
    /// 已覆盖超 3 秒且 completion 不来就轻踢一次（只在 .seeking 阶段、
    /// 只踢一次）；② 死管道判定——快照信号在阈值窗口内完全无变化才算
    /// 管道死了（负证据专用）。
    private func sampleSeekProgress(_ item: AVPlayerItem) {
        guard isSeekingInFlight, let phase = seekPhase else { return }
        guard seekAppIsActive else { return }
        guard let previous = seekPreviousProgressSnapshot ?? seekProgressBaseline else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let current = captureProgressSnapshot()
        if hasSeekProgress(since: previous, current: current) {
            seekLastProgressUptime = now
        }
        seekPreviousProgressSnapshot = current

        // ⓪ 终端 HTTP 失败提前回退（seek-404 修复轮）：本次 seek 新增
        // errorLog 已有 401/403/404/410、目标未缓冲、且播放器确实在等
        // 数据跟不上（F31 同款 stall 信号，防 AVPlayer 自己重试/切变体
        // 救回的瞬态 404 被误回退）——不等 22–45 秒看门狗到期才决策，
        // 2 秒采样当场回退上一个好位置。.waitingForReplacement 不走这里
        //（重建 item 的失败由 failSeek 接管）；回退中不走（回退 seek 自己
        // 的失败走 finishSeek/watchdog 原路）；暂停态不走（advanceSeekRecovery
        // 的暂停作废规矩同款）。
        if shouldPlay, !seekReverting, phase != .waitingForReplacement,
           player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
           player.currentItem?.isPlaybackLikelyToKeepUp == false,
           !isTimeBufferedNear(seekTarget),
           seekHasTerminalHTTPFailure() {
            giveUpSeek()
            return
        }

        // ① 目标已覆盖但 completion 迟迟不来：超过 3 秒就是播放器状态问题，
        // 轻踢一次（cancelPendingSeeks 后重发同一目标，不重建、不重置预算）。
        // 只在 .seeking 阶段踢（waitingForPlayback 是 seek 已完成、等起播，
        // 踢 seek 没有意义）；暂停态不踢。
        if shouldPlay, !seekReverting, !seekKicked,
           case .seeking = phase, isTimeBufferedNear(seekTarget) {
            if let since = seekCoveredSinceUptime {
                if now - since > Self.seekCoveredKickThresholdSeconds {
                    seekKicked = true
                    seekCoveredSinceUptime = nil
                    item.cancelPendingSeeks()
                    performSeek(to: seekTarget, phase: phase)
                }
            } else {
                seekCoveredSinceUptime = now
            }
        } else {
            seekCoveredSinceUptime = nil
        }

        // ② 死管道：自上次任何信号变化起超过阈值（预算的 60%，最多 15 秒），
        // 且阈值窗口内快照完全无变化。变化只证明管道还活着，不证明 seek 在推进。
        // F31：静默 alone 不算死管道——AVPlayer 在单个分片下完之前不发布
        // 新的 loaded range，健康的慢分片也会静默。必须同时满足“播放器
        // 在等数据且跟不上”（waitingToPlayAtSpecifiedRate + !likelyToKeepUp）；
        // 拿不准时（播着、跟得上、或暂停态）延长窗口、不重建——单次尝试
        // 的自适应预算看门狗仍在，晚触发只晚恢复，不丢恢复。
        let lastChange = seekLastProgressUptime > 0 ? seekLastProgressUptime : seekStartUptime
        let deadThreshold = min(seekBudgetSeconds * 0.6, 15)
        let silent = seekStartUptime > 0 && (now - lastChange > deadThreshold)
        let stalled = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            && player.currentItem?.isPlaybackLikelyToKeepUp == false
        if silent && stalled {
            seekDeadPipe = true
        } else if silent {
            // 拿不准：把“最近进展时刻”推到现在，再给一个完整阈值窗口。
            seekLastProgressUptime = now
        }
    }

    // MARK: - Seek 看门狗（只在前台计时）

    private func startSeekWatchdog(operation: UInt64, token: UInt64, timeout: TimeInterval) {
        stopSeekWatchdog()
        // F30：timeout 0 是故意写的（立刻过期的看门狗让 advanceSeekRecovery
        // 当场定夺），不是 bug；这里再夹一层 max(0, ·) 纵深防御——
        // 万一上游传进来负数，scheduleSeekWatchdog 的 max(0, ·) 已兜底，
        // 这里不让 seekWatchdogRemaining 本身先变成负数。
        seekWatchdogRemaining = max(0, timeout)
        scheduleSeekWatchdog(operation: operation, token: token)
    }

    private func scheduleSeekWatchdog(operation: UInt64, token: UInt64) {
        guard seekAppIsActive,
              operation == seekGeneration,
              token == seekPhaseToken else { return }
        let delay = max(0, seekWatchdogRemaining)
        seekWatchdogDeadline = ProcessInfo.processInfo.systemUptime + delay
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.seekGeneration == operation,
                      self.seekPhaseToken == token,
                      self.isSeekingInFlight else { return }
                self.seekWatchdogWorkItem = nil
                self.seekWatchdogDeadline = nil
                guard let phase = self.seekPhase else { return }
                self.advanceSeekRecovery(operation: operation, phase: phase, reason: "Foreground seek watchdog expired")
            }
        }
        seekWatchdogWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopSeekWatchdog() {
        seekWatchdogWorkItem?.cancel()
        seekWatchdogWorkItem = nil
        seekWatchdogDeadline = nil
        seekWatchdogRemaining = 0
    }

    private func installSeekLifecycleObservers() {
        seekAppIsActive = UIApplication.shared.applicationState == .active
        let center = NotificationCenter.default
        let resign = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.seekApplicationWillResignActive()
            }
        }
        let active = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.seekApplicationDidBecomeActive()
            }
        }
        seekLifecycleObservers = [resign, active]
    }

    /// 切后台：看门狗暂停计时（冻结剩余秒数），不把后台时间算进 10 秒超时。
    /// 两条 deadline（单次尝试/60 秒总账）也随后台时长顺延——只计前台时间。
    private func seekApplicationWillResignActive() {
        seekAppIsActive = false
        seekBackgroundedUptime = ProcessInfo.processInfo.systemUptime
        if let deadline = seekWatchdogDeadline {
            seekWatchdogRemaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        }
        seekWatchdogWorkItem?.cancel()
        seekWatchdogWorkItem = nil
        seekWatchdogDeadline = nil
    }

    /// 回前台：seek 还在途就按剩余秒数续计看门狗。
    /// 给回前台后的网络/解码器至少 3 秒苏醒宽限，避免 0.1 秒剩余时间立刻误触发重建。
    /// 后台时长不计入 seek 总账：两条 deadline 各顺延后台时长。
    private func seekApplicationDidBecomeActive() {
        seekAppIsActive = true
        guard isSeekingInFlight, seekPhase != nil else { return }
        if let backgroundedAt = seekBackgroundedUptime {
            let away = ProcessInfo.processInfo.systemUptime - backgroundedAt
            if away > 0 {
                seekAttemptDeadlineUptime += away
                seekHardDeadlineUptime += away
                // F31：进展时钟也要顺延——只挪 deadline 不挪这些基线，
                // 切后台 60 秒再回来，死管道时钟（now - lastChange）会立刻
                // 超阈值、回前台当场误判重建。60 秒总账仍是“前台活跃时间”，
                // 不是墙上时间（见 seekHardCapSeconds 的注释）。
                if seekStartUptime > 0 { seekStartUptime += away }
                if seekLastProgressUptime > 0 { seekLastProgressUptime += away }
                if let covered = seekCoveredSinceUptime { seekCoveredSinceUptime = covered + away }
            }
            seekBackgroundedUptime = nil
        }
        seekWatchdogRemaining = max(seekWatchdogRemaining, Self.foregroundResumeMinGraceSeconds)
        scheduleSeekWatchdog(operation: seekGeneration, token: seekPhaseToken)
    }

    // MARK: - 画质

    func refreshQualityOptions() {
        let lines = viewModel.lines
        var seen = Set<String>()
        var options: [QualityOption] = []
        for line in lines {
            let label = qualityLabel(for: line)
            guard !seen.contains(label) else { continue }
            seen.insert(label)
            options.append(QualityOption(id: line.url, label: label, line: line))
        }
        qualityOptions = options
        if let current = viewModel.currentURL?.absoluteString,
           let line = lines.first(where: { $0.url == current }) {
            currentQualityLabel = qualityLabel(for: line)
        } else if let first = options.first {
            currentQualityLabel = first.label
        } else {
            currentQualityLabel = "自动"
        }
    }

    /// 切画质=切线路（同片同 generation，load 时保当前进度，不回 0:00）。
    func switchQuality(to option: QualityOption) {
        viewModel.switchLine(option.line)
        showControlsTemporarily()
    }

    // MARK: - 控制条显隐与全屏

    /// 播时显示控制条，3 秒无操作自动藏；暂停时常显。
    func showControlsTemporarily() {
        controlsVisible = true
        hideTask?.cancel()
        guard isPlaying else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.isPlaying { self.controlsVisible = false }
        }
    }

    func toggleControls() {
        controlsVisible.toggle()
        if controlsVisible { showControlsTemporarily() }
    }

    func enterFullscreen() {
        isFullscreen = true
    }
}

// MARK: - 直链自定义播放器（16:9 内嵌）

/// 直链自定义播放器：AVPlayerLayer 出画面 + 自绘底条。
/// 16:9 内嵌在详情页顶部小窗口，不弹全屏；全屏靠底条上的全屏按钮（横屏呈现，退出回原位）。
struct CustomPlayerView: View {
    let player: AVPlayer
    let url: URL?
    let headers: [String: String]?
    let viewModel: PlayerViewModel
    /// 全屏状态上行到 DetailView：详情页靠它判断 onDisappear 是不是全屏引起的，
    /// 全屏时不拆播放器、不停播；退出全屏回来接着播。
    @Binding var isFullscreen: Bool

    @StateObject private var controller: CustomPlayerController

    init(player: AVPlayer, url: URL?, headers: [String: String]?, viewModel: PlayerViewModel, isFullscreen: Binding<Bool>) {
        self.player = player
        self.url = url
        self.headers = headers
        self.viewModel = viewModel
        _isFullscreen = isFullscreen
        _controller = StateObject(wrappedValue: CustomPlayerController(player: player, viewModel: viewModel))
    }

    var body: some View {
        ZStack {
            PlayerLayerView(player: player, controller: controller)
                .onTapGesture { controller.toggleControls() }
            // round #37 第 15 项：中央转圈盖层去掉（连同“缓冲中…”一起删），不加替代提示。
            VStack {
                Spacer()
                if controller.controlsVisible {
                    PlayerControlBar(
                        isPlaying: controller.isPlaying,
                        isBuffering: controller.isLoading,
                        currentTime: controller.currentTime,
                        duration: controller.duration,
                        bufferedEnd: controller.bufferedEnd,
                        showsProgress: true,
                        qualityLabel: controller.currentQualityLabel,
                        qualityOptions: controller.qualityOptions,
                        onQualitySelected: { controller.switchQuality(to: $0) },
                        isFullscreen: false,
                        onFullscreen: { controller.enterFullscreen() },
                        onClose: nil,
                        statusText: nil,
                        onPlayPause: { controller.togglePlayPause() },
                        onScrubStart: { controller.beginScrub() },
                        onScrub: { controller.scrub(to: $0) },
                        onScrubEnd: { controller.endScrub(to: $0) }
                    )
                }
            }
        }
        .background(Color.black)
        .onAppear { controller.load(url: url, headers: headers) }
        .onChange(of: url) { _, newURL in controller.load(url: newURL, headers: headers) }
        .onChange(of: headers) { _, newHeaders in controller.load(url: url, headers: newHeaders) }
        .onChange(of: controller.isFullscreen) { _, fullscreen in
            // 全屏状态同步给 DetailView（它靠这个判断 onDisappear 是不是全屏引起的）。
            isFullscreen = fullscreen
            if fullscreen {
                FullscreenPlayerPresenter.present(
                    player: player,
                    controller: controller,
                    viewModel: viewModel
                ) {
                    controller.isFullscreen = false
                }
            }
        }
        .onDisappear {
            // 全屏失败切走非原生引擎时视图卸载，.onChange(of: controller.isFullscreen)
            // 已失效：即使 unloadCurrentItem 随后关了模态、controller.isFullscreen
            // 回 false，DetailView 的 isFullscreen 仍可能卡 true，离页 guard
            // !isFullscreen 会阻断停播。只在引擎已切走非原生时清（原生全屏是
            // overFullScreen，不触发这里；即使触发，引擎仍是原生三引擎之一，
            // 条件不成立，不误清正常全屏进出状态）。
            let engine = viewModel.currentEngine
            if engine != .native && engine != .nativeIntercepted && engine != .proxy && isFullscreen {
                isFullscreen = false
                controller.unloadCurrentItem()
            }
        }
    }
}

// MARK: - 全屏呈现（横屏，同一 AVPlayer、同一 controller）

/// 全屏版播放器内容：同一 AVPlayerLayer、同一 controller、同一套底条，
/// 只是铺满横屏（全屏按钮显示“退出全屏”图标）。
struct FullscreenPlayerContent: View {
    let player: AVPlayer
    @ObservedObject var controller: CustomPlayerController
    let viewModel: PlayerViewModel
    let onExit: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerLayerView(player: player, controller: controller)
                .ignoresSafeArea()
                .onTapGesture { controller.toggleControls() }
            // round #37 第 15 项：中央转圈盖层去掉（连同“缓冲中…”一起删），不加替代提示。
            VStack {
                Spacer()
                if controller.controlsVisible {
                    PlayerControlBar(
                        isPlaying: controller.isPlaying,
                        isBuffering: controller.isLoading,
                        currentTime: controller.currentTime,
                        duration: controller.duration,
                        bufferedEnd: controller.bufferedEnd,
                        showsProgress: true,
                        qualityLabel: controller.currentQualityLabel,
                        qualityOptions: controller.qualityOptions,
                        onQualitySelected: { controller.switchQuality(to: $0) },
                        isFullscreen: true,
                        onFullscreen: { onExit() },
                        onClose: nil,
                        statusText: nil,
                        onPlayPause: { controller.togglePlayPause() },
                        onScrubStart: { controller.beginScrub() },
                        onScrub: { controller.scrub(to: $0) },
                        onScrubEnd: { controller.endScrub(to: $0) }
                    )
                }
            }
            .ignoresSafeArea()
        }
        .onAppear { controller.showControlsTemporarily() }
    }
}

/// 全屏播放控制器：横屏承载全屏版播放器；只能用全屏按钮退出（不手势滑掉），
/// 退出后内嵌播放器还在同一进度（同一 AVPlayer、同一 item）。
final class FullscreenPlayerViewController: UIViewController {
    private let player: AVPlayer
    private let controller: CustomPlayerController
    private let viewModel: PlayerViewModel
    private let onExit: () -> Void

    init(player: AVPlayer, controller: CustomPlayerController, viewModel: PlayerViewModel, onExit: @escaping () -> Void) {
        self.player = player
        self.controller = controller
        self.viewModel = viewModel
        self.onExit = onExit
        super.init(nibName: nil, bundle: nil)
        // overFullScreen（不是 fullScreen）：盖全屏时底下的详情页不从层级里摘掉，
        // DetailView 的 onDisappear/onAppear 不触发，播放器不被拆、不重播。
        // 用 fullScreen 的话，盖上来就触发 onDisappear 拆播放器，退出又触发 onAppear 从头重播。
        modalPresentationStyle = .overFullScreen
        isModalInPresentation = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var shouldAutorotate: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let content = FullscreenPlayerContent(player: player, controller: controller, viewModel: viewModel, onExit: { [weak self] in
            self?.dismiss(animated: true, completion: nil)
            self?.onExit()
        })
        let hosting = UIHostingController(rootView: content)
        hosting.view.backgroundColor = .black
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(hosting)
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)
    }
}

/// 全屏呈现器：从最顶层控制器 present 横屏全屏播放器。
/// 整体 @MainActor：topViewController() 直接访问 UIApplication.shared，
/// 非隔离会有 Swift 6 隔离违规。调用方只有 CustomPlayerView 的
/// .onChange（SwiftUI 主线程上下文）与本文件内，无非隔离调用方受影响。
@MainActor
enum FullscreenPlayerPresenter {
    /// 正在呈现的全屏 VC（弱引用）：全屏期引擎切走时 CustomPlayerView 卸载，
    /// 没人持有这个模态——不主动关会飘在详情页上面播黑屏。
    private static weak var activeVC: FullscreenPlayerViewController?

    @MainActor
    static func present(player: AVPlayer, controller: CustomPlayerController, viewModel: PlayerViewModel, onExit: @escaping () -> Void) {
        // 拿不到顶层控制器（转场/退后台瞬间）：直接调 onExit 把 isFullscreen
        // 复位，不然 controller.isFullscreen 一直 true、再也退不出来。
        guard let top = topViewController() else {
            onExit()
            return
        }
        // 已经在全屏里：不调 onExit（调了会把 isFullscreen 复位，全屏 VC 还在上面，
        // 画面门控会把 video view 从全屏容器摘掉，反而黑屏），直接返回。
        // （与 SoftDecoderFullscreenPresenter 同款。）
        if top is FullscreenPlayerViewController { return }
        let vc = FullscreenPlayerViewController(player: player, controller: controller, viewModel: viewModel, onExit: onExit)
        activeVC = vc
        top.present(vc, animated: true, completion: nil)
    }

    /// 引擎切走/离页时主动关掉还开着的全屏（CustomPlayerController.unloadCurrentItem 调；
    /// 退出按钮走 VC 自己的 onExit，不走这里，不会重复关）。
    @MainActor
    static func dismissActive() {
        guard let vc = activeVC else { return }
        activeVC = nil
        vc.dismiss(animated: true, completion: nil)
    }

    private static func topViewController() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let window = scene.windows.first(where: { $0.isKeyWindow }),
              var vc = window.rootViewController else { return nil }
        while let presented = vc.presentedViewController { vc = presented }
        return vc
    }
}

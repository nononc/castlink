import CastLinkPorts
import Foundation

/// 一次投屏会话推进到了哪一步。编排器经 `onEvent` 回报，界面据此显示连接进度、重连次数。
public enum SessionEvent: Sendable {
    /// 即将连接。`attempt` 是此前连续失败的次数：0 表示首连，或链路掉线恢复后的重连。
    case connecting(peer: DiscoveredPeer, attempt: Int)
    /// 已连上，握手与协商完成。
    case connected(NegotiatedFormat)
    /// 媒体开始流动（首连后源已启动，或重连后已向源要过关键帧）。
    case streaming
    /// 会话中断，带原因；接下来会退避重连。额度用尽时不报这个，`run` 直接抛出原因。
    case interrupted(any Error)
    /// 链路（热点 / Wi‑Fi）断着，正在等它恢复。
    case waitingForLink
}

/// 编排：把一个 Source 接到一个 Sink。对「具体是哪个协议 / 哪个源」一无所知。
/// - 媒体：Source -> Sink
/// - 输入：Sink -> Source；手机上的预览也可以送触摸（`previewTouch(_:)`），同一时刻只让一头操作
/// - 断线重连：会话出错（或重连时连不上）按退避重试，连续失败超过 `maxReconnects` 次才放弃（除非上层经
///   `keepReconnecting` 要求按同一退避继续等，直到上层设定的期限或用户取消）；
///   源的媒体流跨重连续传。链路掉线不算失败，等恢复后立刻重连。
///
/// 三条不变量（故障注入查出来之后定下的）：
/// - **会话断了、链路掉线了，马上知道。** 没有画面可发时：发帧循环等的是「源来了一帧」「当前会话报告
///   自己断了」（`SinkSession.closed()`）「链路掉线了」三件事，哪个先到处理哪个，不是只在 `send` 抛错时
///   才知道。一帧正发到一半时：发帧循环单独一个任务，要中断就连同在途的那次 `send` 一起取消，
///   不等那条写不动的连接自己判停滞。
/// - **拆会话、喊停不被内容源的回注接口拖住，也不被写不动的连接拖住。** 回注的事件全部排进一条队列、
///   由一个任务按序送进源，编排器自己从不等 `source.inject` 返回；拆会话一律在已取消的任务里做，
///   告别消息写得动就发、写不动不等。
/// - **喊停（取消 `run` 所在的任务）在哪一步都立刻生效。** 每一处等待都响应取消；等完之后先看有没有
///   被取消，再做下一步，不会喊停之后还去连一次车机。接收端的 `connect` / `send`、内容源的 `stop`
///   自己要是不响应取消、迟迟不返回，那是它们的时限，编排器替不了。
///
/// 让接收端先歇着（`suspendSink()` / `resumeSink()`）：上层知道手机马上要离开网络一两秒（车载界面的源
/// 为了让系统来连，让手机重新连一次 Wi‑Fi）的时候叫它。正在送的那条会话当场正常收场——趁网还在，告别发得
/// 出去，接收端立刻放手——之后不去重连，等放行再连。不这样的话接收端收不到告别，要靠它自己的时限才发现
/// 会话没了：实测亿连车机需等待约 10 秒，这 10 秒里它对新的邀请只应答、不执行。
/// 这不算失败：不计重连额度、不退避。上层迟迟不放行也只等 `suspendLimit`，到点照常去连。
///
/// 声音：一次 `run` 就是一次投屏，编排器替这一次投屏记着「声音现在该不该往接收端送」。
/// 接收端把声音让给它别的音源之后、或者上层要求先不出声之后，自动重连建起来的新会话在发第一帧之前
/// 就被告知先不出声（`SinkSession.pauseAudio()`）——新会话一声明声音，接收端就会把正在放的东西打断，
/// 真接收端上实测如此。只有自动恢复通路调 `resumeAudio()`（手机侧要回或静默再起播）、测试脚本显式要求恢复、
/// 或接收端在发生「被占用」的那条会话里自己说还回来了，才重新出声。（重连之后接收端再说「还回来了」不算数：新会话是被我们按着的，
/// 它不知道此前被占用过。实测过的部分车机永久让出声音之后从不说还回来。）
/// 这份记忆随 `run` 结束而清掉：用户停止再开始投屏是新的一次，照常出声。
///
/// 画面格式：内容源是按第一条会话协商出的格式启动的，之后接收端要的格式可能变——重连后协商出了
/// 不一样的结果（车机换了一档布局），或者在会话中途改（`SinkSession.formatChanges`）。变了就让源按新格式
/// 重来（`ProjectionSource.reformat(to:)`），只补一个关键帧是不够的：按旧尺寸编的画面接收端解不了，
/// 真接收端上实测是全程黑屏。源换不了、变的又是画面尺寸或编码，这次投屏以「协商失败」结束，
/// 不留着一条出不了画面的会话。
public actor SessionCoordinator {
    public init() {}

    // MARK: - 让接收端先歇着

    private let sinkGate = SinkGate()
    /// 歇着之后最多等这么久；到点没放行就照常去连（上层忘了放行、内容源没了下文，都不会卡死）。
    public static let suspendLimit: TimeSpan = .seconds(8)

    /// 让接收端先歇着：正在送的那条会话当场正常收场，之后不重连，直到 `resumeSink()`（最多等
    /// `suspendLimit`）。还没连上、正在重连时叫也算数：连之前先等放行。头一次连接正连到一半时叫：那次连接
    /// 当场收掉，放行之后重新连，不算失败（最多 `heldFirstConnectRetries` 次）。已经歇着就什么都不做。
    /// 不用等编排器腾出手：叫的那一刻就生效（告别要趁网还在时发出去）。
    public nonisolated func suspendSink() {
        sinkGate.close()
    }

    /// 放行：歇着的接收端现在可以去连了。没在歇着就什么都不做。
    public nonisolated func resumeSink() {
        sinkGate.open()
    }

    /// 接收端正歇着的话等放行，最多等 `suspendLimit`。所在任务被取消也返回。
    private static func waitForResume(
        _ gate: SinkGate, clock: any TimeSource, onEvent: (@Sendable (SessionEvent) -> Void)?,
        notes: (any DiagnosticNotes)?
    ) async {
        guard gate.isClosed else { return }
        // 界面上这一段和「等链路」是同一档：没有失败，只是在等网络回来。
        onEvent?(.waitingForLink)
        let began = clock.now()
        do {
            try await clock.withDeadline(suspendLimit, "等上层放行接收端") { _ = await gate.untilOpen() }
        } catch {
            // 到点了还没放行：这一次歇着到此为止，照常去连。（所在任务被取消不走这里。）
            gate.open()
            notes?.note(
                "sink.resume.timeout", ["afterMs": "\((clock.now().nanos - began.nanos) / 1_000_000)"])
            return
        }
        if !Task.isCancelled {
            notes?.note("sink.resumed", ["afterMs": "\((clock.now().nanos - began.nanos) / 1_000_000)"])
        }
    }

    // MARK: - 手机上的预览直接操作

    /// 输入事件进回注队列之前过的那一道（谁在操作在这里裁）。这一次 `run` 有了回注队列才收预览的触摸。
    private let inputRouter = InputRouter()

    /// 手机上的预览送来一下触摸：和接收端来的触摸进同一条回注队列，同一时刻只让一头操作（先按下的那一头，
    /// 到它的手指全抬起为止）。位置是画面里的比例，原样送给内容源。
    ///
    /// 不等、哪个线程都能叫（界面在触摸回调里直接叫，移动时每秒上百次）：叫的先后就是进队列的先后，返回时
    /// 已经排进去了、还没到内容源。从 `run` 报出 `.streaming` 起收，到 `run` 退出为止；接收端断了、正在重连的
    /// 那一段照收（队列是直接进内容源的，不经接收端）。别的时候答 `.notCasting`，不留着以后再发。
    public nonisolated func previewTouch(_ touch: TouchEvent) -> PreviewTouchOutcome {
        inputRouter.fromPreview(touch)
    }

    /// 预览那一头不操作了（收起来了、切回只看、这一次投屏要收场）：它还按着的手指各补一个「取消」（位置是
    /// 各自最后一次报的，槽位从小到大），操作权让出来。没按着、没在投都什么也不做。同样不等。
    public nonisolated func previewStoppedOperating() {
        inputRouter.previewStopped()
    }

    // MARK: - 声音

    /// 这一次投屏里声音该不该往接收端送。
    private enum AudioIntent {
        case play
        /// 上层要求先不出声（用户关了「传声音」）。
        case paused
        /// 接收端把声音让给了它别的音源。
        case displaced
    }
    private var audioIntent: AudioIntent = .play
    /// 这一次投屏的内容源（启动之后才有）：声音被接收端别的音源占了 / 不占了，要告诉它
    /// （`ProjectionSource.setReceiverHoldsAudio`——车载界面的源据此让手机暂停）；它说对端把声音要回去了，
    /// 这里照恢复出声办（见 `sourceReclaimedAudio`）。
    private var audioSource: (any ProjectionSource)?
    /// 最近一次告诉内容源的是「占着」还是「没占」，和是不是正在告诉它（见 `tellSourceWhoHoldsAudio`）。
    private var toldSourceReceiverHoldsAudio = false
    private var tellingSourceWhoHoldsAudio = false
    /// 声音被接收端占着的时候，认「内容源的音乐停了一阵又开始了」（见 `AudioRestartWatch`）：认到了照
    /// `resumeAudio()` 办。跟着意愿走：是「被占」才等（`audioIntentChanged`）。
    private let audioRestart = AudioRestartWatch()
    /// 这是第几次 `run`。听内容源「对端把声音要回去了」的那个任务凭它认自己那一次投屏还在不在：上一次投屏
    /// 收场时它被取消了，可是正走到半路的那一下可能晚到，不能算到下一次投屏头上。发帧循环认到「音乐又响了」
    /// 之后进编排器的那一下同理（`musicRestarted`）。
    private(set) var audioRun = 0
    /// 当前这条会话，和它自己最近一次报的声音情况。两条会话之间为 nil。
    private var currentSession: (any SinkSession)?
    private var sessionAudio: SinkAudioOutput = .idle
    /// 认会话用：只听当前这一条报来的声音情况。
    private var audioEpoch = 0
    private var audioWatcher: Task<Void, Never>?
    private var reportedAudio: SinkAudioOutput?
    private var onAudioOutput: (@Sendable (SinkAudioOutput) -> Void)?
    private var audioNotes: (any DiagnosticNotes)?

    // MARK: - 接收端在不在投屏页面

    private var reportedPresence: SinkPresence = .presenting
    private var onPresence: (@Sendable (SinkPresence) -> Void)?

    /// 接收端切到别的界面去了 / 回来了。只在变化时往上报。一条新会话总是从「在显示」开始
    /// （重连的那次邀请会把接收端拉回投屏页面）。
    private func presenceChanged(_ presence: SinkPresence) {
        guard presence != reportedPresence else { return }
        reportedPresence = presence
        onPresence?(presence)
    }

    /// 上层要求先不出声（用户在投屏中关掉了「传声音」）。当前会话已经声明过声音的话，接收端会被告知停掉；
    /// 之后自动重连建起来的会话也不出声，直到 `resumeAudio()`。不在投屏中时没有效果：
    /// 下一次投屏的声音开不开，由那一次 `run` 的 `audioPaused` 定。
    public func pauseAudio() async {
        audioIntent = .paused
        audioIntentChanged()
        publishAudio()
        await currentSession?.pauseAudio()
        // 等的这一会儿里上层可能又要求恢复了：两个要求都转给了会话，但到达的先后说不准，以最后的意愿为准。
        if audioIntent == .play { await currentSession?.resumeAudio() }
        await tellSourceWhoHoldsAudio()
    }

    /// 重新出声（编排器收到手机侧要回声音或静默再起播时调用，测试脚本也可显式触发）。接收端会把声音从它别的音源
    /// 那里拿回来，因此不主动抢回，只由手机侧恢复信号或显式测试脚本触发。此刻正好在两条会话之间（掉线重连中）也算数：新会话照常出声。
    public func resumeAudio() async {
        audioIntent = .play
        audioIntentChanged()
        publishAudio()
        // 先让会话恢复、再告诉内容源：对端把声音要回去的那一下它的声音紧跟着就来，会话恢复得越早丢得越少。
        await currentSession?.resumeAudio()
        if audioIntent == .paused { await currentSession?.pauseAudio() }
        await tellSourceWhoHoldsAudio()
    }

    /// 接手一条刚建好的会话：先按这次投屏的意愿决定它出不出声，再开始听它报声音情况。
    /// 必须在往它发第一帧之前调。
    private func adoptForAudio(_ session: any SinkSession) async {
        audioWatcher?.cancel()
        currentSession = session
        sessionAudio = .idle
        audioEpoch += 1
        let epoch = audioEpoch
        switch audioIntent {
        case .play:
            break
        case .paused:
            await session.pauseAudio()
            if audioIntent == .play { await session.resumeAudio() }
        case .displaced:
            await session.displaceAudio()
            if audioIntent == .play {
                await session.resumeAudio()
            } else if audioIntent == .paused {
                await session.pauseAudio()
            }
        }
        // 连接成功不等于接纳。这一步在首连和重连的身份核对之后；被拒的车不应收到切音源请求。
        if !Task.isCancelled, !sinkGate.isClosed { await session.receiverAccepted() }
        publishAudio()
        let changes = session.audioOutputChanges
        audioWatcher = Task { [weak self] in
            for await output in changes { await self?.sessionReported(output, epoch: epoch) }
        }
    }

    // MARK: - 给人看的实时状态

    /// 这一次 `run` 里已经结束的那几条会话送了多少、丢了多少（见 `sinkLiveStats`）。接收端说不出这些数时为 nil。
    private var endedSessionStats: SinkLiveStats?
    /// 仅转车麦的这一趟保留读数，重连共用同一只单调钟。
    private var microphoneBoard: MicrophoneUplinkBoard?

    /// 给人看的实时状态里接收端这一头的数：这一次投屏（这一次 `run`）到现在的累计——中途重连过的，把前面
    /// 几条会话的加上；积压和观众数是当前这条会话此刻的。两条会话之间只有前面的累计。接收端说不出为 nil。
    /// 只是读数：有人在看的时候上层每秒来问一次；编排器自己不拿它做任何判断。
    public var sinkLiveStats: SinkLiveStats? {
        guard let current = currentSession?.liveStats else { return endedSessionStats }
        return (endedSessionStats ?? SinkLiveStats()).adding(current: current)
    }

    /// 接收端那头的麦克风此刻有没有在往内容源送。这一次投屏不转麦克风（`relaysMicrophone` 没开）为 nil。
    public var microphoneUplink: MicrophoneUplink? {
        microphoneBoard?.current
    }

    /// 一条会话结束了：把它最后的累计并进来，并记一笔（`session.sent`）。
    ///
    /// 记的是界面上实时状态里那两个数的来历——`written` 就是「已发送」（往接收端写成了的画面幅数），
    /// `notDelivered` 就是「丢帧」（没送到接收端的），`clears` 是清队的次数：拿记录对得上最后看到的数。
    /// 它们和 `cast.end` 的 `frames` 不是一回事：那是内容源交出来的画面帧数，还没经过接收端。
    /// 说不出这些数的接收端不记。
    private func settle(_ session: any SinkSession, notes: (any DiagnosticNotes)?) {
        guard let last = session.liveStats else { return }
        endedSessionStats = (endedSessionStats ?? SinkLiveStats()).adding(current: last).settled
        notes?.note(
            "session.sent",
            [
                "written": "\(last.videoFramesSent)", "notDelivered": "\(last.videoFramesDropped)",
                "clears": "\(last.queueClears)",
            ])
    }

    /// 当前会话没了（中断、结束）：不再听它。意愿留着，给下一条会话用。
    private func releaseForAudio() {
        audioRestart.end()
        audioWatcher?.cancel()
        audioWatcher = nil
        currentSession = nil
        sessionAudio = .idle
        audioEpoch += 1
        publishAudio()
    }

    private func sessionReported(_ output: SinkAudioOutput, epoch: Int) async {
        // 只听当前这条会话的。上一条会话在它结束之后才送到的报告不算数。
        guard epoch == audioEpoch else { return }
        let previous = sessionAudio
        sessionAudio = output
        switch output {
        case .displaced:
            // 上层要求停着的时候，接收端把声音让给谁都不改变「是上层不要声音」。
            if audioIntent == .play { audioIntent = .displaced }
        case .idle:
            // 这条会话自己离开了「被占用」：接收端说还回来了；或者「被占用」这一条报得比上层的「恢复」
            // 晚到，把意愿又改了回去，而会话其实已经照「恢复」办了（两种情形都会记 by=receiver）。
            if previous == .displaced, audioIntent == .displaced {
                audioIntent = .play
                audioNotes?.note("session.audio.returned", ["by": "receiver"])
            }
        case .playing:
            break
        }
        audioIntentChanged()
        publishAudio()
        await tellSourceWhoHoldsAudio()
    }

    /// 只在有机会收到音乐的这段时间内量静默。等网、握手、起源、重连中丢帧或停解码的时间都不算。
    private func startListeningForAudioRestart(on clock: any TimeSource) {
        audioRestart.begin(clock: clock)
        audioIntentChanged()
    }

    /// 意愿可能变了：是「被占」就等内容源的音乐重新开始（`AudioRestartWatch`），别的不等。
    private func audioIntentChanged() {
        if audioIntent == .displaced { audioRestart.arm() } else { audioRestart.disarm() }
    }

    /// 声音被接收端占着的时候，内容源的音乐停了一阵又开始了（暂停之后再播、切歌）：这时要
    /// 重新向接收端声明——照 `resumeAudio()` 办。认到之后、走到这里之前意愿已经变了的不办。
    ///
    /// 认是发帧循环在它自己的任务里认的，办要进编排器才办：这中间上层要求停音、已触发恢复、投屏换了
    /// 一次，谁先进编排器算谁的。头一句就是拦这个的——拿掉它，刚要求停音时声音会自己又响起来。
    /// 那一下的先后摆不出来，所以不是 `private`：用例直接叫它。
    func musicRestarted(after quiet: TimeSpan, run: Int, notes: (any DiagnosticNotes)?) async {
        guard run == audioRun, audioIntent == .displaced else { return }
        notes?.note("session.audio.returned", ["by": "restart", "quietMs": "\(quiet.nanos / 1_000_000)"])
        await resumeAudio()
    }

    /// 把「声音此刻归不归接收端别的音源」告诉内容源：意愿是「被占」就是归，别的都不归。只在和上一次说的
    /// 不一样时说。
    ///
    /// 说的那一下要等内容源，等的工夫里意愿可能又变了：所以一次只有一处在说，说完回头再看，直到说的和
    /// 意愿对上——先后两次变化各起一处去说的话，哪一句后到说不准。
    private func tellSourceWhoHoldsAudio() async {
        guard !tellingSourceWhoHoldsAudio else { return }
        tellingSourceWhoHoldsAudio = true
        defer { tellingSourceWhoHoldsAudio = false }
        while let source = audioSource, toldSourceReceiverHoldsAudio != (audioIntent == .displaced) {
            toldSourceReceiverHoldsAudio = audioIntent == .displaced
            await source.setReceiverHoldsAudio(toldSourceReceiverHoldsAudio)
        }
    }

    /// 内容源说对端把声音要回去了（车载界面：声音被车机别的音源占着、手机因此暂停之后，用户在车载界面上
    /// 按了播放）：这是用户在车载界面上的明确动作，编排器据此调用 `resumeAudio()` 重新声明——接收端会把声音从它别的音源那里拿回来。
    /// 这时候意愿已经不是「被占」的（上层刚恢复过、刚要求停着）不办。
    private func sourceReclaimedAudio(run: Int, notes: (any DiagnosticNotes)?) async {
        guard run == audioRun, audioSource != nil, audioIntent == .displaced else { return }
        notes?.note("session.audio.returned", ["by": "source"])
        await resumeAudio()
    }

    /// 往上报的声音情况：被占用的记忆盖过会话自己的说法（重连后的新会话被我们按着不出声，它自己报的是
    /// 「没在送」，但对用户来说仍然是「接收端在放别的声音」）；其余时候就是当前会话自己报的，
    /// 两条会话之间是「没在送」。只在变化时报。
    private func publishAudio() {
        let value: SinkAudioOutput = audioIntent == .displaced ? .displaced : sessionAudio
        guard value != reportedAudio else { return }
        reportedAudio = value
        onAudioOutput?(value)
    }

    // MARK: - 画面格式

    /// 内容源正在按什么格式出帧（启动时给它的，或者最近一次换成功的）。还没启动时为 nil。
    /// 源换不了、而变的只是帧率或带不带声音时，记的是接收端要的那个：同一个格式不问第二遍。
    ///
    /// 画面多大跟着告诉回注那一头（`InputRouter.pictureIs`）：排着的移动「离没离开过原地」照这个尺寸的像素量。
    private var sourceFormat: NegotiatedFormat? {
        didSet { inputRouter.pictureIs(sourceFormat.map { (width: $0.width, height: $0.height) }) }
    }
    private var onFormatChange: (@Sendable (NegotiatedFormat) -> Void)?
    /// 接收端要的格式内容源出不了：这次投屏以它结束。
    private var formatFailure: (any Error)?

    /// 接收端要的画面格式变了、内容源却不能在投屏中途改，这次投屏因此结束时：从什么格式变成了什么格式。
    /// `run` 抛错返回之后读；别的结束方式是 nil。上层据此知道这不是接收端的毛病——重新开始一次，
    /// 新建的内容源按 `to` 出就行。
    public private(set) var unfollowedFormatChange: FormatChange?

    public struct FormatChange: Sendable, Equatable {
        public let from: NegotiatedFormat
        public let to: NegotiatedFormat
    }

    private enum FormatOutcome {
        /// 源本来就在按这个格式出。
        case unchanged
        /// 源按新格式重来了：接下来交出的第一帧是新格式的关键帧。
        case reformatted
        /// 源换不了，但变的只是帧率、带不带声音：照旧出，接着投。
        case keptAsIs
        /// 源换不了，画面尺寸或编码又变了：这次投屏没法继续，原因在 `formatFailure`。
        case incompatible
    }

    /// 接收端现在要 `format`：和内容源正在出的不一样的话，让源按它重来。
    ///
    /// 任一时刻至多一处在调它：会话中途的由那条会话的监视任务调，`stream` 等这个任务结束才返回；
    /// 重连后的由 `run` 自己调。所以不会有两次换格式交错着进到源里。
    private func follow(
        _ format: NegotiatedFormat, source: any ProjectionSource, notes: (any DiagnosticNotes)?
    ) async -> FormatOutcome {
        guard let current = sourceFormat, current != format else { return .unchanged }
        let change: KeyValuePairs = ["from": Self.describe(current), "to": Self.describe(format)]
        if await source.reformat(to: format) {
            sourceFormat = format
            notes?.note("source.reformat", change)
            return .reformatted
        }
        // 这条会话正在收尾、或者被喊停了：源没换成也许只是因为被打断，不能据此判这次投屏失败。
        // 它还在按原来的格式出；下一条会话建好之后要的格式还是不一样的话，那时再让它换。
        if Task.isCancelled { return .keptAsIs }
        notes?.note("source.reformat.unsupported", change)
        if current.width == format.width, current.height == format.height,
            current.videoCodec == format.videoCodec
        {
            // 画面还是那个尺寸、那种编码，接收端照样解得了。
            sourceFormat = format
            return .keptAsIs
        }
        formatFailure = ProtocolError.negotiationFailed(
            "接收端要的画面从 \(Self.describe(current)) 变成了 \(Self.describe(format))，"
                + "内容源不能在投屏中途改画面格式")
        unfollowedFormatChange = FormatChange(from: current, to: format)
        return .incompatible
    }

    /// 会话中途接收端改了格式。返回 false：这次投屏没法继续了。
    private func formatChanged(
        _ format: NegotiatedFormat, source: any ProjectionSource, notes: (any DiagnosticNotes)?
    ) async -> Bool {
        switch await follow(format, source: source, notes: notes) {
        case .unchanged:
            return true
        case .reformatted, .keptAsIs:
            if !Task.isCancelled { onFormatChange?(format) }
            return true
        case .incompatible:
            return false
        }
    }

    private static func describe(_ format: NegotiatedFormat) -> String {
        "\(format.width)x\(format.height)@\(format.fps) \(format.videoCodec)"
            + (format.hasAudio ? "+audio" : "")
    }

    // MARK: - 投屏

    /// 链路掉线的哨兵错误：与「会话出错」区分开——掉线不是失败，不计入重连额度、不退避，
    /// 而是等热点恢复再立刻重连。
    private struct LinkLost: Error {}

    /// 上层让接收端先歇着的哨兵错误：同样不是失败，不计入重连额度、不退避，等放行再连。
    private struct Suspended: Error {}

    /// 一开始就没有网络，等了 `waited` 也没等来：这一次投屏没能开始。
    public struct LinkNeverCameUp: Error, Equatable, Sendable {
        public let waited: TimeSpan
        public init(waited: TimeSpan) { self.waited = waited }
    }

    /// 开投时给的是一台暂定的接收端（还不知道它在网络上的地址），网络来了之后上层也没能找到它
    /// （`run` 的 `locatePeer` 答了 nil）：这一次投屏没能开始。
    public struct PeerNotLocated: Error, Equatable, Sendable {
        public init() {}
    }

    /// 首连被叫歇着 / 撞上断网、不算失败地重来，重来了 `heldFirstConnectRetries` 次之后又被叫歇着：不再陪着等。
    public struct HeldTooOften: Error, Equatable, Sendable {
        public init() {}
    }

    /// 重连之前上层说这一轮连哪一台（`run` 的 `resolvePeer`）。
    public enum ReconnectTarget: Sendable, Equatable {
        /// 连这一台：上层认得出这一次投屏的接收端此刻就在这儿（它自己宣告出来的，地址可能已经换了）。
        /// 这样连上、握手里报的却是别的接收端的（上层看到的宣告是旧的）：那个地址记下、下一回问的时候告诉上层
        /// （`resolvePeer` 的第二个参数）——同一台另有一条宣告的话它好改答那一条。上层还照样答记下的地址的
        /// 那几轮不再去连，照 `holdOff` 办；它改口说不准了、不连了之后再这样答，再信一次。
        case connect(DiscoveredPeer)
        /// 连这一台试试：上层这会儿看不见那台接收端、说不准它在不在这个地址上（刚掉线的多半不在清单里，照旧去试
        /// 原来的地址）。这一次投屏里在这个地址上握手握到过别的接收端的（`AnotherReceiverAnswered`），这一轮
        /// 不连、照 `holdOff` 办——再去连，那一台就又被邀请一次。
        case unconfirmed(DiscoveredPeer)
        /// 这一轮不连：上层明知接收端原来的地址上现在是另一台（编号不同）。去连的话连上的是别人的车。
        /// 编排器照「连不上」算一次（`ReceiverAddressTaken`）、退避之后再来问，内容源照旧留着。
        case holdOff
    }

    /// 接收端的地址上现在是另一台：重连时不去连，或握手没有报编号而上层已收到冲突的宣告。
    public struct ReceiverAddressTaken: Error, Equatable, Sendable {
        public init() {}
    }

    /// 重连握上了手，可那一头报的编号（`SinkSession.receiverIdentity`）和这一次投屏先前的会话报的不一样：原来的
    /// 地址上换了一台。那条会话当场拆掉——不报「连上了」、不给它发画面、不让内容源照它的格式重来；和连不上
    /// 一样算一次失败。
    ///
    /// 比的两头都是握手里报的那个编号（同一个来源）。没报的不能据此排除，但上层可能在握手期间收到了
    /// 明确冲突的宣告（`acceptsSilentReceiver`）。
    ///
    /// 头一次连接也可能抛它：上层说了头一条会话握手里报的编号得是哪一个（`run` 的 `firstReceiverMustSay`），
    /// 握上手报的是另一个。同样当场拆掉——不往上说它是谁、不报「连上了」、内容源不启动；这时没有可等的，
    /// `run` 以它结束。
    public struct AnotherReceiverAnswered: Error, Equatable, Sendable {
        public init() {}
    }

    /// 这条会话握手里接收端报的编号（`SinkSession.receiverIdentity`）；没报、报的是空串为 nil。空串等于没报：说不出
    /// 是谁，也说不出不是谁——不往上说、不拿它当「另一个编号」、也不记成这台接收端的编号。
    private static func identity(saidBy session: any SinkSession) -> String? {
        guard let said = session.receiverIdentity, !said.isEmpty else { return nil }
        return said
    }

    /// 握手有编号就照握手核对。没报的在放行前再问一次上层：找地址到握手完成之间，清单可能已经变了。
    private static func receiverConflict(
        at peer: DiscoveredPeer, said: String?, expected: String?,
        ifSilent: (@Sendable (DiscoveredPeer) async -> Bool)?
    ) async -> (any Error)? {
        if let said {
            guard let expected, said != expected else { return nil }
            return AnotherReceiverAnswered()
        }
        guard await ifSilent?(peer) == false else { return nil }
        return ReceiverAddressTaken()
    }

    /// 首连连到一半被叫歇着、或者连不成的那一刻门闩关着 / 网断着，不算失败地重来最多这么多次。
    public static let heldFirstConnectRetries = 2

    /// 连接收端，同时等一件「该把这次连接取消」的事（`until` 返回 true）：那件事先到，这次连接当场取消。
    /// 结果照原样交回去——连成了的会话，或者连不成 / 被取消时抛的错。
    ///
    /// 连接和等着的那一头放在一个任务组里，都跟着取消走：所在任务**已经被取消了才走到这里的**，这次连接一下
    /// 都不去连。另起一个任务去连的话它不跟着，会先去连一下才被叫停。
    private static func connect(
        _ sink: any ProjectionSink, to peer: DiscoveredPeer, env: RuntimeEnv,
        cancelledWhen until: @escaping @Sendable () async -> Bool
    ) async -> Result<any SinkSession, any Error> {
        enum Arrival: Sendable {
            case connected(Result<any SinkSession, any Error>)
            case cancelIt(Bool)
        }
        // 已经被取消了才走到这里的：连任务组都不用建（等着的那一头也就不用起来再收）。
        if Task.isCancelled { return .failure(CancellationError()) }
        return await withTaskGroup(of: Arrival.self) { group in
            group.addTask {
                do {
                    try Task.checkCancellation()
                    return .connected(.success(try await sink.connect(to: peer, env: env)))
                } catch {
                    return .connected(.failure(error))
                }
            }
            group.addTask { .cancelIt(await until()) }
            var outcome: Result<any SinkSession, any Error> = .failure(CancellationError())
            for await arrival in group {
                switch arrival {
                case .connected(let result):
                    // 连接有结果了：等着的那一头不用等了。
                    outcome = result
                    group.cancelAll()
                case .cancelIt(let should):
                    // 那件事到了：把连接取消，接着等它收场。（等着的那一头是被取消才返回的话，不动。）
                    if should { group.cancelAll() }
                }
            }
            return outcome
        }
    }

    /// 连接收端，同时盯着内容源：连的工夫里内容源的流结束了，这次连接当场取消，不等它自己超时。结果照原样
    /// 交回去——连成了的会话、连不成（或被取消）抛的错；叫它的那一段随后看到「内容源结束了」，自己收场
    /// （连成了的那条会话拆掉；抛的错不算又一次失败）。
    private static func connectUnlessSourceEnds(
        _ sink: any ProjectionSink, to peer: DiscoveredPeer, env: RuntimeEnv, feed: FrameFeed
    ) async throws -> any SinkSession {
        let outcome = await connect(sink, to: peer, env: env) {
            await feed.untilSourceEnds()
            return !Task.isCancelled
        }
        return try outcome.get()
    }

    /// 本地网络此刻不在、可「断了」还没报出来：最多等这么久，等它报出来或者回来（见 `waitUntilAbsenceSettles`）。
    ///
    /// 这个数跟着连通性监听走，不写死：监听说得出「不在了最慢多久报断」
    /// （`ConnectivityMonitor.reportsDownWithin`——先得看见网卡没了，看见之后再持续一阵；实车的热点没外网，
    /// 系统不说路径变了，靠监听每秒自己看的那一次，默认 1 + 2.5 = 3.5 秒）就在它上面加 `absenceSettleMargin`；
    /// 说不出的用 `absenceReportFallback`。原来写死 3 秒，比监听最慢的那一种还短半秒：到点没等到报断，白吃掉
    /// 两次「不算数的重来」里的一次。
    public static func absenceSettleLimit(for monitor: any ConnectivityMonitor) -> TimeSpan {
        let slowestReport = monitor.reportsDownWithin ?? absenceReportFallback
        return TimeSpan(nanos: slowestReport.nanos + absenceSettleMargin.nanos)
    }

    /// 监听说不出「最慢多久报断」时当它是这么久：`LocalLinkMonitor` 默认的那一种（每 1 秒自己看一次 + 没了
    /// 持续 2.5 秒才报）。
    public static let absenceReportFallback: TimeSpan = .milliseconds(3500)
    /// 在监听答的那个数上留的余量：这里是每 `absenceLookEvery`（250 毫秒）看一眼读数的，报断的那一刻到这里
    /// 看见最多再晚这么多；另一半留给闹钟晚到。
    public static let absenceSettleMargin: TimeSpan = .milliseconds(500)
    static let absenceLookEvery: TimeSpan = .milliseconds(250)

    /// 连不成的那一刻本地网络已经不在了，只是还没报断：等到它报断（之后照「等网络」走），或者它回来了（只是
    /// 闪了一下，可以再连），或者过了 `absenceSettleLimit(for:)`。不等的话「等网络」那一步看到的读数还是通，
    /// 当场就再连、再败，两次不算数的重来一眨眼用完。所在任务被取消也返回。
    ///
    /// 「过了多久」按看过几眼数（每一眼算 `absenceLookEvery`），不拿钟的读数相减：进程被系统冻住几秒再醒来，
    /// 钟的读数一口气跳过上限，而监听那只报断的闹钟也是这一刻才到点——拿读数算的话，这边抢先一步看到「读数
    /// 还是通、已经到点」就出去了，几微秒之后监听才报断，白用掉一次不算数的重来。按眼数的话醒来只算一眼，
    /// 下一眼它已经报断了。
    private static func waitUntilAbsenceSettles(
        _ monitor: any ConnectivityMonitor, clock: any TimeSource
    ) async {
        let limit = absenceSettleLimit(for: monitor)
        var waited: Int64 = 0
        while !Task.isCancelled, monitor.current() != .down, monitor.isPresentNow() == false,
            waited < limit.nanos
        {
            await sleep(clock, absenceLookEvery)
            waited += absenceLookEvery.nanos
        }
    }

    private final class GateTripped: @unchecked Sendable {
        private let lock = NSLock()
        private var tripped = false
        func mark() { lock.withLock { tripped = true } }
        var isSet: Bool { lock.withLock { tripped } }
    }

    /// 连接收端，同时盯着门闩：连成了返回会话；连的工夫里被叫歇着，这次连接当场收掉（叫它的任务取消；它要是
    /// 照样连成了，那条会话正常告别）返回 nil。连不成抛它的错。
    private static func connectUnlessHeld(
        _ sink: any ProjectionSink, to peer: DiscoveredPeer, env: RuntimeEnv, gate: SinkGate
    ) async throws -> (any SinkSession)? {
        let tripped = GateTripped()
        let outcome = await connect(sink, to: peer, env: env) {
            let closed = await gate.untilClosed()
            if closed, !Task.isCancelled { tripped.mark() }
            return closed
        }
        // 歇没歇着既看门闩此刻的样子，也看本次连接是否已被门闩取消：若刚被 `suspendSink()` 取消、
        // 还没收完场 `resumeSink()` 又立刻把门闩打开，仍须视为「歇过一次、重连」而不是向外抛 `CancellationError`。
        let held = gate.isClosed || (tripped.isSet && !Task.isCancelled)
        switch outcome {
        case .success(let session):
            guard held else { return session }
            // 被叫歇着的那一下它正好连成了：用不上，趁网还在告别。
            await tearDown(session)
            // 收掉的这一条上接收端已经要求过停下：不是「歇一会儿再连」的事，这一次投屏到此为止
            // （见 `ReceiverAskedToStop`）。
            if session.terminalFailure is ReceiverAskedToStop { throw ReceiverAskedToStop() }
            return nil
        case .failure(let error):
            // 握手途中接收端要求停下：正被叫歇着也不当成「没连成、等放行再连」。
            if error is ReceiverAskedToStop { throw error }
            if held { return nil }
            throw error
        }
    }

    /// 首连之前链路是断的话最多等这么久（`run` 的 `linkWaitAtStart` 的默认值）。
    ///
    /// 没有真机上的数。要够车载界面的内容源把手机带上 Wi‑Fi（它先起来、让手机自己去连，几秒到十几秒），
    /// 又要短于那个源自己等手机的 45 秒——不然用户看到的是「手机没有连过来」，其实是没有网络。
    public static let startLinkLimit: TimeSpan = .seconds(30)
    /// 内容源自己主动断开 Wi‑Fi 重连（`suspendSink()`）时，首连等网回来的上限：
    /// 实车上踢断车机热点后系统 37.8 秒才连回，30 秒会赶在回网之前判失败；放到 60 秒盖过它。
    public static let suspendedLinkLimit: TimeSpan = .seconds(60)

    /// - Parameters:
    ///   - maxReconnects: 连续失败多少次之内还重连。一条会话活过 `stableAfter` 就算站稳，之前的失败不再累计。
    ///   - keepReconnecting: 连续失败超过 `maxReconnects` 次时再问一声上层：返回 `true` 则继续按现有退避
    ///     重试，直到连上、内容源结束、收到非继续错误或上层取消（如控制器的两分钟期限）；不给则一律放弃。
    ///   - backoff: 重连前的等待。
    ///   - maxBackoff: 给了它，等待随连续失败次数翻倍、以它封顶；不给则每次都等 `backoff`。
    ///   - stableAfter: 会话活过这么久即视为稳定。
    ///   - linkWaitAtStart: 首连之前链路是断的话最多等多久；到点抛 `LinkNeverCameUp`。只管开头这一次：
    ///     投着的时候掉了网、等它回来没有这个时限。
    ///   - relaysMicrophone: 要不要把接收端那头的麦克风声音转给内容源（内容源说要的时候，见
    ///     `ProjectionSource.microphoneRequests()`）。不开就连问都不问内容源，和没有这回事一样。
    ///   - resolvePeer: 每次重连前调用，换回接收端当前的地址（车机重启热点后地址可能变）。给它的是这一次投屏的
    ///     接收端上一次连上时的那一台：开投时的（或者 `locatePeer` 答出来的），重连连到过别的地址之后是最近
    ///     连上的那一个。答
    ///     `.holdOff` 是这一轮不连（它原来的地址上现在明明是另一台），照连不上算一次、退避之后再来问；
    ///     `.connect` 和 `.unconfirmed` 的分别见 `ReconnectTarget`。不给则一直照 `.unconfirmed` 连首连时的那个。
    ///     第二个参数是这一次投屏里上层答过 `.connect`、握上手却是别的接收端的那几个地址（上层改口之前一直
    ///     带着）：同一台接收端另有一条宣告的，上层照它改答那一条。
    ///     连上之后握手里报的编号和这一次投屏先前报的不一样的，当场拆掉、照连不上算一次
    ///     （`AnotherReceiverAnswered`）。
    ///   - locatePeer: 给了它：**首连之前**（网络已经来了之后）调一次，给的是开投时的那一台，要它答出真正
    ///     去连的那一台——开投时还不知道接收端在网络上的地址的那一种用（蓝牙上听到的车机：手机先连上它的
    ///     Wi‑Fi，再在网络上找它）。可以等，等多久由它自己定；
    ///     答 nil 是没找到，这一次以 `PeerNotLocated` 结束（内容源要是已经被上层先起来了，上层自己停）。
    ///     答出来的那一台就是这一次投屏的接收端：`onEvent` 的 `.connecting` 带的是它，之后重连找的也是它。
    ///   - firstReceiverMustSay: 给了它：头一条会话握手里报的编号（`SinkSession.receiverIdentity`）得是这一个。
    ///     上层在等一台它认得的接收端、而去连的那个地址上是谁事先看不出来（没人宣告、试连到的那一行）时给。
    ///     报的是另一个：那条会话当场拆掉，`run` 以 `AnotherReceiverAnswered` 结束——排在 `onReceiverIdentity`、
    ///     `.connected`、启动内容源前面，所以不往上说它是谁、不报「连上了」、一帧都不发（内容源要是已经被上层
    ///     先起来了，上层自己停）。握手里没报编号、没有别的冲突的照常用——这一次投屏认定的还是这一个编号，
    ///     重连握到报别的编号的照 `resolvePeer` 那里说的拆掉。
    ///   - acceptsSilentReceiver: 每次握手没报编号时，拿这一次实际连的地址来问（首连和重连都问）。清单已经明确
    ///     换成另一台的答 false，同报了别的编号一样当场拆掉。不给、认不出的照旧兼容。
    ///   - onEvent: 进度回报。在编排器内同步调用，须轻量。
    ///   - audioPaused: 这次投屏一开始声音就先停着（用户关着「传声音」）。投屏中用 `pauseAudio()` /
    ///     `resumeAudio()` 改。
    ///   - audioDisplaced: 这次投屏一开始就当声音被接收端别的音源占着（上一次投屏结束时正被占着、这一次是
    ///     自动连上的）：先不出声，报 `.displaced`，内容源也被告知（`setReceiverHoldsAudio(true)`），直到
    ///     `resumeAudio()`、内容源说对端把声音要回去了、或者内容源的音乐停了一阵又开始了。`audioPaused` 也
    ///     给了的话听它的。
    ///   - onAudioOutput: 接收端那头声音情况的回报，只在变化时调（第一次是会话建好时的当前情况）。
    ///     同样在编排器内同步调用，须轻量。
    ///   - onPresence: 接收端切到别的界面（`.away`）、正在自己恢复画面（`.recovering`）、回到投屏页面
    ///     （`.presenting`）时调，只在变化时调；一次投屏从「在显示」算起，所以第一次调一定不是
    ///     `.presenting`。前两种期间会话照常活着，编排器不重连、不算失败，声音照送。同样须轻量。
    ///   - onFormatChange: 接收端在一条会话的中途改了它要的格式、投屏照常继续时调，给的是新格式。
    ///     重连后协商出不一样的格式不走这里（`onEvent` 的 `.connected` 已经带着）。同样须轻量。
    ///   - onPace: 接收端说它跟不上内容源出画面的速度了（`SinkSession.paceChanges` 报出 `.fallingBehind`）
    ///     时调，给的就是它报的那个值；「跟得上」不调。一条会话最多调一次，重连出来的新会话可能再调——
    ///     「一次投屏只认一回」由上层去重。只是告诉上层：这条会话照常送，编排器不自己让内容源少出画面。
    ///     不在编排器里调（在看着那条会话的任务里），须轻量、可以从任何任务调。一条会话的回报都在它收尾
    ///     做完之前调完：之后的重连、结束（`onEvent`）排在它后面。
    ///   - onReceiverMicrophone: 每建好一条会话、而且接收端说得出自己有没有麦克风
    ///     （`SinkSession.receiverHasMicrophone` 不是 nil）时调一次，给的就是那个值；排在那条会话的
    ///     `.connected` 前面。说不出的不调。在编排器内同步调用，须轻量。
    ///   - onReceiverBluetoothAddress: 每建好一条会话、而且接收端在握手里报了它的蓝牙地址
    ///     （`SinkSession.receiverBluetoothAddress` 不是 nil）时调一次，紧跟在 `onReceiverMicrophone` 后面、
    ///     `.connected` 前面。没报的不调。在编排器内同步调用，须轻量。
    ///   - onReceiverIdentity: 每建好一条会话、而且接收端在握手里报了自己的身份（`SinkSession.receiverIdentity`
    ///     不是 nil）时调一次，排在同一条会话的 `onReceiverMicrophone` 前面（那一项是按接收端记的，要先知道它
    ///     是谁）。没报的不调。在编排器内同步调用，须轻量。
    public func run(
        source: any ProjectionSource,
        sink: any ProjectionSink,
        peer: DiscoveredPeer,
        env: RuntimeEnv,
        maxReconnects: Int = 3,
        backoff: TimeSpan = .milliseconds(200),
        maxBackoff: TimeSpan? = nil,
        stableAfter: TimeSpan = .seconds(10),
        linkWaitAtStart: TimeSpan = SessionCoordinator.startLinkLimit,
        relaysMicrophone: Bool = false,
        resolvePeer: (
            @Sendable (DiscoveredPeer, _ answeredAsAnotherAt: Set<String>) async -> ReconnectTarget
        )? =
            nil,
        locatePeer: (@Sendable (DiscoveredPeer) async -> DiscoveredPeer?)? = nil,
        keepReconnecting: (@Sendable (any Error) -> Bool)? = nil,
        firstReceiverMustSay: String? = nil,
        acceptsSilentReceiver: (@Sendable (DiscoveredPeer) async -> Bool)? = nil,
        onEvent: (@Sendable (SessionEvent) -> Void)? = nil,
        audioPaused: Bool = false,
        audioDisplaced: Bool = false,
        onAudioOutput: (@Sendable (SinkAudioOutput) -> Void)? = nil,
        onFormatChange: (@Sendable (NegotiatedFormat) -> Void)? = nil,
        onPresence: (@Sendable (SinkPresence) -> Void)? = nil,
        onPace: (@Sendable (SinkPace) -> Void)? = nil,
        onReceiverMicrophone: (@Sendable (Bool) -> Void)? = nil,
        onReceiverIdentity: (@Sendable (String) -> Void)? = nil,
        onReceiverBluetoothAddress: (@Sendable (String) -> Void)? = nil
    ) async throws {
        // 一次 run 是一次投屏：声音的意愿从头来，结束时清掉。
        audioIntent = audioPaused ? .paused : audioDisplaced ? .displaced : .play
        toldSourceReceiverHoldsAudio = false
        audioRun += 1
        reportedAudio = nil
        self.onAudioOutput = onAudioOutput
        self.audioNotes = env.notes
        sourceFormat = nil
        formatFailure = nil
        unfollowedFormatChange = nil
        self.onFormatChange = onFormatChange
        reportedPresence = .presenting
        self.onPresence = onPresence
        endedSessionStats = nil
        let microphoneBoard = MicrophoneUplinkBoard(clock: env.clock)
        // 录音任务随接收端连接收尾，但空录音的重试条件跟着这一次投屏的连续需求走。
        let microphoneRelay = MicrophoneRelayInHand()
        self.microphoneBoard = relaysMicrophone ? microphoneBoard : nil
        defer {
            self.microphoneBoard = nil
            self.onPresence = nil
            audioWatcher?.cancel()
            audioWatcher = nil
            currentSession = nil
            audioSource = nil
            audioRestart.end()
            self.onAudioOutput = nil
            self.audioNotes = nil
            self.onFormatChange = nil
            // 上一趟退出时若接收端仍处于被挂起状态，清掉门闩免得复用同一编排器的下一趟永久卡在 waitForResume。
            sinkGate.open()
        }
        // 首连前：上层正让接收端歇着的话先等放行；热点此刻是断的，先等它恢复，别对着断网硬连。
        // 等网络只挡「连接收端」这一步，而且有时限：一开始就没有网络、一直不来，这一次到此为止，说得出原因
        // （内容源要不要趁这工夫先起来是上层的事——车载界面的源正是靠先起来把手机带上 Wi‑Fi 的）。
        let preSuspended = sinkGate.isClosed
        await Self.waitForResume(sinkGate, clock: env.clock, onEvent: onEvent, notes: env.notes)
        let firstLinkLimit = preSuspended ? max(linkWaitAtStart, Self.suspendedLinkLimit) : linkWaitAtStart
        let linkCame = await Self.waitForLink(
            env.connectivity, clock: env.clock, limit: firstLinkLimit, onEvent: onEvent, notes: env.notes)
        try Task.checkCancellation()
        guard linkCame else { throw LinkNeverCameUp(waited: firstLinkLimit) }
        // 开投时给的是暂定的接收端：网络来了，问上层真正要连的是哪一台。没找到就到此为止；问的工夫里被喊停
        // 也不去连。
        var peer = peer
        if let locatePeer {
            let located = await locatePeer(peer)
            try Task.checkCancellation()
            guard let located else { throw PeerNotLocated() }
            peer = located
        }
        // 先连一次拿到协商格式，再启动源；媒体流跨重连沿用同一迭代器续传。
        // 告诉接收端「这一次投屏开始了」：只在这里说一次，下面重连的那些连接不说。
        sink.castBegins()
        // 首连也受「歇着」和断网管（实车冷连握手要 5 秒，内容源在这半路叫手机重新连一次 Wi‑Fi 是会撞上的）：
        // - 连到一半被叫歇着：这次连接当场收掉（趁网还在；连成了的那一条正常告别），等放行、等网回来再连；
        // - 连不成的那一刻门闩关着、或者网正断着：同样等放行、等网再连。「网正断着」也认还没报出来的那一种：
        //   本地网络没了要持续一阵才报断（免得闪一下就拆会话），连不成的那一刻读数可能还是通——所以再当场问
        //   一句「此刻在不在」（`ConnectivityMonitor.isPresentNow`）；不在的话先等它报断
        //   （或者回来），再照「等网络」走。问不出来的（nil）照旧当成普通的连不成。
        // 这样的重来不算失败、不计重连额度，`castBegins()` 也不再说；最多 `heldFirstConnectRetries` 次，每一段
        // 等待用的是现成的时限（等放行 `suspendLimit`、等网络 `linkWaitAtStart`）。别的连不成照旧当场抛出去。
        var session: any SinkSession
        var heldRetries = 0
        while true {
            onEvent?(.connecting(peer: peer, attempt: 0))
            let why: String
            // 连不成的那一刻本地网络已经没了、可还没报断。
            var goneButNotReported = false
            do {
                if let connected = try await Self.connectUnlessHeld(sink, to: peer, env: env, gate: sinkGate)
                {
                    session = connected
                    break
                }
                why = "suspended"
            } catch {
                try Task.checkCancellation()
                // 头一次连接的握手途中接收端要求停下：下面那几种「不算数的重来」（正被叫歇着、网断着、网刚没了
                // 还没报出来）都不走——等一等再去连，等于把它刚退出的投屏又拉回来。
                if error is ReceiverAskedToStop {
                    env.note("session.stopped", ["by": "receiver", "during": "connect"])
                    throw error
                }
                if sinkGate.isClosed {
                    why = "suspended"
                } else if env.connectivity?.current() == .down {
                    why = "link"
                } else if env.connectivity?.isPresentNow() == false {
                    why = "link"
                    goneButNotReported = true
                } else {
                    throw error
                }
                guard heldRetries < Self.heldFirstConnectRetries else { throw error }
            }
            try Task.checkCancellation()
            guard heldRetries < Self.heldFirstConnectRetries else { throw HeldTooOften() }
            heldRetries += 1
            env.note("session.first_connect.held", ["why": why, "n": "\(heldRetries)"])
            await Self.waitForResume(sinkGate, clock: env.clock, onEvent: onEvent, notes: env.notes)
            if goneButNotReported, let monitor = env.connectivity {
                await Self.waitUntilAbsenceSettles(monitor, clock: env.clock)
            }
            let retryLinkLimit =
                why == "suspended" ? max(linkWaitAtStart, Self.suspendedLinkLimit) : linkWaitAtStart
            let back = await Self.waitForLink(
                env.connectivity, clock: env.clock, limit: retryLinkLimit, onEvent: onEvent, notes: env.notes
            )
            try Task.checkCancellation()
            guard back else { throw LinkNeverCameUp(waited: retryLinkLimit) }
        }
        let firstSaid = Self.identity(saidBy: session)
        let conflict = await Self.receiverConflict(
            at: peer, said: firstSaid, expected: firstReceiverMustSay, ifSilent: acceptsSilentReceiver)
        if Task.isCancelled {
            // 连上的那一刻被喊停：这条会话用不上了，内容源也不必启动。
            await Self.tearDown(session)
            throw CancellationError()
        }
        // 上层说了头一条会话握手里报的编号得是哪一个，报的是另一个：不是要的那一台。当场拆掉，这一次到此为止
        // ——还没往上说它是谁、没报「连上了」、内容源没启动。
        if let conflict {
            await Self.tearDown(session)
            throw conflict
        }
        // 这一次投屏的接收端在握手里报的编号：头一条报了的会话说了算，重连握上手的那一头拿它核对
        // （`AnotherReceiverAnswered`）。握到过别的接收端的那些地址记在 `strangersAt` 里。
        // 头一条没报、而上层说了它得是哪一个（`firstReceiverMustSay`）的：照上层说的那一个核对——头一条没报
        // 只是说不出不是它，这一次投屏认定的还是那一台；空着的话重连握到报别的编号的也照样接上。
        var receiverSaid = firstSaid ?? firstReceiverMustSay
        var strangersAt: Set<String> = []
        // 上层担保过「它就在这儿」（`.connect`）、握上手却是别的接收端的那几个地址：上层还照样担保着的时候不再去连
        // ——它那一头看到的宣告可能是原来那一台留下的旧的，每连一次别人的那一台就被邀请一次（出过：退避一到就连
        // 一回，一直连到这一次投屏收场）。每一回问都带给上层：同一台另有一条宣告的，它改答那一条（只记一个
        // 地址、不告诉上层的时候，两条旧宣告会轮着被握手，真的那一条排在后面就永远轮不到）。上层改了口
        // （看不见它了、说不准了）或者连回去了就不算数了，之后再担保是新的一回，再信一次。
        var vouchedWronglyAt: Set<String> = []
        // 先说它是谁、再说它有没有麦克风：后一样是按接收端记的，试连到的那一台要先认成那台车机才记得到它名下。
        if let firstSaid { onReceiverIdentity?(firstSaid) }
        if let hasMicrophone = session.receiverHasMicrophone { onReceiverMicrophone?(hasMicrophone) }
        if let address = session.receiverBluetoothAddress { onReceiverBluetoothAddress?(address) }
        onEvent?(.connected(session.negotiated))
        await adoptForAudio(session)
        if Task.isCancelled {
            // 按住新会话不让出声的那一下期间被喊停：同样不启动内容源。
            await Self.tearDown(session)
            throw CancellationError()
        }
        let frames: AsyncStream<MediaFrame>
        do {
            let format = session.negotiated
            frames = try await source.start(prefer: format, env: env.forSource(sendingTo: sink))
            sourceFormat = format
        } catch {
            // 源起不来：刚建好的会话要拆掉，不能留着占端口。
            await Self.tearDown(session)
            throw error
        }
        // 内容源起来了：声音此刻归不归接收端别的音源，从这里起告诉它；它说对端把声音要回去了，听着。
        audioSource = source
        await tellSourceWhoHoldsAudio()
        // 这个任务跟着这一次 `run`：退出时取消（它只在等流里的下一个值，取消就结束，所以不等它）。取消的那一下
        // 它要是正走到 `sourceReclaimedAudio` 的门口，由 `audioRun` 拦着，算不到下一次投屏头上。
        let reclaims = await source.audioReclaims()
        let thisRun = audioRun
        let reclaimWatcher = Task { [weak self] in
            for await _ in reclaims { await self?.sourceReclaimedAudio(run: thisRun, notes: env.notes) }
        }
        defer { reclaimWatcher.cancel() }
        let feed = FrameFeed(frames)
        let injector = InputInjector(source)
        // 先让预览的触摸送得进来，再报「出画面了」：上层一看到这一声就可以送。
        inputRouter.castBegan(injector, notes: env.notes)
        defer {
            // 预览那一头还按着的先替它放开（排进队列），再说「不再接新的」。
            inputRouter.castEnded()
            injector.finish()
            // 不管怎么退出（喊停、源结束、重连额度用尽），在途的那次取帧都取消掉：
            // 不能指望内容源的 stop() 一定会把流结束，否则留下一个永远等着的任务。
            feed.close()
        }
        startListeningForAudioRestart(on: env.clock)
        onEvent?(.streaming)
        var failures = 0
        var sessionStart = env.clock.now()
        var generation = 0

        while true {
            generation += 1
            let interruption = await Self.stream(
                to: session, generation: generation, feed: feed, input: inputRouter,
                connectivity: env.connectivity, gate: sinkGate, notes: env.notes,
                videoWaitsOn: source.capabilities.videoStampedOnArrival ? env.clock : nil,
                audioRestart: audioRestart,
                musicRestarted: { quiet in
                    await self.musicRestarted(after: quiet, run: thisRun, notes: env.notes)
                },
                microphoneFor: relaysMicrophone ? source : nil, microphoneBoard: microphoneBoard,
                microphoneRelay: microphoneRelay,
                formatChanged: { format in
                    await self.formatChanged(format, source: source, notes: env.notes)
                },
                presenceChanged: { presence in await self.presenceChanged(presence) },
                fellBehind: onPace,
                videoBackpressure: { active in await source.setVideoBackpressure(active) })
            settle(session, notes: env.notes)
            releaseForAudio()
            // 这条会话没了：接下来要么重连（邀请会把接收端拉回投屏页面），要么这次投屏结束。
            presenceChanged(.presenting)
            // 源正常结束，或被喊停。
            guard var cause = interruption else { break }
            // 接收端中途改了画面格式而内容源跟不上：重连也没有用，到此为止。
            if let failure = formatFailure {
                await source.stop()
                throw failure
            }
            // 接收端明确不接受这台手机（见 `SinkSession.terminalFailure`）：再连也是同样的结果，到此为止。
            // 接收端自己要求停下的（`ReceiverAskedToStop`）也从这里走：不是失败，可同样不重连——再去邀请等于把
            // 它刚退出的投屏又拉回来。
            if let rejection = session.terminalFailure {
                if rejection is ReceiverAskedToStop {
                    env.note("session.stopped", ["by": "receiver"])
                } else {
                    env.note("session.rejected", ["error": ErrorDigest.of(rejection)])
                }
                await source.stop()
                throw rejection
            }

            // 这条会话站稳过：此前的失败不再累计。
            if env.clock.now().nanos - sessionStart.nanos >= stableAfter.nanos { failures = 0 }
            // 重连要几秒，内容源这期间照常出帧：没有会话可送，取出来就丢，不攒着等下一条会话；
            // 同时告知源此刻无宿在收，可跳过本机解码/转码降耗。
            feed.discardUntilNextSession()
            await source.setSinkSuspended(true)

            // 重连，直到连上；连续失败超过额度则放弃。
            //
            // 这期间内容源要是自己结束了（手机断开车载界面、请不回来），不用再连了：下面每一段等待
            // （退避、等放行、等网络——最后这一段不设时限）都会被它叫醒，回到这里按「内容源结束了」收场。
            // 不这样的话要等下一条会话建好、去要第一帧时才发现；网络一直不回来，就一直停在「等网络」。
            var sourceEnded = false
            let (clock, gate, monitor, notes) = (env.clock, sinkGate, env.connectivity, env.notes)
            while true {
                if Task.isCancelled {
                    await source.stop()
                    throw CancellationError()
                }
                if feed.sourceHasEnded {
                    sourceEnded = true
                    break
                }
                if !(cause is LinkLost), !(cause is Suspended) {
                    failures += 1
                    if failures > maxReconnects, !(keepReconnecting?(cause) ?? false) {
                        await source.stop()
                        throw cause
                    }
                    onEvent?(.interrupted(cause))
                    env.note(
                        "session.interrupted",
                        ["error": ErrorDigest.of(cause), "failures": "\(failures)"])
                    let nap = Self.delay(backoff, cap: maxBackoff, failures: failures)
                    let slept = await Self.unlessSourceEnds(feed) { await Self.sleep(clock, nap) }
                    // 退避到一半被喊停、或者内容源结束了：回到上面去收场（那里先看这两样，轮不到再算一次失败）。
                    if Task.isCancelled || !slept { continue }
                }
                // 上层让接收端歇着的（也可能是退避的工夫里才叫的）：等放行。然后若热点断着，先等恢复再连。
                let resumed = await Self.unlessSourceEnds(feed) {
                    await Self.waitForResume(gate, clock: clock, onEvent: onEvent, notes: notes)
                }
                if Task.isCancelled || !resumed { continue }
                let linked = await Self.unlessSourceEnds(feed) {
                    await Self.waitForLink(monitor, clock: clock, limit: nil, onEvent: onEvent, notes: notes)
                }
                if Task.isCancelled || !linked { continue }
                // 没有上层可问：说不准它在不在原来的地址上，照旧去试。
                let resolved = await resolvePeer?(peer, vouchedWronglyAt) ?? .unconfirmed(peer)
                // 问地址的工夫里被喊停：不再报「正在连接」、不去连这一次（回到上面收场）。
                if Task.isCancelled { continue }
                let target: DiscoveredPeer
                var vouched = false
                switch resolved {
                case .connect(let confirmed) where !vouchedWronglyAt.contains(confirmed.id):
                    target = confirmed
                    vouched = true
                case .unconfirmed(let guess) where !strangersAt.contains(guess.id):
                    target = guess
                    vouchedWronglyAt = []
                case .connect:
                    // 上层还担保着那个握到过别的接收端的地址：这一轮不连，照下面一样算一次失败。
                    cause = ReceiverAddressTaken()
                    continue
                case .unconfirmed, .holdOff:
                    // 这一轮不连——上层说的，或者上层说不准、而这个地址上握到过别的接收端：不报「正在连接」、
                    // 不碰接收端。回到上面照一次失败算——退避、过了额度问上层还等不等。
                    vouchedWronglyAt = []
                    cause = ReceiverAddressTaken()
                    continue
                }
                onEvent?(.connecting(peer: target, attempt: failures))
                do {
                    // 连的工夫里内容源结束了：这次连接当场取消，不等它自己超时（实车上要白等 5–10 秒才收场）。取消掉的那一次抛了错：回到上面，那里先看「内容源
                    // 结束了」，轮不到再算一次失败。
                    session = try await Self.connectUnlessSourceEnds(sink, to: target, env: env, feed: feed)
                    let said = Self.identity(saidBy: session)
                    let conflict = await Self.receiverConflict(
                        at: target, said: said, expected: receiverSaid, ifSilent: acceptsSilentReceiver)
                    // 连的工夫里内容源结束了、或者被喊停了（接收端的 `connect` 不理会取消、照样连成了）：这条
                    // 刚建好的会话用不上，当场拆掉，回到上面去收场——不报「连上了」，免得界面闪一下「正在投屏」
                    // 再结束，也不为它去向手机要关键帧（那会让手机白白重建一次编码器）。和首连那一段一个规矩。
                    if Task.isCancelled || feed.sourceHasEnded {
                        await Self.tearDown(session)
                        continue
                    }
                    // 握上手的不是这一次投屏的那一台（原来的地址上换了一台、它没宣告）：当场拆掉——还没报
                    // 「连上了」、没给它发过画面、内容源没照它的格式动过。照连不上算一次；这个地址记下，上层
                    // 认不出要的那一台在那儿之前不再去连。
                    if let conflict {
                        await Self.tearDown(session)
                        strangersAt.insert(target.id)
                        // 回报不同才是旧宣告不可信。清单自己已改报别人，之后重新宣告原编号可以再试。
                        if vouched, said != nil { vouchedWronglyAt.insert(target.id) }
                        cause = conflict
                        continue
                    }
                    if receiverSaid == nil { receiverSaid = said }
                    strangersAt.remove(target.id)
                    vouchedWronglyAt = []
                    // 这一次投屏的接收端现在在这儿：下一回断了，拿去问上层的是这一台。一直拿开投时的那一台去问
                    // 的话，上层看不见它的那一轮退回去试的是最开始的地址——它换过地址之后早不在那儿了。没连成
                    // 的不算。
                    peer = target
                    break
                } catch is ReceiverAskedToStop {
                    // 重连的握手途中接收端要求停下：不再试，这一次投屏到此为止（见 `ReceiverAskedToStop`）。
                    env.note("session.stopped", ["by": "receiver", "during": "reconnect"])
                    await source.stop()
                    throw ReceiverAskedToStop()
                } catch {
                    // 连不上也算一次失败：退避后再试，而不是整个会话就此结束。
                    cause = error
                }
            }
            if sourceEnded {
                env.note("session.source_ended", ["during": "reconnect"])
                break
            }
            sessionStart = env.clock.now()
            // 新会话建好了：恢复内容源正常解码出帧，源从现在起交出来的帧是给它的。要在下面向源要关键帧、让源换格式之前。
            await source.setSinkSuspended(false)
            feed.nextSessionIsReady()
            if let identity = Self.identity(saidBy: session) { onReceiverIdentity?(identity) }
            if let hasMicrophone = session.receiverHasMicrophone { onReceiverMicrophone?(hasMicrophone) }
            if let address = session.receiverBluetoothAddress { onReceiverBluetoothAddress?(address) }
            onEvent?(.connected(session.negotiated))
            // 发第一帧之前定好这条会话出不出声：声音被接收端别的音源占着、或上层要求停着的时候，
            // 新会话不能去声明声音（那会把接收端正在放的东西打断）。
            await adoptForAudio(session)
            // 这条会话协商出的格式和内容源正在出的不一样（车机换了一档布局）：让源按新格式重来。
            switch await follow(session.negotiated, source: source, notes: env.notes) {
            case .reformatted:
                // 源接下来交出的第一帧就是新格式的关键帧，不用再要。在它之前到这边的画面帧——
                // 上一条会话中断前后取到手的、这一刻正往这边送的——是按旧格式出的，不发给新会话。
                feed.skipVideoUntilKeyframe()
            case .unchanged, .keptAsIs:
                // 新会话从空解码器开始：先要一个关键帧，否则车机解码器会一直
                // 丢增量帧、黑屏等到下一个自然关键帧。源若不支持则此注入被忽略。
                // 经回注队列送：排在上一条会话补的「取消」之后、新会话的输入之前。
                injector.send(.keyframeRequest)
            case .incompatible:
                await Self.tearDown(session)
                await source.stop()
                throw formatFailure ?? ProtocolError.negotiationFailed("内容源不能改画面格式")
            }
            startListeningForAudioRestart(on: env.clock)
            onEvent?(.streaming)
        }

        await source.stop()
    }

    /// 把源的帧送进一条会话，直到它中断（返回原因），或者源结束、被喊停（返回 nil）。
    /// 返回时这条会话已经拆完，它上面还按着的手指也已替它放开。
    ///
    /// - Parameters:
    ///   - videoWaitsOn: 画面帧的时间戳是这只钟上「到手那一刻」的内容源才给：量每一帧交给接收端之前等了多久
    ///     （`VideoWaitWatch`）。
    ///   - formatChanged: 会话报出一个它要的格式时调（第一个是当前的）；返回 false 表示
    ///     内容源跟不上、这条会话没法再用。
    private static func stream(
        to session: any SinkSession, generation: Int, feed: FrameFeed, input: InputRouter,
        connectivity: (any ConnectivityMonitor)?, gate: SinkGate, notes: (any DiagnosticNotes)?,
        videoWaitsOn waitClock: (any TimeSource)?,
        audioRestart: AudioRestartWatch, musicRestarted: @escaping @Sendable (TimeSpan) async -> Void,
        microphoneFor microphoneSource: (any ProjectionSource)?, microphoneBoard: MicrophoneUplinkBoard,
        microphoneRelay: MicrophoneRelayInHand,
        formatChanged: @escaping @Sendable (NegotiatedFormat) async -> Bool,
        presenceChanged: @escaping @Sendable (SinkPresence) async -> Void,
        fellBehind: (@Sendable (SinkPace) -> Void)?,
        videoBackpressure: (@Sendable (Bool) async -> Void)? = nil
    ) async -> (any Error)? {
        // 回注输入：每一条先过裁决（预览那一头正按着的时候，这条会话的触摸不转），放行的排进回注队列。
        // 还按着哪几根手指、各在哪里，裁决那里记着：会话结束时要替它们补一个「取消」（见下面）。
        let inputPump = Task {
            for await event in session.inputEvents { input.fromReceiver(event) }
        }
        // 发帧循环单独一个任务：接收端的 `send` 可能正卡在一条写不动的连接上（链路断在一帧中间、
        // 车机不收了），留在本任务里的话，要等那条连接自己判停滞才看得见下面两件事。
        let sender = Task {
            await pump(
                feed, generation: generation, into: session, connectivity: connectivity,
                videoWaitsOn: waitClock, notes: notes,
                audioRestart: audioRestart, musicRestarted: musicRestarted)
        }
        // 会话自己报告断了、链路掉线了：先记下中断（正在等下一帧的马上醒），再取消发帧任务
        // （在途的那次 `send` 随之被打断）。次序不能反：记下了，取消才不会被当成喊停。
        // （收尾时这个任务被取消，`closed()` 随之返回，也会走到这里：那时发帧任务已经结束，
        // 记下的中断只对这一条会话有效，不影响下一条。）
        let closeWatcher = Task {
            await session.closed()
            feed.interrupt(generation, .sessionClosed)
            sender.cancel()
        }
        let linkWatcher = connectivity.map { monitor in
            Task {
                // 以快照为准：一闪而过的掉线（事件到的时候已经恢复）不拆会话，连接真断了自有 `send` 报。
                for await _ in monitor.events where monitor.current() == .down {
                    notes?.note("link.lost")
                    feed.interrupt(generation, .linkLost)
                    sender.cancel()
                    return
                }
            }
        }
        // 上层让接收端先歇着：这条会话到此为止（随后在下面正常拆掉，告别趁网还在发出去）。
        let holdWatcher = Task {
            while await gate.untilClosed() {
                // 关了马上又开了（上层改了主意）：这条会话不用收场，接着等下一次。
                guard gate.isClosed else { continue }
                notes?.note("sink.suspended")
                feed.interrupt(generation, .suspended)
                sender.cancel()
                return
            }
        }
        // 接收端中途改了它要的格式：让内容源跟上。跟不上而画面又对不上了，这条会话不再往下送。
        // 每来一个通知，办的是会话**此刻**要的格式（`negotiated`，按约定新值报出来时它已经是新的），
        // 不是通知里带的那个：接连改了几次的话，源只按最后一个重来一次，中间的不必各开一次编码器。
        // 订阅时先到的那一个是当前值：从 `connect` 返回到这里订阅上之间改过的，靠它补上。
        let formatWatcher = Task {
            for await _ in session.formatChanges {
                // 这条会话在收尾了（本任务已被取消）：排着没办的通知不再拿去问源。流里已经排着的值在取消之后
                // 照样取得出来，不拦的话每一个都会再去问源一次——换不成（源被打断，答「没换成」），可是对源
                // 来说那是又一次换格式的请求。下一条会话建好之后要的格式不一样，由 `run` 那时再问。
                if Task.isCancelled { return }
                guard await formatChanged(session.negotiated) else {
                    feed.interrupt(generation, .sessionClosed)
                    sender.cancel()
                    return
                }
            }
        }
        // 接收端切到别的界面、又回来：只往上报，别的什么都不用做——会话照常活着，画面帧宿自己丢。
        let presenceWatcher = Task {
            for await presence in session.presenceChanges { await presenceChanged(presence) }
        }
        // 接收端跟不上内容源出画面的速度了：只往上报，这条会话照常送——让不让内容源少出画面是上层的事。
        // 订阅时先到的那一个是当前的；「跟得上」不报。说不清这回事的宿，这条流一个值都不出、直接结束。
        let paceWatcher = fellBehind.map { fellBehind in
            Task {
                for await pace in session.paceChanges where pace != .keepingUp {
                    // 这条会话在收尾了（本任务已被取消）：流里排着没取的不再往上报。
                    if Task.isCancelled { return }
                    fellBehind(pace)
                }
            }
        }
        let pressureWatcher = videoBackpressure.map { notify in
            Task {
                for await pressured in session.videoPressureChanges {
                    if Task.isCancelled { return }
                    await notify(pressured)
                }
            }
        }
        // 麦克风是反着走的一路：内容源说要，就在这条会话上开录、把声音转给它。跟着这条会话走——会话没了
        // 这个任务跟着取消；下一条会话可以续上健康的录音，但不是无样本结束后的新授权。
        let microphoneWatcher = microphoneSource.map { source in
            Task {
                await relayMicrophone(
                    from: session, to: source, notes: notes, board: microphoneBoard, inHand: microphoneRelay)
            }
        }
        // 喊停（本任务被取消）照样传给发帧任务。
        let interruption = await withTaskCancellationHandler {
            await sender.value
        } onCancel: {
            sender.cancel()
        }
        closeWatcher.cancel()
        linkWatcher?.cancel()
        holdWatcher.cancel()
        formatWatcher.cancel()
        presenceWatcher.cancel()
        paceWatcher?.cancel()
        pressureWatcher?.cancel()
        await pressureWatcher?.value
        if let videoBackpressure { await videoBackpressure(false) }
        microphoneWatcher?.cancel()
        inputPump.cancel()
        await tearDown(session)
        // 转麦克风的任务也等它收尾：它不再碰这条会话、也不再往内容源交声音之后，才轮到下一条会话。
        await microphoneWatcher?.value
        // 正在让内容源换格式的话等它返回（它所在的任务已被取消，源应当尽快返回）：
        // 下一条会话建好之后可能要再换一次，两次不能交错着进到源里。
        await formatWatcher.value
        // 「在不在投屏页面」的回报也等它收尾：这条会话最后一次回报落地之后，外面才把状态拨回「在显示」，
        // 不会被一条迟到的「在别的界面」盖掉。
        await presenceWatcher.value
        // 「跟不上」的回报同样等它收尾：这条会话报的都落在它自己的进度（重连、结束）之前，上层记帧率时
        // 看到的还是它出着画面的样子。
        await paceWatcher?.value
        // 会话没了（掉线、喊停、源结束），车机那头再也发不来「抬起」：还按着的手指在这里放开，
        // 否则内容源（iPhone）那头这根手指一直按着，直到下一次触摸才恢复。
        // 回注任务只管往队列里放、从不等源，所以这里等它收尾不会被拖住；
        // 「取消」排进同一条队列，自然排在它放进去的最后一条事件后面。
        // 只放开送进了内容源的那些：这条会话的触摸要是被预览挡着，内容源没见过它的按下，不替它补。
        await inputPump.value
        input.receiverSessionEnded()
        return interruption
    }

    /// 这条会话上的麦克风：内容源说要（`microphoneRequests()`），就让接收端开录，把录到的切成整 20 毫秒的块
    /// 一块一块交给内容源；内容源说不要了（或者换了采样率）就停录。所在任务被取消（这条会话没了）时只是
    /// 不再转——**不**调 `stopMicrophone()`：该不该往接收端发停录，会话的 `teardown` 自己知道。
    ///
    /// 这一层不排队、不丢：接收端的流自己只留最新的几包，内容源来不及送的自己丢最旧的。记的只有开、停、
    /// 采样率和交出去的块数，声音本身不记。
    private static func relayMicrophone(
        from session: any SinkSession, to source: any ProjectionSource, notes: (any DiagnosticNotes)?,
        board: MicrophoneUplinkBoard, inHand: MicrophoneRelayInHand
    ) async {
        // 会话一没（所在任务被取消），转声音的那个任务要当场跟着停、并且当场知道「是会话没了」：等这个任务
        // 自己醒过来再去叫它就晚了——这中间会话收尾把录音流结束掉，它会把这当成「接收端自己不录了」记一笔
        // （机器忙的时候十遍里有一遍）。
        inHand.sessionBegan()
        await withTaskCancellationHandler {
            await watchMicrophone(from: session, to: source, notes: notes, inHand: inHand, board: board)
        } onCancel: {
            inHand.sessionEnded()
        }
        // 这条会话上转麦克风的事到此为止：不管是怎么停的，板子上都是「没在送」。
        board.set(.off)
    }

    private static func watchMicrophone(
        from session: any SinkSession, to source: any ProjectionSource, notes: (any DiagnosticNotes)?,
        inHand: MicrophoneRelayInHand, board: MicrophoneUplinkBoard
    ) async {
        // 没在送的时候板子上写什么：这台接收端明说它没有麦克风的，写「它说没有」（见
        // `MicrophoneUplink.receiverHasNone`）；别的是「没在送」。一条会话里它说的不变。
        let idle: MicrophoneUplink = session.receiverHasMicrophone == false ? .receiverHasNone : .off
        board.set(idle)
        func noteStopped(_ rate: Int, chunks: Int, why: String) {
            board.set(idle)
            notes?.note(
                "session.microphone",
                ["state": "stopped", "rate": "\(rate)", "chunks": "\(chunks)", "why": why])
        }
        var recording: (rate: Int, relay: Task<Int, Never>)?
        for await request in source.microphoneRequests() {
            if Task.isCancelled { break }
            guard let reason = inHand.change(from: recording?.rate, to: request) else {
                // 上条连接已无样本结束。新连接不虚构一条录音，也不为它发停录。
                if recording == nil { board.set(.noData) }
                continue
            }
            if let current = recording {
                let chunks = await current.relay.value
                recording = nil
                // 等它收手的这一会儿里这条会话没了：停录的话不归这里说（会话收尾时自己定），照「会话没了」记。
                if Task.isCancelled {
                    noteStopped(current.rate, chunks: chunks, why: "ended")
                    break
                }
                await session.stopMicrophone()
                noteStopped(current.rate, chunks: chunks, why: reason.rawValue)
            } else if request == nil {
                board.set(idle)
            }
            if Task.isCancelled { break }
            guard let request, request.withdrawn?.isFired != true else { continue }
            let rate = request.sampleRate
            let chunkBytes = MicrophoneAudio.chunkBytes(sampleRate: rate)
            guard chunkBytes > 0, let recorded = await session.startMicrophone(sampleRate: rate) else {
                notes?.note("session.microphone", ["state": "unavailable", "rate": "\(rate)"])
                continue
            }
            // 等接收端开录的这一会儿里这条会话没了：不接着转，也不记开录——录音流由会话收尾时结束。
            if Task.isCancelled { break }
            notes?.note("session.microphone", ["state": "started", "rate": "\(rate)"])
            let receipt = board.begin(request)
            inHand.begin()
            let relay = Task { () -> Int in
                // 切块用声音下行那一路同一个切包器：整 20 毫秒一包，不够的留着等下一段接上。麦克风的块不带
                // 时间戳，喂进去的一律给 0（切包器只拿它算包的时间戳，这里用不上）。
                var packetizer = PCMPacketizer(
                    packetDuration: .milliseconds(Int64(MicrophoneAudio.chunkMilliseconds)))
                var chunks = 0
                var receivedSamples = false
                for await bytes in recorded {
                    if Task.isCancelled || receipt.withdrawn?.isFired == true { return chunks }
                    guard bytes.count >= 2 else { continue }
                    receivedSamples = true
                    board.received(PCMLoudness.of(bytes.prefix(bytes.count / 2 * 2)))
                    let piece = PCMChunk(sampleRate: rate, channels: 1, ptsNanos: 0, samples: bytes)
                    for packet in packetizer.append(piece) {
                        if Task.isCancelled || receipt.withdrawn?.isFired == true { return chunks }
                        var audio = MicrophoneAudio(sampleRate: rate, pcm: packet.payload)
                        audio.receipt = receipt
                        source.deliverMicrophoneAudio(audio)
                        receipt.report(.handedOff)
                        chunks += 1
                    }
                }
                // 没人叫停、会话也还在，流自己完了：接收端那头不再给了（车机停了录音）。会话没了时流也会完
                // （收尾把它结束掉），那不算——「会话没了」是在收尾之前就记下的，这里看得到。
                // 接收端自己说得出「是等不到声音才停的」：这一笔不看会话还在不在——读到流完了的这一下可能排在
                // 会话收尾后面，那时流完了看不出是谁结束的。
                let receiverGaveUp =
                    !receivedSamples
                    && (session as? any MicrophoneSilenceReportingSession)?
                        .lastMicrophoneEndedForLackOfAudio == true
                if inHand.finished(
                    emptyAt: receivedSamples ? nil : board.clock.now(), receiverGaveUp: receiverGaveUp)
                {
                    board.set(receivedSamples ? idle : .noData)
                    notes?.note(
                        "session.microphone", ["state": "finished", "rate": "\(rate)", "chunks": "\(chunks)"])
                }
                return chunks
            }
            inHand.hold(relay)
            recording = (rate, relay)
        }
        // 走到这里：这条会话没了（被取消），或者内容源不再报变化了（它最后说的那一句一直作数，录着的接着
        // 录到这条会话结束——会话一没，转声音的任务当场被叫停，见 `relayMicrophone`）。
        guard let current = recording else { return }
        let chunks = await current.relay.value
        noteStopped(current.rate, chunks: chunks, why: "ended")
    }

    /// 拆会话，不等网络。
    ///
    /// 一律放在一个已经取消的任务里做：收尾时发给对端的告别消息（「停止声音」之类）写得动就发出去，
    /// 写不动——连接断在半路、对端不收——不等它；传输端口保证被取消的任务里卡住的写很快放手。
    /// 喊停时本来就是这样（`run` 所在的任务已被取消）。会话自己中断时也照此办理，
    /// 「报中断、去重连」才不会被一条死连接拖到它的停滞时限。
    private static func tearDown(_ session: any SinkSession) async {
        let work = Task {
            // 新任务可能抢在下面那句 `cancel()` 之前就跑起来：先等到自己确实已被取消，再动手拆。
            // （这个信号没有人发，`wait()` 只会因为取消而返回。）
            _ = await OneShotSignal().wait()
            await session.teardown()
        }
        work.cancel()
        await work.value
    }

    /// 发帧循环：把源的帧一帧一帧送进会话，直到它中断（返回原因），或者源结束、被喊停（返回 nil）。
    ///
    /// - Parameters:
    ///   - waitClock: 给了就量画面帧交给会话之前等了多久，等过的那几段记在 `notes` 里（`VideoWaitWatch`）。
    ///   - audioRestart: 声音被接收端占着的时候，每一包声音先给它看一眼（见 `AudioRestartWatch`）。
    ///   - musicRestarted: 它认到「音乐停了一阵又开始了」时调；返回之后这一包才送进会话——恢复在前，这一包
    ///     就是恢复之后的头一包。
    private static func pump(
        _ feed: FrameFeed, generation: Int, into session: any SinkSession,
        connectivity: (any ConnectivityMonitor)?, videoWaitsOn waitClock: (any TimeSource)?,
        notes: (any DiagnosticNotes)?, audioRestart: AudioRestartWatch,
        musicRestarted: @Sendable (TimeSpan) async -> Void
    ) async -> (any Error)? {
        var waits = VideoWaitWatch()
        defer {
            if let waitClock, let note = waits.ended(now: waitClock.now().nanos) { notes?.record(note) }
        }
        do {
            while true {
                switch await feed.next(generation: generation) {
                case .frame(let frame):
                    // 内容源换了格式之后、新格式的关键帧之前的画面帧：旧格式的，不要。
                    guard feed.admits(frame) else { continue }
                    // 热点掉线：立刻停止往死链路送，转去等恢复（不计重连额度、不退避）。
                    if connectivity?.current() == .down { throw LinkLost() }
                    if case .audio(let audio) = frame, let quiet = audioRestart.musicRestarts(with: audio) {
                        await musicRestarted(quiet)
                    }
                    if let waitClock, case .video(let video) = frame,
                        let note = waits.taking(
                            stamped: video.ptsNanos, bytes: video.annexB.count, now: waitClock.now().nanos)
                    {
                        notes?.record(note)
                    }
                    try await session.send(frame)
                case .interrupted(.sessionClosed):
                    throw TransportError.closed
                case .interrupted(.linkLost):
                    throw LinkLost()
                case .interrupted(.suspended):
                    throw Suspended()
                case .finished:
                    return nil
                }
            }
        } catch {
            // 在途的 `send` 是被「这条会话该中断了」打断的：报中断的原因，不报「send 被取消」。
            // 链路掉线不算失败（不计重连额度），所以它盖过同一时刻 `send` 抛出的任何错。
            switch feed.interruption(of: generation) {
            case .linkLost?: return LinkLost()
            case .suspended?: return Suspended()
            case .sessionClosed? where error is CancellationError: return TransportError.closed
            default: return error
            }
        }
    }

    /// 第 `failures` 次连续失败后的等待：不设上限时恒为 `base`；设了则逐次翻倍、以上限封顶。
    static func delay(_ base: TimeSpan, cap: TimeSpan?, failures: Int) -> TimeSpan {
        guard let cap else { return base }
        let doublings = min(max(0, failures - 1), 30)
        let (scaled, overflow) = base.nanos.multipliedReportingOverflow(by: Int64(1) << Int64(doublings))
        return TimeSpan(nanos: overflow ? cap.nanos : min(scaled, cap.nanos))
    }

    /// 等链路恢复：无监听器或当前已连通则立即返回；否则订阅连通性事件直到 `.up`。
    /// 所在任务被取消、或监听器停了（事件流结束）也返回。
    ///
    /// 订阅一开始会先收到当前状态，所以「看快照」与「开始订阅」之间链路恢复了也不会漏掉。
    ///
    /// 记 `link.restored` 的只有真等到了、而且所在任务没被取消的。被取消了的（这一次投屏到此为止了）哪怕网络
    /// 正好这时回来也不记：取消和「回来了」前后脚到的时候，等的那一下两样都可能先看到——刚转来等、还没
    /// 真正等上就被取消的，订阅一开头收到的「当前状态」已经是通（流里排着的在取消之后照样给）。读记录的人
    /// 和工具把「收场之后的 `link.restored`」当成「取消晚了、这一次投屏还在往下走」的记号，
    /// 不该有的时候不能有。
    ///
    /// - Parameter limit: 最多等多久；nil 是一直等。
    /// - Returns: 只有「到了时限链路还没来」是 false；别的（本来就通着、等来了、被取消、监听器停了）都是 true。
    @discardableResult
    private static func waitForLink(
        _ monitor: (any ConnectivityMonitor)?, clock: any TimeSource, limit: TimeSpan?,
        onEvent: (@Sendable (SessionEvent) -> Void)?, notes: (any DiagnosticNotes)?
    ) async -> Bool {
        guard let monitor, monitor.current() == .down else { return true }
        // 先记、后报：看到「在等网络」的人（界面、用例、读记录时拿状态对记录的）去找这一笔，它已经在了。
        notes?.note("link.waiting")
        onEvent?(.waitingForLink)
        let untilUp: @Sendable () async -> Bool = {
            for await connectivity in monitor.events where connectivity == .up { return true }
            return false
        }
        guard let limit else {
            if await untilUp(), !Task.isCancelled { notes?.note("link.restored") }
            return true
        }
        let began = clock.now()
        do {
            if try await clock.withDeadline(limit, "等网络", untilUp), !Task.isCancelled {
                notes?.note("link.restored")
            }
            return true
        } catch {
            // 所在任务被取消不走这里（那不算到点）：走到这里就是时限到了。
            notes?.note("link.wait.timeout", ["afterMs": "\((clock.now().nanos - began.nanos) / 1_000_000)"])
            return false
        }
    }

    /// 等一件事；内容源的流先结束了就不等了（那件事随之被取消，等它收场再返回）。
    /// - Returns: false 是内容源结束了；true 是那件事自己等完了（所在任务被取消也算，由调用方自己看）。
    private static func unlessSourceEnds(
        _ feed: FrameFeed, _ wait: @escaping @Sendable () async -> Void
    ) async -> Bool {
        if feed.sourceHasEnded { return false }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await wait() }
            group.addTask { await feed.untilSourceEnds() }
            await group.next()
            group.cancelAll()
        }
        return !feed.sourceHasEnded
    }

    /// 用注入的时间源「睡眠」；虚拟时钟下需 `advance` 才会唤醒，便于确定性测试。
    /// 任务被取消时立刻醒来（并撤掉定时器），让「重连退避中途喊停」能马上生效。
    private static func sleep(_ clock: any TimeSource, _ duration: TimeSpan) async {
        let nap = Nap()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                nap.begin(continuation, timer: clock.schedule(after: duration) { nap.wake() })
            }
        } onCancel: {
            nap.wake()
        }
    }

    /// 一次可提前唤醒的睡眠：定时器到期与任务取消谁先到谁唤醒，只唤醒一次。
    private final class Nap: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var timer: (any CancelToken)?
        private var woken = false

        func begin(_ continuation: CheckedContinuation<Void, Never>, timer: any CancelToken) {
            let alreadyWoken = lock.withLock {
                if woken { return true }
                self.continuation = continuation
                self.timer = timer
                return false
            }
            if alreadyWoken {
                timer.cancel()
                continuation.resume()
            }
        }

        func wake() {
            let (pending, timer): (CheckedContinuation<Void, Never>?, (any CancelToken)?) = lock.withLock {
                woken = true
                defer {
                    continuation = nil
                    self.timer = nil
                }
                return (continuation, self.timer)
            }
            timer?.cancel()
            pending?.resume()
        }
    }
}

/// 回注队列：编排器要送进内容源的输入事件全部排在这里，由一个任务按序送。
///
/// 这样做有两个目的。一是次序：上一条会话补的「取消」、重连后要的关键帧、下一条会话的新触摸，
/// 谁先排进来谁先到，不会因为各走各的任务而颠倒。二是不被拖住：内容源的回注接口要是迟迟不返回，
/// 卡住的只有这一个任务，编排器拆会话、重连、退出都不等它。
///
/// 内容源收得慢、卡住的时候，排着的移动按手指并（`InputBacklog`）：抬起、取消不排在几百条过期的移动后面。
/// 收得上的时候队列是空的，一条都不并。
final class InputInjector: Sendable {
    /// 排着的事件，连同「还收不收新的」，一把锁管着：放的人和送的任务两头用。
    private final class Waiting: @unchecked Sendable {
        private let lock = NSLock()
        private var backlog = InputBacklog()
        private var closed = false

        /// 排进去；已经不收了返回 false。
        func add(_ event: InputEvent) -> Bool {
            lock.withLock {
                guard !closed else { return false }
                backlog.add(event)
                return true
            }
        }

        func next(localVideoTime: Bool) -> InputEvent? {
            let event = lock.withLock { backlog.next() }
            guard case .touch(var touch)? = event, touch.timing != nil else { return event }
            touch.timing?.leavingInputQueue(localVideoTime: localVideoTime)
            return .touch(touch)
        }
        func close() { lock.withLock { closed = true } }
        func pictureIs(_ size: (width: Int, height: Int)?) { lock.withLock { backlog.picture = size } }
    }

    private let waiting = Waiting()
    private let wake: AsyncStream<Void>.Continuation

    init(_ source: any ProjectionSource) {
        // 只要「有东西可送」这一个信号，多次唤醒并成一次。
        let (wakeups, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        let waiting = self.waiting
        let localVideoTime = source.capabilities.videoStampedOnArrival
        Task {
            for await _ in wakeups {
                while let event = waiting.next(localVideoTime: localVideoTime) { await source.inject(event) }
            }
            // 收尾和最后一次放进来撞在一起也不落下。
            while let event = waiting.next(localVideoTime: localVideoTime) { await source.inject(event) }
        }
    }

    /// 排进队列就返回。
    func send(_ event: InputEvent) {
        guard waiting.add(event) else { return }
        wake.yield(())
    }

    /// 不再接新的。已经排着的照常送完，不等它。
    func finish() {
        waiting.close()
        wake.finish()
    }

    /// 内容源此刻照多大的画面出：排着的移动「离没离开过原地」照它的像素量（`InputBacklog.picture`）。
    func pictureIs(_ size: (width: Int, height: Int)?) {
        waiting.pictureIs(size)
    }
}

/// 同一次投屏上正在转麦克风声音的任务和重试条件。旧连接的看守、转发都已退出才会接新连接。
///
/// 叫它停的有两种：内容源说不要了（看守任务来叫，`change`）；这条会话没了（`sessionEnded()`——在看守任务被
/// 取消的那一下、由取消它的人当场叫，比会话收尾早）。转声音的任务据此分得清：录音流完了，是被叫停的、
/// 是会话收尾把它结束的，还是接收端自己不录了。
private final class MicrophoneRelayInHand: @unchecked Sendable {
    private let lock = NSLock()
    private var relay: Task<Int, Never>?
    private var toldToStop = false
    private var sessionGone = false
    private var emptyEnd: Instant?
    private var demand: MicrophoneRequest.Demand?
    private var consumedRenewal = 0

    func sessionBegan() {
        lock.withLock {
            relay = nil
            toldToStop = false
            sessionGone = false
        }
    }

    /// 流自己结束才记。给过采样但还凑不够 20 ms 的，也不算无数据。
    ///
    /// - Parameter receiverGaveUp: 接收端自己说这一次是等不到声音才停的。这样的「无样本结束」会话没了也记下：
    ///   读流的任务可能排在会话收尾后面才读到流完了，不记的话下一条会话把它当成健康的录音、自己再开一次。
    /// - Returns: 会话还在、是流自己完的（调用方据此改给人看的状态、记一笔）。
    func finished(emptyAt: Instant?, receiverGaveUp: Bool = false) -> Bool {
        lock.withLock {
            guard !toldToStop else { return false }
            guard !sessionGone else {
                if receiverGaveUp, let emptyAt { emptyEnd = emptyAt }
                return false
            }
            emptyEnd = emptyAt
            return true
        }
    }

    /// 新的一次录音要开始了：还没有人叫它停。在起转声音的任务之前调。
    func begin() {
        lock.withLock {
            relay = nil
            toldToStop = false
            emptyEnd = nil
        }
    }

    /// 记下这一次转声音的任务；会话已经没了的话当场叫停它。
    func hold(_ task: Task<Int, Never>) {
        let late = lock.withLock { () -> Bool in
            relay = task
            return sessionGone
        }
        if late { task.cancel() }
    }

    enum StopReason: String { case released, renewed }

    /// 判断与标记停止在同一把锁里完成。仍在录时沿用同速率、换速率就重建；
    /// 上一次无样本结束后，单纯换格式也不是新的要求。明确撤回（nil）始终放行。
    func change(from currentRate: Int?, to request: MicrophoneRequest?) -> StopReason? {
        let action = lock.withLock { () -> (Task<Int, Never>?, StopReason)? in
            guard !sessionGone else { return nil }
            if request == nil || demand !== request?.demand {
                demand = request?.demand
                emptyEnd = nil
                consumedRenewal = 0
            }
            var reason = StopReason.released
            if let request {
                // 即使当时还在健康录音也只消费一次。重订阅的同一条要求不能重用这个动作。
                var invokedAt: Instant?
                if let renewal = request.renewal, renewal.id > consumedRenewal {
                    consumedRenewal = renewal.id
                    invokedAt = renewal.invokedAt
                }
                if let emptyEnd {
                    guard let invokedAt, invokedAt >= emptyEnd else { return nil }
                    reason = .renewed
                } else if request.sampleRate == currentRate {
                    return nil
                }
            }
            toldToStop = true
            return (relay, reason)
        }
        action?.0?.cancel()
        return action?.1
    }

    /// 这条会话没了：记下来，正在转的那个任务当场叫停。
    func sessionEnded() {
        let task = lock.withLock { () -> Task<Int, Never>? in
            sessionGone = true
            return relay
        }
        task?.cancel()
    }
}

/// 把「源来了一帧」和「当前这条会话该中断了」合在一起等，哪个先到给哪个。
///
/// 帧仍然是**要一帧才向源取一帧**（源自己的背压策略原样生效）。取帧取到一半会话中断了，
/// 这次取帧不取消——取消会把源的流整个结束掉，而源的流要跨重连续用——取到的那一帧留给下一条会话。
///
/// 这里的锁会在取消回调里被拿，所以持锁期间不叫醒续体、不取消任务，都留到放开锁之后。
final class FrameFeed: @unchecked Sendable {
    enum Interruption: Sendable, Equatable {
        /// 会话报告自己断了。
        case sessionClosed
        /// 链路掉线了。
        case linkLost
        /// 上层让接收端先歇着。
        case suspended
    }

    enum Step: Sendable {
        case frame(MediaFrame)
        case interrupted(Interruption)
        /// 源结束了，或者等待的任务被取消了。
        case finished
    }

    private typealias Waiter = CheckedContinuation<Step, Never>

    private let lock = NSLock()
    /// 只在取帧任务里用；任一时刻至多一个取帧任务在跑。
    private var iterator: AsyncStream<MediaFrame>.AsyncIterator
    private var pulling = false
    private var pull: Task<Void, Never>?
    /// 取到手、还没被领走的那一帧。
    private var ready: MediaFrame?
    private var waiter: (generation: Int, continuation: Waiter)?
    /// 最近一次中断：是第几条会话的、什么原因。同一条会话只记第一个原因。
    private var interruption: (generation: Int, reason: Interruption)?
    private var cancelled = false
    /// 内容源换了格式之后、新格式的关键帧还没到。
    private var skippingUntilKeyframe = false
    /// 两条会话之间：源交出来的画面和声音取出来就丢（见 `discardUntilNextSession()`）。
    private var discarding = false
    /// 这一回丢着的时候丢过画面帧：下一条会话得从关键帧接上。
    private var discardedVideo = false
    /// 丢着的时候来的元数据，每一种留最新的一份，下一条会话先领走它们。
    private var shelved: [StreamMeta] = []
    /// 内容源的流自己结束了（不是这边喊停）。两条会话之间取到的结束也算——那时没有人在等帧，靠它知道。
    private var sourceEnded = false
    private let sourceEnd = OneShotSignal()

    init(_ frames: AsyncStream<MediaFrame>) {
        iterator = frames.makeAsyncIterator()
    }

    /// 等第 `generation` 条会话的下一步。
    func next(generation: Int) async -> Step {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Waiter) in
                let immediate = lock.withLock { () -> Step? in
                    if cancelled { return .finished }
                    if let noted = interruption, noted.generation >= generation {
                        return .interrupted(noted.reason)
                    }
                    if !shelved.isEmpty { return .frame(.meta(shelved.removeFirst())) }
                    if let frame = ready {
                        ready = nil
                        return .frame(frame)
                    }
                    waiter = (generation, continuation)
                    if !pulling { beginPull() }
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            // 等待的任务被取消，有两种来历：
            // - 这条会话该中断了。编排器先记下中断、再取消发帧任务（为的是打断在途的 `send`）；
            //   等待已经被记下的中断叫醒了，这里什么都不做——源的流还要留给下一条会话。
            // - 喊停。等待立刻结束；在途的取帧也取消（源的流随之结束，反正不再用了）。
            if interruption(of: generation) == nil { close() }
        }
    }

    /// 内容源的流已经自己结束了。
    var sourceHasEnded: Bool { lock.withLock { sourceEnded } }

    /// 手里是不是留着一帧（取到了、还没人领走）。测试据此等「在途的那次取帧已经落到这里」——只看源把帧
    /// 交出去了不够，那时这里可能还没来得及收下。
    var holdsAFrame: Bool { lock.withLock { ready != nil } }

    /// 等到内容源的流自己结束；所在任务被取消也返回。
    func untilSourceEnds() async {
        _ = await sourceEnd.wait()
    }

    /// 第 `generation` 条会话有没有被记下中断、是什么原因。
    func interruption(of generation: Int) -> Interruption? {
        lock.withLock {
            guard let noted = interruption, noted.generation >= generation else { return nil }
            return noted.reason
        }
    }

    /// 不再取帧了：在途的那次取帧取消掉（源的流随之得知消费方走了），之后再来要的一律是结束。
    func close() {
        let (waiting, task) = lock.withLock { () -> (Waiter?, Task<Void, Never>?) in
            cancelled = true
            defer { waiter = nil }
            return (waiter?.continuation, pull)
        }
        task?.cancel()
        waiting?.resume(returning: .finished)
    }

    /// 这条会话没了、下一条还没建好（两条会话之间调，这时没有人在等帧）：从现在起，源交出来的画面和声音
    /// 取出来就丢，直到 `nextSessionIsReady()`。
    ///
    /// 内容源不会因为接收端掉线就停下来（车载界面照样在出画面、出声音）。不取的话，这几秒的帧都攒在源的流里，
    /// 下一条会话接上的那一刻一口气灌过去：画面是几秒前的；声音发出去多少，接收端此后的声音就比画面慢多少
    /// （真手机上见过：断 10 秒，接上时多发了 2.7 秒的旧声音）。攒着也占内存——重连的额度有二十几秒。
    ///
    /// 取到手还没领走的那一帧同样不留。元数据（正在放什么、导航指示）不是「过时就没用」的东西：每一种留
    /// 最新的一份，下一条会话先领。
    ///
    /// 保证的是「不攒」，不是「新会话建好之前出的一帧都过不去」：帧是来一帧取一帧丢一帧，`nextSessionIsReady()`
    /// 的那一刻源刚交出来、这里还没来得及取的那几帧，和之后出的分不开，会照常送。内容源按实时出帧，这几帧
    /// 顶多是几毫秒前的。画面另有一道：丢过画面帧的话，下一个关键帧之前的都不发。
    func discardUntilNextSession() {
        lock.withLock {
            guard !cancelled else { return }
            discarding = true
            if let frame = ready {
                ready = nil
                set(aside: frame)
            }
            if !pulling { beginPull() }
        }
    }

    /// 下一条会话建好了：不再丢。丢过画面帧的话，从现在起到下一个关键帧之前的画面帧也不要——少了中间的，
    /// 后面的增量帧解不出来。
    ///
    /// **要在向源要关键帧、让源换格式之前调**：那之后源交出来的关键帧正是新会话要的，不能被当成断着时的
    /// 东西丢掉。
    func nextSessionIsReady() {
        lock.withLock {
            discarding = false
            if discardedVideo { skippingUntilKeyframe = true }
            discardedVideo = false
        }
    }

    /// 丢着的时候取到的一帧：画面和声音丢掉，元数据每一种留最新的一份。须持锁调用。
    private func set(aside frame: MediaFrame) {
        switch frame {
        case .video: discardedVideo = true
        case .audio: break
        case .meta(let meta):
            shelved.removeAll { Self.sameSort($0.kind, meta.kind) }
            shelved.append(meta)
        }
    }

    private static func sameSort(_ a: StreamMeta.Kind, _ b: StreamMeta.Kind) -> Bool {
        switch (a, b) {
        case (.formatChanged, .formatChanged), (.orientation, .orientation), (.nowPlaying, .nowPlaying),
            (.navigation, .navigation), (.teardown, .teardown):
            return true
        default: return false
        }
    }

    /// 内容源刚换了格式（两条会话之间调，这时没有人在取帧）：从现在起到下一个关键帧之前的画面帧不要。
    ///
    /// 不是简单地把取在手里的那一帧扔掉：那一帧可能正是源换完格式出的新关键帧（源可以在 `reformat`
    /// 返回之前就把它交出来），也可能旧格式的那一帧这一刻还在送来的路上、晚一步才到。认关键帧两种都对。
    /// 认不出来的只有一种：取在手里的恰好是旧格式的关键帧。那一帧会放过去，由宿按它自己的办法拦。
    func skipVideoUntilKeyframe() {
        lock.withLock { skippingUntilKeyframe = true }
    }

    /// 这一帧发不发。`skipVideoUntilKeyframe()` 之后、关键帧之前的画面帧不发；声音和元数据不受影响。
    func admits(_ frame: MediaFrame) -> Bool {
        lock.withLock {
            guard skippingUntilKeyframe, case .video(let video) = frame else { return true }
            guard video.keyframe else { return false }
            skippingUntilKeyframe = false
            return true
        }
    }

    /// 第 `generation` 条会话该中断了：正在等下一帧的（如果等的是这一条会话）马上醒。
    func interrupt(_ generation: Int, _ reason: Interruption) {
        let waiting = lock.withLock { () -> Waiter? in
            if let noted = interruption, noted.generation >= generation { return nil }
            interruption = (generation, reason)
            guard let waiting = waiter, waiting.generation <= generation else { return nil }
            waiter = nil
            return waiting.continuation
        }
        waiting?.resume(returning: .interrupted(reason))
    }

    /// 起一个取帧任务并记下它（喊停要能取消在途的取帧）。须持锁调用，而且此刻没有取帧任务在跑、
    /// 也还没喊停——任务一起来就要拿这把锁，它等到这里放开才往下走，所以除名一定在记下之后。
    private func beginPull() {
        pulling = true
        pull = Task { await self.pullOne() }
    }

    /// 向源取一帧，交给正在等的人，没人等就留着。两条会话之间（`discardUntilNextSession()` 之后）取到的不留，
    /// 接着取下一帧，直到 `nextSessionIsReady()`、源结束或者喊停。
    private func pullOne() async {
        var local = lock.withLock { iterator }
        while true {
            let frame = await local.next()
            let (waiting, step, again, ended) = lock.withLock { () -> (Waiter?, Step, Bool, Bool) in
                iterator = local
                if discarding, !cancelled, let frame {
                    set(aside: frame)
                    return (nil, .finished, true, false)
                }
                pulling = false
                pull = nil
                // 没取到帧而这边又没喊停：是源的流自己结束了。（喊停时在途的取帧被取消，同样取不到帧。）
                let ended = frame == nil && !cancelled && !sourceEnded
                if ended { sourceEnded = true }
                guard let waiting = waiter else {
                    ready = frame
                    return (nil, .finished, false, ended)
                }
                waiter = nil
                return (waiting.continuation, frame.map(Step.frame) ?? .finished, false, ended)
            }
            if ended { sourceEnd.fire() }
            guard again else {
                waiting?.resume(returning: step)
                return
            }
        }
    }
}

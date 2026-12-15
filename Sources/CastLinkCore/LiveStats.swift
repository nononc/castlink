import CastLinkPorts
import Foundation

/// 一条会话此刻还没发出去的有多少。接收端哪一种说得准就给哪一种。
public enum SinkBacklog: Sendable, Equatable {
    /// 排在最前面的那一幅已经等了多久。
    case milliseconds(Int)
    /// 排着没写出去的字节数。
    case bytes(Int)
}

/// 给人看的实时状态里，接收端这一头的数：送出去多少幅画面、自己丢了多少、
/// 整队清过几次、此刻积着多少。
///
/// 只给人看：编排器、控制器不拿它做任何判断（要不要让内容源少出画面看的是 `SinkPace`）。这里没有「丢包」
/// ——连接是 TCP，网络上丢了系统自己重发，接收端这一头看不见；`videoFramesDropped` 是**我们自己**决定不送的
/// （排着的整队清掉、跳到下一个关键帧、观众跟不上被丢）。
public struct SinkLiveStats: Sendable, Equatable {
    /// 这条会话到现在送出去的画面幅数。
    public var videoFramesSent: Int
    /// 这条会话到现在我们自己丢掉、没有送的画面幅数。
    public var videoFramesDropped: Int
    /// 这条会话到现在把排着的整队清掉过几次。
    public var queueClears: Int
    /// 此刻还没发出去的；说不准为 nil（不要拿 0 充）。
    public var backlog: SinkBacklog?
    /// 积到这么多，这一头就把排着的清掉（和 `backlog` 同一种单位）：亿连是队头那一幅等满的时限，车机浏览器是没发
    /// 出去的字节到的那条线。没有这样一条线的接收端为 nil。只给人看——界面拿它说「积压偏高」，这样那句话的根据是
    /// 接收端自己的门槛，不是界面里另编的一个数。
    public var backlogClearsAt: SinkBacklog?
    /// 此刻有几位在看（车机浏览器的接收页）；没有这回事的接收端为 nil。
    public var viewers: Int?
    /// 累计接入过几位。和当前人数一起比较，能看出两次采样之间有人离开又有人加入。非浏览器为 0。
    public var viewerArrivals: Int

    public init(
        videoFramesSent: Int = 0, videoFramesDropped: Int = 0, queueClears: Int = 0,
        backlog: SinkBacklog? = nil, backlogClearsAt: SinkBacklog? = nil,
        viewers: Int? = nil, viewerArrivals: Int = 0
    ) {
        self.videoFramesSent = videoFramesSent
        self.videoFramesDropped = videoFramesDropped
        self.queueClears = queueClears
        self.backlog = backlog
        self.backlogClearsAt = backlogClearsAt
        self.viewers = viewers
        self.viewerArrivals = viewerArrivals
    }

    /// 把前面几条会话的累计和这一条的合起来；积压和在线人数是「此刻」的，只认这一条的。
    func adding(current: SinkLiveStats) -> SinkLiveStats {
        SinkLiveStats(
            videoFramesSent: videoFramesSent + current.videoFramesSent,
            videoFramesDropped: videoFramesDropped + current.videoFramesDropped,
            queueClears: queueClears + current.queueClears, backlog: current.backlog,
            backlogClearsAt: current.backlogClearsAt, viewers: current.viewers,
            viewerArrivals: viewerArrivals + current.viewerArrivals
        )
    }

    /// 这条会话结束了，留下它的累计：积压和观众数随它没了。
    var settled: SinkLiveStats {
        SinkLiveStats(
            videoFramesSent: videoFramesSent, videoFramesDropped: videoFramesDropped,
            queueClears: queueClears,
            viewerArrivals: viewerArrivals
        )
    }
}

/// 上行能观察到哪一步。「已写出」也仅指本地写成功，不能推断手机已收到或语音已识别。
public enum MicrophoneDelivery: Sendable, Equatable {
    case received
    case handedOff
    case buffered
    case written
    case failed
}

/// 接收端那头的麦克风此刻有没有在往内容源送（车载界面里用语音助手、打电话时才会开）。
public enum MicrophoneUplink: Sendable, Equatable {
    case off
    /// 已请求，最近一秒还没有完整样本。
    case on(sampleRate: Int)
    /// 本次要求尚未撤回，但录音流已经无样本结束。
    case noData
    case receiving(sampleRate: Int, level: PCMLoudness, delivery: MicrophoneDelivery)
    /// 没在送，而且这台接收端明说它没有麦克风（亿连车机握手里报的 `supportMic` 是假，
    /// `SinkSession.receiverHasMicrophone == false`）：内容源要也不请它录。界面据此说一句「车机报没有麦克风」，
    /// 不写成「麦克风关闭」——那像是随时能开。
    case receiverHasNone
}

/// 每次录音单独计量。接收、交出与异步出口的回报各有时刻；只在读数时看最近一秒，不留声音。
final class MicrophoneUplinkBoard: @unchecked Sendable {
    private struct Recording {
        let id: Int
        let rate: Int
        var levels = PCMActivity()
        var handedOff: Instant?
        var outcome: (at: Instant, result: MicrophoneDelivery)?

        func reading(at now: Instant) -> MicrophoneUplink {
            guard let level = levels.peak(at: now) else { return .on(sampleRate: rate) }
            let delivery: MicrophoneDelivery
            if let outcome, now < outcome.at.adding(PCMActivity.window) {
                delivery = outcome.result
            } else if let handedOff, now < handedOff.adding(PCMActivity.window) {
                delivery = .handedOff
            } else {
                delivery = .received
            }
            return .receiving(sampleRate: rate, level: level, delivery: delivery)
        }
    }

    let clock: any TimeSource
    private let lock = NSLock()
    private var state = MicrophoneUplink.off
    private var recording: Recording?
    private var nextID = 0

    init(clock: any TimeSource) { self.clock = clock }

    var current: MicrophoneUplink {
        let now = clock.now()
        return lock.withLock { recording?.reading(at: now) ?? state }
    }

    func set(_ next: MicrophoneUplink) {
        lock.withLock {
            recording = nil
            state = next
        }
    }

    func begin(_ request: MicrophoneRequest) -> MicrophoneReceipt {
        let id = lock.withLock {
            nextID += 1
            recording = Recording(id: nextID, rate: request.sampleRate)
            return nextID
        }
        return MicrophoneReceipt(withdrawn: request.withdrawn) { [weak self] result in
            self?.report(result, for: id)
        }
    }

    func received(_ level: PCMLoudness) {
        let now = clock.now()
        lock.withLock { recording?.levels.record(level, at: now) }
    }

    private func report(_ result: MicrophoneDelivery, for id: Int) {
        let now = clock.now()
        lock.withLock {
            guard recording?.id == id else { return }
            if result == .handedOff {
                recording?.handedOff = now
            } else {
                recording?.outcome = (now, result)
            }
        }
    }
}

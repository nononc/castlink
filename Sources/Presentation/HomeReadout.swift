import CastLinkAppCore
import Foundation

/// 首页的三列读数。每次开始订阅都重新取基准；实际成功发送的帧数与内容源交来的帧数分别计量。
///
/// 平常是「源帧率 / 发送帧率 / 发送积压」。**正在丢帧、或者积压高的时候**换成「已发送 / 丢帧 / 发送积压」两个
/// 累计数：出了事要看的是丢了多少。丢过之后 `dropsLingerFor` 没有再丢、积压也不高，回到帧率——人要看得出
/// 现在不卡了；累计丢了多少在详情那几行里一直有（`liveStatsLines`）。
///
/// 「发送帧率」是每位观众平均收到的：车机浏览器有几位同时看的时候，写给所有人的总数除以人数，和旁边的源帧率
/// 比得上（两位各收 30 帧显示 30，不是 60）。两次采样之间人数有变，等下一段再报。说不出几位的接收端
/// （车机只有一位）照总数。说得出源帧率的时候不显示得比它高（补给晚来的观众的、卡过之后一起发出去的那一截不算）。
public struct HomeReadout: Sendable, Equatable {
    public struct Metric: Equatable, Sendable {
        public let label: String
        public let value: String
        public let unit: String
        public let warning: Bool

        init(_ label: String, _ number: Int?, _ unit: String, warning: Bool = false) {
            self.label = label
            value = number.map(CastPresentation.grouped) ?? CastPresentation.missingValue
            self.unit = number == nil ? "" : unit
            self.warning = warning
        }
    }

    public struct Display: Equatable, Sendable {
        public let metrics: [Metric]
        public let audio: String
        public let flowing: Bool
        public let viewers: String?
    }

    /// 丢帧之后这么久没有再丢，首页回到两格帧率。读数一秒一份，十秒是「看了一会儿确实不丢了」的量。
    public static let dropsLingerFor: TimeInterval = 10

    public private(set) var stats: LiveStats?
    private var at: TimeInterval?
    /// 写给接收端的画面每秒几幅（所有观众加在一起）。
    fileprivate var sendingRate: Int?
    /// 这一次订阅、这一遍投屏里，最近一次眼看着「丢帧」那个数往上走的时刻；没见过为 nil。头一份读数里已经带着
    /// 的丢帧数不算——说不出是刚丢的还是半小时前丢的。
    private var droppedAt: TimeInterval?

    /// 刚丢过帧：从最近一次眼看着丢帧起还没过 `dropsLingerFor`。
    fileprivate var droppedLately: Bool {
        guard let droppedAt, let at else { return false }
        return at - droppedAt <= Self.dropsLingerFor
    }

    public init() {}

    /// 生产端读数自带时间。没有采样钟的旧样本或独立演示可显式提供采样时间。
    public mutating func receive(_ next: LiveStats, at uptime: TimeInterval? = nil) {
        if let before = stats?.castNumber, let after = next.castNumber, after < before { return }
        let sameCast = stats?.castNumber == next.castNumber
        if sameCast, let last = stats?.sampledAt, let now = next.sampledAt, now <= last { return }
        let time = next.sampledAt.map { Double($0.nanos) / 1_000_000_000 } ?? uptime
        sendingRate = nil
        // 换了一遍投屏、换了钟：上一遍丢没丢过不算数。
        let comparable = sameCast && (stats?.sampledAt == nil) == (next.sampledAt == nil)
        if !comparable { droppedAt = nil }
        if comparable, let previous = stats?.transport, let current = next.transport, let at, let time,
            time > at
        {
            // 在线人数一样也可能中途换了人。累计接入数也没变，整段才是同一批观众。
            if stats?.viewers == next.viewers, previous.viewerArrivals == current.viewerArrivals,
                previous.framesSent >= 0, current.framesSent >= previous.framesSent
            {
                let elapsed = time - at
                let fps = Double(current.framesSent - previous.framesSent) / elapsed
                if elapsed.isFinite { sendingRate = Int(exactly: fps.rounded()) }
            }
            if current.framesDropped > previous.framesDropped { droppedAt = time }
        }
        stats = next
        at = time
    }
}

extension CastPresentation {
    /// 不沿用中断前的缓存。恢复传输后重新订阅，发送速率仍要等两份新样本。
    public var recoveringReadout: HomeReadout.Display {
        HomeReadout.Display(
            metrics: homeReadout(HomeReadout()).metrics, audio: copy.waitingForRecovery,
            flowing: false, viewers: nil)
    }

    public func homeReadout(_ readout: HomeReadout) -> HomeReadout.Display {
        let stats = readout.stats
        let transport = stats?.transport
        let high = transport.map(Self.backlogIsHigh) ?? false
        var metrics: [HomeReadout.Metric]
        if let transport, high || readout.droppedLately {
            metrics = [
                .init(copy.framesWritten, transport.framesSent, copy.framesUnit),
                .init(
                    copy.droppedFrames, transport.framesDropped, copy.framesUnit,
                    warning: transport.framesDropped > 0),
            ]
        } else {
            let source = stats.flatMap { sample -> Int? in
                guard sample.video.width != nil, sample.video.framesPerSecond >= 0 else { return nil }
                return Int(exactly: sample.video.framesPerSecond.rounded())
            }
            // 几位观众同时看：每位平均收到的（见类型说明）。不显示得比源帧率还高：高出来的那一截是补给它的——
            // 晚来的观众从留着的那一段接上（一口气一百来帧）、卡了一下之后排着的一起发出去——不是发得比源快。
            let viewers = max(stats?.viewers ?? 1, 1)
            var sending = readout.sendingRate.map { Int((Double($0) / Double(viewers)).rounded()) }
            if let source, let rate = sending, rate > source { sending = source }
            metrics = [
                .init(copy.sourceRate, source, copy.rateUnit),
                .init(copy.sendingRate, sending, copy.rateUnit),
            ]
        }
        switch transport?.backlog {
        case .bytes(let bytes):
            metrics.append(.init(copy.sendBacklog, Int(ceil(Double(bytes) / 1024)), "KB", warning: high))
        case .milliseconds(let ms):
            metrics.append(.init(copy.sendBacklog, ms, copy.millisecondsUnit, warning: high))
        case nil:
            metrics.append(.init(copy.sendBacklog, nil, ""))
        }

        let flowing = stats?.audio.state == .playing && stats?.audio.lanes.contains(where: \.flowing) == true
        let sound: String
        if let audio = stats?.audio, flowing, audio.lanes.count == 1, audio.microphone == nil {
            sound = copy.alongside(
                copy.audioTransmitting, copy.kilohertz(Self.kilohertz(audio.lanes[0].sampleRate)))
        } else if let audio = stats?.audio {
            sound = audioLine(audio).map(\.text).joined(separator: LiveStatsLines.partSeparator)
        } else {
            sound = Self.missingValue
        }
        return HomeReadout.Display(
            metrics: metrics, audio: sound, flowing: flowing, viewers: stats?.viewers.map(copy.liveViewers))
    }
}

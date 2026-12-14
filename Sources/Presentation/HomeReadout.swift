import CastLinkAppCore
import Foundation

/// 首页的三列读数。每次开始订阅都重新取基准；实际成功发送的帧数与内容源交来的帧数分别计量。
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

    public private(set) var stats: LiveStats?
    private var at: TimeInterval?
    fileprivate var sendingRate: Int?

    public init() {}

    /// 生产端读数自带时间。没有采样钟的旧样本或独立演示可显式提供采样时间。
    public mutating func receive(_ next: LiveStats, at uptime: TimeInterval? = nil) {
        if let before = stats?.castNumber, let after = next.castNumber, after < before { return }
        let sameCast = stats?.castNumber == next.castNumber
        if sameCast, let last = stats?.sampledAt, let now = next.sampledAt, now <= last { return }
        let time = next.sampledAt.map { Double($0.nanos) / 1_000_000_000 } ?? uptime
        sendingRate = nil
        if sameCast, (stats?.sampledAt == nil) == (next.sampledAt == nil),
            let previous = stats?.transport, let current = next.transport, let at, let time,
            previous.framesSent >= 0, current.framesSent >= previous.framesSent, time > at
        {
            let elapsed = time - at
            let fps = Double(current.framesSent - previous.framesSent) / elapsed
            if elapsed.isFinite { sendingRate = Int(exactly: fps.rounded()) }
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
        if let transport, high || transport.framesDropped > 0 {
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
            metrics = [
                .init(copy.sourceRate, source, copy.rateUnit),
                .init(copy.sendingRate, readout.sendingRate, copy.rateUnit),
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

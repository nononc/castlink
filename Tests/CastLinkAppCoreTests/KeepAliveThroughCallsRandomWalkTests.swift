import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 设置里「通话期间保持运行」选着「播放静音」的一遍投屏里，通话状态来回变、系统把静音停掉、系统让不让播、
/// 打断和声音去向的通知、进后台回前台，这些事随便排着来：照固定的种子排，每一遍都是同一串。不管怎么排，
/// 同一次保活里这几条都得成立：
/// - 正该让着（通话中）的时候去播，相邻两次至少隔 `throughCallReplayGap`——系统不让、或者播起来又被停掉，
///   都不连着去激活声音会话；
/// - 带 `call=1` 的记录不超过额度：头 `throughCallNotesKept` 次逐条记，之后每 10 次一条；
/// - 停了之后没有静音留着播。
final class KeepAliveThroughCallsRandomWalkTests: XCTestCase {
    /// 假的静音播放：记下每一次去播是什么时刻、那时该不该让着。
    private final class Playback: SilentPlayback, @unchecked Sendable {
        struct Played {
            var at: Instant
            var yielding: Bool
        }

        private let lock = NSLock()
        private let clock: VirtualClock
        private var playing = false
        private var willPlay = true
        private var yielding = false
        private var played: [Played] = []

        init(clock: VirtualClock) {
            self.clock = clock
        }

        func play(rebuild: Bool) -> Bool {
            let at = clock.now()
            return lock.withLock {
                played.append(Played(at: at, yielding: yielding))
                if willPlay { playing = true }
                return willPlay
            }
        }

        func isPlaying() -> Bool { lock.withLock { playing } }
        func shouldYield() -> Bool { lock.withLock { yielding } }
        func stop() { lock.withLock { playing = false } }

        var plays: [Played] { lock.withLock { played } }
        func silence() { lock.withLock { playing = false } }
        func refuse(_ refusing: Bool) { lock.withLock { willPlay = !refusing } }
        func inCall(_ calling: Bool) { lock.withLock { yielding = calling } }
    }

    /// 固定种子的随机数（SplitMix64）：同一个种子每一遍给同一串。
    private struct Dice {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    func testWhateverTheOrderReplaysDuringACallStaySpacedAndTheirNotesStayWithinTheBudget() async {
        for seed in 1...60 {
            await walk(seed: UInt64(seed), steps: 300)
        }
    }

    private func walk(seed: UInt64, steps: Int) async {
        let clock = VirtualClock()
        let playback = Playback(clock: clock)
        let notes = RecordingNotes()
        let keepAlive = BackgroundKeepAlive(playback: playback, clock: clock, notes: notes)
        keepAlive.start()
        keepAlive.castKeepsRunningDuringCalls(with: .silence)

        var dice = Dice(state: seed)
        var trail: [String] = ["start"]
        let waits: [Int64] = [300, 500, 1000, 2000, 2000, 3000, 5000, 6000, 10000, 16000, 20000]
        for _ in 0..<steps {
            switch dice.below(20) {
            case 0...5:
                let wait = waits[dice.below(waits.count)]
                clock.advance(by: .milliseconds(wait))
                trail.append("等 \(wait) 毫秒")
            case 6, 7:
                playback.silence()
                trail.append("静音被停掉")
            case 8, 9:
                keepAlive.disturbed(.interruptionBegan, detail: .init(why: "default"))
                trail.append("被打断")
            case 10:
                keepAlive.disturbed(.interruptionEnded, detail: .init(resume: dice.below(2) == 0))
                trail.append("打断结束")
            case 11:
                keepAlive.disturbed(.mediaServicesReset)
                trail.append("媒体服务重置")
            case 12:
                keepAlive.disturbed(.routeChanged(.backToMediaBluetooth))
                trail.append("回到蓝牙放音乐")
            case 13:
                keepAlive.disturbed(.routeChanged(.involvesHandsFree))
                trail.append("进出蓝牙通话")
            case 14:
                keepAlive.disturbed(.routeChanged(.other))
                trail.append("去向变了")
            case 15, 16:
                let refusing = dice.below(2) == 0
                playback.refuse(refusing)
                trail.append(refusing ? "系统不让播" : "系统让播")
            case 17, 18:
                let calling = dice.below(3) > 0
                playback.inCall(calling)
                trail.append(calling ? "通话中" : "不在通话")
            default:
                if dice.below(2) == 0 {
                    _ = await keepAlive.appDidEnterBackgroundWhileCasting()
                    trail.append("进后台")
                } else {
                    await keepAlive.appWillEnterForegroundWhileCasting()
                    trail.append("回前台")
                }
            }
        }
        let recent = trail.suffix(12).joined(separator: "、")

        // 开的那一下不在通话，之后每一次该让着时去播的都是「通话中照播」。
        let through = playback.plays.filter(\.yielding)
        let gaps = zip(through, through.dropFirst()).map { $1.at.nanos &- $0.at.nanos }
        // 一遍里隔得不够的可能有许多处，只报最短的那一处。
        if let shortest = gaps.min() {
            XCTAssertGreaterThanOrEqual(
                shortest, BackgroundKeepAlive.throughCallReplayGap.nanos,
                "种子 \(seed)：通话中两次播放只隔 \(shortest / 1_000_000) 毫秒（最后几步：\(recent)）")
        }
        let marked = notes.notes(about: BackgroundKeepAlive.topic).filter { note in
            note.fields.contains { $0.name == "call" }
        }
        XCTAssertLessThanOrEqual(
            marked.count, BackgroundKeepAlive.throughCallNotesKept + through.count / 10,
            "种子 \(seed)：通话中播了 \(through.count) 次，带 call=1 的记录 \(marked.count) 笔")

        keepAlive.stop()
        XCTAssertFalse(playback.isPlaying(), "种子 \(seed)：停了之后静音还在播")
    }
}

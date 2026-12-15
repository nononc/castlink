import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlaySameDevice

/// `FreezeLookout`：一通车载会话开着的时候，认出「我们的进程被冻过、冻了多久」。
///
/// 冻住再醒来用钟上的 `suspendAndWake(for:)` 摆：读数先一口气拨过去，过了期的闹钟才响——真机上进程被挂起
/// 再醒来就是这个样子。
final class FreezeLookoutTests: XCTestCase {
    private final class Wakes: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Int64] = []
        func add(_ frozen: TimeSpan) { lock.withLock { seen.append(frozen.nanos / 1_000_000) } }
        /// 每一次叫的时候说冻了多少毫秒。
        var millis: [Int64] { lock.withLock { seen } }
    }

    private let clock = VirtualClock()
    private let wakes = Wakes()

    private func lookout(threshold: TimeSpan = .seconds(5)) -> FreezeLookout {
        FreezeLookout(clock: clock, threshold: threshold) { [wakes] in wakes.add($0) }
    }

    func testAProcessThatKeepsRunningIsNeverCalledOut() {
        let lookout = lookout()
        lookout.start()
        XCTAssertEqual(clock.pendingDelays, [FreezeLookout.every], "每秒一只闹钟")

        for _ in 0..<30 { clock.advance(by: .seconds(1)) }

        XCTAssertEqual(wakes.millis, [])
        XCTAssertEqual(clock.pendingCount, 1, "一条链：到点才排下一次")
        lookout.stop()
    }

    func testAFreezeLongerThanTheThresholdIsCalledOutOnceWithHowLongItLasted() {
        let lookout = lookout()
        lookout.start()
        clock.advance(by: .seconds(3))

        // 冻了 30 秒：那只闹钟本该 1 秒后响，晚了 29 秒。
        clock.suspendAndWake(for: .seconds(30))

        XCTAssertEqual(wakes.millis, [29_000])
        XCTAssertEqual(clock.pendingDelays, [FreezeLookout.every], "叫完照常接着看，从醒来的时刻算起")
        // 醒来之后照常走：不再叫。
        for _ in 0..<10 { clock.advance(by: .seconds(1)) }
        XCTAssertEqual(wakes.millis, [29_000])
        lookout.stop()
    }

    func testAFreezeShorterThanTheThresholdIsLetPass() {
        let lookout = lookout()
        lookout.start()

        // 冻了 5.9 秒：闹钟晚了 4.9 秒，不到门槛。
        clock.suspendAndWake(for: .milliseconds(5900))
        XCTAssertEqual(wakes.millis, [])

        // 正好晚 5 秒：算。
        clock.suspendAndWake(for: .seconds(6))
        XCTAssertEqual(wakes.millis, [5000])
        lookout.stop()
    }

    func testEveryFreezeDuringOneSessionIsCalledOut() {
        let lookout = lookout()
        lookout.start()

        clock.suspendAndWake(for: .seconds(20))
        clock.advance(by: .seconds(60))
        clock.suspendAndWake(for: .seconds(90))

        XCTAssertEqual(wakes.millis, [19_000, 89_000], "一次投屏里冻几回认几回")
        lookout.stop()
    }

    func testStoppingTakesTheAlarmDownAndNothingIsCalledAfterwards() {
        let lookout = lookout()
        lookout.start()
        clock.advance(by: .seconds(2))

        lookout.stop()

        XCTAssertEqual(clock.pendingCount, 0, "停了之后不该再有闹钟")
        clock.suspendAndWake(for: .seconds(60))
        XCTAssertEqual(wakes.millis, [])
        // 停过的不再开：一个只用一次，停了又被叫 start（收场和挂上撞在一起）不许把闹钟挂回去。
        lookout.start()
        XCTAssertEqual(clock.pendingCount, 0)
    }

    func testStartingTwiceKeepsOneAlarm() {
        let lookout = lookout()
        lookout.start()
        lookout.start()

        XCTAssertEqual(clock.pendingCount, 1)
        clock.suspendAndWake(for: .seconds(10))
        XCTAssertEqual(wakes.millis, [9000], "只叫一声")
        lookout.stop()
    }
}

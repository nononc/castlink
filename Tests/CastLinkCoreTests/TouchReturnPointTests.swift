import BinaryPlist
import CarPlayReceiverControl
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback
@testable import CastLinkCore

/// 从回注队列一直读到事件通道发出的 12 字节报告。两个接收模型唯一的区别是：
/// 结束一次拖动取最后一份仍按着的位置，还是取抬手报告上的位置。不能据此断定 iPhone 采用哪一种。
final class TouchReturnPointTests: XCTestCase {
    private struct Report {
        let down: Bool
        let x: Int
    }

    private func touch(_ phase: TouchEvent.Phase, _ x: Int, finger: Int = 0) -> InputEvent {
        .touch(
            TouchEvent(phase: phase, point: NormalizedPoint(x: Double(x) / 1000, y: 0.4), pointerID: finger))
    }

    private func reports(
        _ xs: [Int], ending: TouchEvent.Phase = .ended, liftedAt: Int? = nil,
        queuedInput: Bool, queuedHID: Bool
    ) async throws -> [Report] {
        let events =
            [touch(.began, 100)] + xs.map { touch(.moved, $0) }
            + [touch(ending, liftedAt ?? xs.last ?? 100)]
        var backlog = InputBacklog()
        backlog.picture = (1000, 500)
        let box = EventBox()
        let link = EventLink()
        if !queuedHID { await box.attach(transport: link, cipher: EventBoxWire.cipher) }
        func drain() async throws {
            while let event = backlog.next() {
                guard case .touch(let sample) = event else { return XCTFail("多出非触控事件") }
                await box.sendTouch(sample, uuid: CarPlayHID.touchUUID, width: 1000, height: 500)
                if !queuedHID { try await waitUntil("这一份单独发完") { await box.touchWritesAreSettled } }
            }
        }
        for event in events {
            backlog.add(event)
            if !queuedInput { try await drain() }
        }
        try await drain()
        if queuedHID { await box.attach(transport: link, cipher: EventBoxWire.cipher) }
        try await waitUntil("排队的触控报告发完") { await box.touchWritesAreSettled }
        await box.close()
        return try EventBoxWire.messages(on: link).map { message in
            let command = try XCTUnwrap(EventBoxWire.command(in: message))
            guard case .data(let report)? = command["hidReport"], report.count == 12 else {
                throw WaitTimeout(description: "触控报告格式变了")
            }
            let bytes = [UInt8](report)
            XCTAssertEqual(bytes[0], 0)
            XCTAssertEqual(bytes[7], 0)
            return Report(down: bytes[1] == 1, x: Int(bytes[2]) | (Int(bytes[3]) << 8))
        }
    }

    func testAReceiverUsingTheLastHeldSampleGetsTheReturnPointThroughEitherQueue() async throws {
        for xs in [[150, 500, 100], [120, 180, 145, 195, 130]] {
            for (input, hid) in [(true, false), (true, true), (false, true), (false, false)] {
                let report = try await reports(xs, queuedInput: input, queuedHID: hid)
                let label = "回注积压=\(input)，事件通道积压=\(hid)，轨迹=\(xs)"
                let held = report.filter(\.down).map(\.x)
                XCTAssertEqual(report.filter { !$0.down }.count, 1, label)
                XCTAssertEqual(report.last?.down, false)
                XCTAssertEqual(report.last?.x, xs.last, "读抬手的接收端：\(label)")
                XCTAssertEqual(held.last, xs.last, "只读仍按着的接收端：\(label)")
                XCTAssertEqual(held.first, 100)
                if input {
                    XCTAssertEqual(held, [100, try XCTUnwrap(xs.max()), try XCTUnwrap(xs.last)], label)
                } else if !hid {
                    XCTAssertEqual(held, [100] + xs, "没有积压不合并")
                }
            }
        }
    }

    func testOnlyARealAndDistinctReturnCanPrecedeANormalLift() async throws {
        for (moves, ending, lift, expected): ([Int], TouchEvent.Phase, Int, [Int]) in [
            ([150, 500, 100], .cancelled, 100, [100, 500]),
            ([101, 108, 100], .ended, 100, [100, 100]),
            ([150, 500, 496], .ended, 496, [100, 500]),
            ([150, 500], .ended, 100, [100, 500]),
            ([150, 500, 300], .ended, 500, [100, 500]),
            ([150, 250, 500], .ended, 500, [100, 500]),
        ] {
            let received = try await reports(
                moves, ending: ending, liftedAt: lift, queuedInput: true, queuedHID: true)
            XCTAssertEqual(received.filter(\.down).map(\.x), expected)
            XCTAssertEqual(received.last?.down, false)
            XCTAssertEqual(received.last?.x, lift)
        }
    }

    func testThePeakLeavingTheQueueJustBeforeTheLiftDoesNotEraseTheReturn() {
        var queue = InputBacklog()
        queue.picture = (1000, 500)
        for event in [touch(.began, 100), touch(.moved, 500), touch(.moved, 100)] { queue.add(event) }
        XCTAssertEqual(queue.next(), touch(.began, 100))
        XCTAssertEqual(queue.next(), touch(.moved, 500))
        queue.add(touch(.ended, 100))
        XCTAssertEqual(queue.next(), touch(.moved, 100))
        XCTAssertEqual(queue.next(), touch(.ended, 100))
        XCTAssertNil(queue.next())
    }

    func testNoReturnAcrossALayoutChangeOrAReplacementPress() {
        for layout in [false, true] {
            var queue = InputBacklog()
            queue.picture = (1000, 500)
            for event in [touch(.began, 100), touch(.moved, 500), touch(.moved, 100)] { queue.add(event) }
            if layout { queue.picture = (1904, 672) }
            let boundary = layout ? touch(.ended, 100) : touch(.began, 700)
            queue.add(boundary)
            XCTAssertEqual(queue.next(), touch(.began, 100))
            XCTAssertEqual(queue.next(), touch(.moved, 500))
            XCTAssertEqual(queue.next(), boundary)
            XCTAssertNil(queue.next())
        }
    }

    func testAnAlreadyQueuedLiftCannotCarryItsReturnIntoTheNextLayout() {
        var queue = InputBacklog()
        queue.picture = (1000, 500)
        let start = touch(.began, 100)
        let peak = touch(.moved, 500)
        let end = touch(.ended, 100)
        for event in [start, peak, touch(.moved, 100), end] { queue.add(event) }
        queue.picture = (1904, 672)
        queue.picture = (1000, 500)
        XCTAssertEqual(queue.next(), start)
        XCTAssertEqual(queue.next(), peak)
        XCTAssertEqual(queue.next(), end)
        XCTAssertNil(queue.next())
    }

    func testReleasingBothFingersOnDisconnectDoesNotMoveTheSecondBetweenCancels() {
        var queue = InputBacklog()
        queue.picture = (1000, 500)
        let down = [touch(.began, 100), touch(.began, 800, finger: 1)]
        let out = [touch(.moved, 400), touch(.moved, 600, finger: 1)]
        let back = [touch(.moved, 100), touch(.moved, 800, finger: 1)]
        let cancelled = [touch(.cancelled, 100), touch(.cancelled, 800, finger: 1)]
        for event in down + out + back + cancelled { queue.add(event) }
        for expected in down + out + cancelled { XCTAssertEqual(queue.next(), expected) }
        XCTAssertNil(queue.next())
    }

    func testTheLastRealMoveCannotBeReplayedAfterAnInterveningKey() {
        var queue = InputBacklog()
        queue.picture = (1000, 500)
        let events = [
            touch(.began, 100), touch(.moved, 500), touch(.moved, 100),
            InputEvent.key(KeyEvent(.back)), touch(.ended, 100),
        ]
        for event in events { queue.add(event) }
        for expected in events { XCTAssertEqual(queue.next(), expected) }
        XCTAssertNil(queue.next())
    }

    func testTwoHundredAndFortyMovesWithAReversalStillCancelRightAfterThePeak() {
        var queue = InputBacklog()
        queue.picture = (1000, 500)
        queue.add(touch(.began, 100))
        for step in 1...240 { queue.add(touch(.moved, 100 + 5 * min(step, 240 - step))) }
        queue.add(touch(.cancelled, 100))
        XCTAssertEqual(queue.next(), touch(.began, 100))
        XCTAssertEqual(queue.next(), touch(.moved, 700))
        XCTAssertEqual(queue.next(), touch(.cancelled, 100))
        XCTAssertNil(queue.next())
    }

    func testRepeatedReversalsAt120HzDoNotReplayThePathOrDelayCancel() {
        for cancelled in [false, true] {
            var queue = InputBacklog()
            queue.picture = (1000, 500)
            queue.add(touch(.began, 100))
            // 虚拟 12 秒，每秒 120 个采样，三角波每秒一次。下游在每一个周期的末尾才取。
            var received = [InputEvent]()
            for beat in 1...(120 * 12) {
                let phase = beat % 120
                let x = 100 + 10 * min(phase, 120 - phase)
                queue.add(touch(.moved, x))
                XCTAssertLessThanOrEqual(queue.count, 3)
                if beat.isMultiple(of: 120), beat < 120 * 12 {
                    while let event = queue.next() { received.append(event) }
                }
            }
            let end = touch(cancelled ? .cancelled : .ended, 100)
            queue.add(end)
            while let event = queue.next() { received.append(event) }
            XCTAssertEqual(received.first, touch(.began, 100))
            XCTAssertEqual(received.last, end)
            XCTAssertLessThanOrEqual(received.count, 15)
        }
    }

    /// 120 Hz，持续 12 秒。回注口每 100 ms 才放行一次；另测生产端错过整整两个窗口，
    /// 下一拍按现在的位置继续，不追送漏掉的移动。读事件通道实际发出的报告和同一只钟的统计。
    func testTwelveSecondsOf120HzInputStayBoundedThroughTheHIDWriter() async throws {
        for pause in [false, true] {
            let clock = VirtualClock()
            let notes = RecordingNotes()
            let timing = TouchTiming(clock: clock)
            let box = EventBox()
            let link = EventLink()
            await box.setClock(clock)
            await box.attach(transport: link, cipher: EventBoxWire.cipher)
            var queue = InputBacklog()
            queue.picture = (1000, 500)
            func sample(_ phase: TouchEvent.Phase, x: Int) {
                var touch = TouchEvent(phase: phase, point: NormalizedPoint(x: Double(x) / 1000, y: 0.4))
                touch.timing = timing.received()
                queue.add(.touch(touch))
            }
            func deliver() async throws {
                while let item = queue.next() {
                    guard case .touch(var touch) = item else { return XCTFail("不是触控") }
                    touch.timing?.leavingInputQueue(localVideoTime: false)
                    await box.sendTouch(touch, uuid: CarPlayHID.touchUUID, width: 1000, height: 500)
                }
                try await waitUntil("已写完当前采样") { await box.touchWritesAreSettled }
            }
            sample(.began, x: 100)
            try await deliver()
            for tick in 1...1440 {
                if pause && (301...324).contains(tick) { continue }
                let target = Int64(tick) * 1_000_000_000 / 120
                clock.advance(by: TimeSpan(nanos: target - clock.now().nanos))
                let phase = tick % 120
                sample(.moved, x: 100 + 10 * min(phase, 120 - phase))
                XCTAssertLessThanOrEqual(queue.count, 1)
                if tick.isMultiple(of: 12) { try await deliver() }
            }
            sample(.ended, x: 100)
            try await deliver()
            await box.close()
            timing.finish(to: notes, topic: "load")
            let groups = pause ? 118 : 120
            let reports = try EventBoxWire.words(on: link)
            XCTAssertEqual(reports.count, groups + 2)
            XCTAssertEqual(reports.suffix(2), ["0↓100 1↑", "0↑ 1↑"])
            let result = try XCTUnwrap(notes.notes(about: "load.timing").first)
            XCTAssertEqual(result["samples"], "\(groups + 2)")
            XCTAssertEqual(result["inputMerged"], "\(groups * 11)")
            XCTAssertEqual(result["sampleMaxMs"], "0")
            XCTAssertEqual(result["oldestP95Ms"], "91")
            XCTAssertEqual(clock.now().nanos, 12_000_000_000)
        }
    }
}

import BinaryPlist
import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import Simulation
import XCTest

@testable import CarPlayLoopback

/// 事件通道里排着的触控报告，缺了头的、排得太久的，都不拿去补发——补出来的是半截操作：手机看到凭空按在半路上的
/// 一指（触控报告带的是各槽此刻的状态，没见过按下就来一份「按着」，在它那里就是按下），或者几秒钟以前的一下
/// 点按在链路缓过来的那一刻落下去。
///
/// 两处，都和「头一次挂上时有一份触控报告过期了」一个规矩（`EventBoxHandoverTests` 最后一条）——这一段触摸整个
/// 不算，排着的触控报告都不发，还按着的手指到重新按下为止都不理：
/// - **通道还没挂上、排着的超过 64 条**：最旧的被挤掉。挤掉的是按下的那一份的话，后面的拖动、抬起不能照发。
/// - **通道挂着、写不动了三秒以上**：缓过来时队头的触控报告是三秒以前排的，不回放。手机在这条通道上见过手指
///   按着的，说一声都抬起了（不说它那头一直当它们按着）。
/// 别的命令（按键、要关键帧）不在这里管：先后不变，照发。
final class EventBoxStaleTouchTests: XCTestCase {
    private var cipher: HAPSecureSession { EventBoxWire.cipher }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// 等到排着的只剩这么多条（前面的被写任务取走了，可能正卡在发送里）。
    private func queued(_ count: Int, in box: EventBox, _ what: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while await box.pendingCount != count {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func touch(_ phase: TouchEvent.Phase, _ finger: Int, x: Double, via box: EventBox) async {
        await EventBoxWire.touch(phase, finger, x: x, via: box)
    }

    /// 一条不合并的命令（各占一条）；`words(on:)` 里读出来就是这个名字。
    private func mark(_ name: String, via box: EventBox) async {
        await box.sendCommand(.dict(["type": .string(name)]))
    }

    private func words(on link: EventLink) throws -> [String] { try EventBoxWire.words(on: link) }

    /// 这条连接上发出去的触控报告。
    private func touchWords(on link: EventLink) throws -> [String] {
        try words(on: link).filter { $0.contains("↓") || $0.contains("↑") }
    }

    private let longerThanTheLifetime = TimeSpan(nanos: EventBox.pendingLifetime.nanos + 1_000_000_000)

    // MARK: 通道还没挂上，排着的超过上限

    /// 按下之后排进来 64 条别的命令：按下的那一份被挤掉了。之后的拖动、抬起不发——发了手机看到的是按在半路上
    /// 的一指。挂上之后那 64 条照先后发；重新按下的照常算。
    func testWhenThePressIsPushedOutOfTheQueueItsDragAndLiftAreNotSent() async throws {
        let box = EventBox()
        await touch(.began, 0, x: 0.25, via: box)
        for index in 0..<EventBox.maxPending { await mark("mark\(index)", via: box) }
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)

        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("排着的都发了") { link.sent.count == 1 + EventBox.maxPending }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try touchWords(on: link), [], "按下被挤掉了：这一下的拖动、抬起都不发")
        XCTAssertEqual(
            try words(on: link), (0..<EventBox.maxPending).map { "mark\($0)" }, "别的命令一条不少，先后不变")

        await touch(.began, 0, x: 0.1, via: box)
        try await eventually("重新按下的照常发") { link.sent.count == 2 + EventBox.maxPending }
        XCTAssertEqual(try words(on: link).last, "0↓20 1↑")
        await box.close()
    }

    /// 手指还按着的时候它按下的那一份被挤掉：之后接着拖也不算（不拿半路上的位置当新按下），到抬起为止。
    func testAFingerWhosePressWasPushedOutIsIgnoredUntilItLifts() async throws {
        let box = EventBox()
        await touch(.began, 0, x: 0.25, via: box)
        for index in 0..<EventBox.maxPending { await mark("mark\(index)", via: box) }

        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("排着的都发了") { link.sent.count == 1 + EventBox.maxPending }
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.moved, 0, x: 0.75, via: box)
        await touch(.ended, 0, x: 0.75, via: box)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try touchWords(on: link), [], "挂上之后它接着拖、抬起：都不理")
        await box.close()
    }

    /// 没挤到触控报告的时候照旧：按下加 63 条别的命令正好 64 条，一条不丢——挂上之后按下照发，后面的拖动、
    /// 抬起接着发，是完整的一下。
    func testAQueueThatIsExactlyFullKeepsTheWholeGesture() async throws {
        let box = EventBox()
        await touch(.began, 0, x: 0.25, via: box)
        for index in 0..<(EventBox.maxPending - 1) { await mark("mark\(index)", via: box) }

        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("排着的都发了") { link.sent.count == 1 + EventBox.maxPending }
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)
        try await eventually("拖动、抬起也发了") { link.sent.count == 3 + EventBox.maxPending }
        XCTAssertEqual(try touchWords(on: link), ["0↓50 1↑", "0↓100 1↑", "0↑ 1↑"])
        XCTAssertEqual(try words(on: link).first, "0↓50 1↑", "按下排在最前")
        await box.close()
    }

    // MARK: 通道挂着，写不动了三秒以上

    /// 通道写不动的时候按下、拖动、抬起都排着，过了三秒多才缓过来：这一下不回放（几秒以前的点按不在这时候落
    /// 下去）。手机没见过它按下，不用说什么。别的命令照发，先后不变。
    func testATapQueuedThroughALongStallIsNotReplayed() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("开场发出去了") { link.sent.count == 1 }
        link.stall()
        await mark("stuck", via: box)
        try await queued(0, in: box, "那一条卡在发送里")
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)
        await box.sendCommand(.dict(["type": .string("forceKeyFrame")]), coalescing: .unique("keyframe"))

        clock.advance(by: longerThanTheLifetime)
        link.release()
        await mark("after", via: box)
        try await eventually("缓过来之后的那一条发了") { (try? self.words(on: link).last) == "after" }
        XCTAssertEqual(try words(on: link), ["stuck", "forceKeyFrame", "after"], "三秒以前的那一下点按不回放")
        await box.close()
    }

    /// 按下已经发到了手机，之后通道写不动、拖动排着，过了三秒多才缓过来（手指还按着）：排着的拖动不发，说一声
    /// 都抬起了——手机见过它按下，不说就一直当它按着。之后它接着拖、抬起都不理；重新按下的照常算。
    func testAPressThePhoneSawIsReleasedAfterALongStall() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { link.sent.count == 2 }
        link.stall()
        await mark("stuck", via: box)
        try await queued(0, in: box, "那一条卡在发送里")
        await touch(.moved, 0, x: 0.5, via: box)

        clock.advance(by: longerThanTheLifetime)
        link.release()
        try await eventually("缓过来了：卡着的那一条发了，后面跟了一条") { link.sent.count == 4 }
        XCTAssertEqual(try words(on: link), ["0↓50 1↑", "stuck", "0↑ 1↑"], "三秒以前的拖动不发；按下过的放开")

        await touch(.moved, 0, x: 0.75, via: box)
        await touch(.ended, 0, x: 0.75, via: box)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: link).count, 3, "作废了的那一根：到它抬起为止都不理")
        await touch(.began, 0, x: 0.1, via: box)
        try await eventually("重新按下的照常发") { link.sent.count == 5 }
        XCTAssertEqual(try words(on: link).last, "0↓20 1↑")
        await box.close()
    }

    /// 按下发到了手机，换了通道；新通道一上来就写不动，该说的那一声「都抬起了」排在开场后面等过了三秒：缓过来
    /// 时这一声照说。它不是几秒以前的操作——是手机还按着的那一根该放开；照「排得太久的触控报告不回放」把它也
    /// 作废的话，手机那头一直当它按着。
    func testTheAllUpOwedAfterASwapIsStillSaidAfterALongStall() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { old.sent.count == 2 }
        let deadline = Date().addingTimeInterval(10)
        while !(await box.touchWritesAreSettled) {
            if Date() >= deadline { return XCTFail("等待超时：按下那一份记成写成了") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        // 新通道：开场那一帧就卡在发送里，「都抬起了」排在它后面。
        let new = HeldLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("开场卡在发送里") { new.sendsBegun == 1 }
        try await queued(1, in: box, "那一声排着")
        clock.advance(by: longerThanTheLifetime)
        new.release()
        try await eventually("缓过来了：开场和那一声都发了") { new.sent.count == 2 }
        XCTAssertEqual(try EventBoxWire.words(in: new.sent), ["0↑ 1↑"], "该放开的那一根照放开")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(new.sent.count, 2, "只说一次")
        await box.close()
    }

    /// 手机在上一条通道上见过手指按着，那条通道收了（喊停再开，不是被顶掉）；新通道上排着的触控报告等过了点
    /// 作废时：新通道上手机没见过谁按着，不说「都抬起了」——「手机看到过什么」跟着通道走，不带到下一条。
    func testWhatThePhoneSawOnAClosedChannelIsNotCarriedToTheNextOne() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { old.sent.count == 2 }
        let deadline = Date().addingTimeInterval(10)
        while !(await box.touchWritesAreSettled) {
            if Date() >= deadline { return XCTFail("等待超时：按下那一份记成写成了") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        await box.close()
        await box.open()

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("开场发出去了") { new.sent.count == 1 }
        new.stall()
        await mark("stuck", via: box)
        try await queued(0, in: box, "那一条卡在发送里")
        await touch(.began, 1, x: 0.5, via: box)
        await touch(.moved, 1, x: 0.75, via: box)
        clock.advance(by: longerThanTheLifetime)
        new.release()
        await mark("after", via: box)
        try await eventually("缓过来之后的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(try words(on: new), ["stuck", "after"], "新通道上手机没见过谁按着：排着的作废，什么都不用说")
        await box.close()
    }

    /// 排得太久的只管触控报告：队头是别的命令（按键、要关键帧），排了多久都照发，也不因为它排得久把后面刚来的
    /// 触摸作废。
    func testAnOldCommandAtTheHeadDoesNotVoidFreshTouchesBehindIt() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("开场发出去了") { link.sent.count == 1 }
        link.stall()
        await mark("stuck", via: box)
        try await queued(0, in: box, "那一条卡在发送里")
        await mark("old", via: box)
        clock.advance(by: longerThanTheLifetime)
        // 过了三秒多之后才来的一下点按：它是新的。
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.ended, 0, x: 0.25, via: box)
        link.release()
        try await eventually("都发了") { link.sent.count == 5 }
        XCTAssertEqual(try words(on: link), ["stuck", "old", "0↓50 1↑", "0↑ 1↑"])
        await box.close()
    }

    /// 写不动的工夫不到三秒：排着的照发，一条不少（手指还按着，接着拖也照发）。
    func testAShortStallStillDeliversEverythingQueued() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("开场发出去了") { link.sent.count == 1 }
        link.stall()
        await mark("stuck", via: box)
        try await queued(0, in: box, "那一条卡在发送里")
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.moved, 0, x: 0.5, via: box)

        clock.advance(by: .seconds(2))
        link.release()
        await touch(.ended, 0, x: 0.5, via: box)
        try await eventually("都发了") { link.sent.count == 5 }
        XCTAssertEqual(try words(on: link), ["stuck", "0↓50 1↑", "0↓100 1↑", "0↑ 1↑"])
        await box.close()
    }
}

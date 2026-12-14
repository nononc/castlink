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

/// 事件通道交接：头一次挂上（之前没有通道，命令排着队等它）和换通道（旧的那条还挂着、被新的一条顶掉）是
/// 两回事，原来走的是同一段——先把手指的账清掉，再把排着的命令原样补发。
///
/// - 头一次挂上：排着的命令是照那本手指的账出的，两样要一起留着。出过的事：两根手指在通道就绪之前按下，
///   挂上之后只动了一根——账已经清了，这一根被当成新按下的，报告里只剩它一根，另一根在手机上等于抬起，
///   捏合就断了。
/// - 换通道：排着的是给旧连接的。对手机请求的应答不能发到新连接上（手机在新通道里收到一条它没问过的
///   应答）；旧的手势不带过去（落在已经换了的画面上），还按着的手指在新通道上明说一声「都抬起了」，之后到它
///   们真抬起为止都不理。
final class EventBoxHandoverTests: XCTestCase {
    private var cipher: HAPSecureSession { EventBoxWire.cipher }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// 等到排着的都写完、手机最后看到的那一份记好了（`EventBox.touchWritesAreSettled`）。
    private func settled(_ box: EventBox, _ what: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !(await box.touchWritesAreSettled) {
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

    private func words(on link: EventLink) throws -> [String] { try EventBoxWire.words(on: link) }

    /// 头一次挂上之前两根手指按下了，挂上之后只动了一根：报告里还是两根都按着。
    func testTwoFingersPressedBeforeTheFirstChannelAreStillTwoFingersAfterIt() async throws {
        let box = EventBox()
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.began, 1, x: 0.75, via: box)
        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        await touch(.moved, 0, x: 0.5, via: box)
        try await eventually("三份报告都发出去了") { link.sent.count == 4 }
        XCTAssertEqual(
            try words(on: link), ["0↓50 1↑", "0↓50 1↓150", "0↓100 1↓150"], "动的只是一根，另一根还按着")
        await touch(.ended, 0, x: 0.5, via: box)
        await touch(.ended, 1, x: 0.75, via: box)
        try await eventually("两根都抬起了") { link.sent.count == 6 }
        XCTAssertEqual(try words(on: link).suffix(2), ["0↑ 1↓150", "0↑ 1↑"])
        await box.close()
    }

    /// 换通道：旧连接上排着的应答、按下和拖动都不进新连接；别的命令（要关键帧）照带。还按着的那根手指在
    /// 新连接上先说一声「都抬起了」，之后它接着拖、抬起都不理；重新按下的才算。
    func testASwapCarriesNeitherRepliesNorTouchesQueuedForTheOldChannel() async throws {
        let box = EventBox()
        let old = EventLink(stallsAfterOpening: true)
        let attached = await box.attach(transport: old, cipher: cipher)
        let oldGeneration = try XCTUnwrap(attached)
        try await eventually("旧连接的开场发出去了") { old.sent.count == 1 }
        // 旧连接写不动：按下的那一份卡在发送里，后面的都排着。
        await touch(.began, 0, x: 0.25, via: box)
        await box.reply(Data("RTSP/1.0 200 OK\r\nCSeq: 7\r\n\r\n".utf8), generation: oldGeneration)
        await touch(.moved, 0, x: 0.5, via: box)
        await box.sendCommand(.dict(["type": .string("forceKeyFrame")]), coalescing: .unique("keyframe"))

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新连接上该发的发完了") { new.sent.count == 3 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(
            try words(on: new), ["0↑ 1↑", "forceKeyFrame"],
            "先说手指都抬起了；旧的应答、旧的按下和拖动不带过来，要关键帧照带")

        await touch(.moved, 0, x: 0.75, via: box)
        await touch(.ended, 0, x: 0.75, via: box)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: new).count, 2, "换通道时还按着的那一根：到它抬起为止都不理")
        await touch(.began, 0, x: 0.1, via: box)
        try await eventually("重新按下的照常发") { new.sent.count == 4 }
        XCTAssertEqual(try words(on: new).last, "0↓20 1↑")
        await box.close()
    }

    /// 按下已经发到手机了，抬手还排着没写出去（旧连接写不动）的当口换通道：手指的账上它已经抬起了，可手机
    /// 最后看到的是它按着——新连接上要明说一声「都抬起了」。出过：排着的抬手跟着旧连接作废，账上又没有
    /// 按着的手指，新连接上什么都不说，手机那头一直当它按着（长按），直到下一次触摸。
    func testASwapWhileTheLiftIsStillQueuedTellsThePhoneTheFingersAreUp() async throws {
        let box = EventBox()
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { old.sent.count == 2 }
        old.stall()
        // 旧连接从这里起写不动：拖动的那一份卡在发送里，抬手排在它后面。
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新连接上说了一声") { new.sent.count == 2 }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑"], "手机最后看到的是按着：明说都抬起了；旧的拖动、抬手不带过来")
        XCTAssertFalse(try words(on: old).contains("0↑ 1↑"), "前提：抬手没在旧连接上发出去")

        // 那根手指是真的抬起了（不是换通道时还按着的）：再按下照常算。
        await touch(.began, 0, x: 0.1, via: box)
        try await eventually("重新按下的照常发") { new.sent.count == 3 }
        XCTAssertEqual(try words(on: new).last, "0↓20 1↑")
        await box.close()
    }

    /// 同上，卡在发送里的就是抬手那一份：它写没写到手机说不准，照没写到办——新连接上说一声都抬起了。
    func testASwapWhileTheLiftIsStuckInTheWriteTellsThePhoneTheFingersAreUp() async throws {
        let box = EventBox()
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { old.sent.count == 2 }
        old.stall()
        await touch(.ended, 0, x: 0.25, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新连接上说了一声") { new.sent.count == 2 }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑"])
        await box.close()
    }

    /// 两根手指都按下发到了手机，两份抬手都排着没写出去：新连接上说一声（一份）都抬起了。
    func testASwapWhileBothLiftsAreQueuedSaysOnceThatBothFingersAreUp() async throws {
        let box = EventBox()
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.began, 1, x: 0.75, via: box)
        try await eventually("两根都按下发到了手机") { old.sent.count == 3 }
        old.stall()
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)
        await touch(.ended, 1, x: 0.75, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新连接上说了一声") { new.sent.count == 2 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: new), ["0↑ 1↑"], "只说一次")
        await box.close()
    }

    /// 按下那一份自己卡在发送里（到没到手机说不准），抬手排在后面：照到了办，新连接上说一声都抬起了。
    func testASwapWhileThePressIsStuckInTheWriteAndTheLiftIsQueuedTellsThePhoneTheFingersAreUp() async throws
    {
        let box = EventBox()
        let old = EventLink(stallsAfterOpening: true)
        await box.attach(transport: old, cipher: cipher)
        try await eventually("旧连接的开场发出去了") { old.sent.count == 1 }
        await touch(.began, 0, x: 0.25, via: box)
        try await queued(0, in: box, "按下那一份被写任务取走了（卡在发送里）")
        await touch(.ended, 0, x: 0.25, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新连接上说了一声") { new.sent.count == 2 }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑"])
        await box.close()
    }

    /// 换通道时没有手指按着：新连接上不多说那一句「都抬起了」。
    /// 按下发到了手机，换了通道：新通道上该说的那一声「都抬起了」还卡在发送里（没写成），通道又换了一条——
    /// 第三条上还得说。手机看到的多半还是按着；第二条上的那一声跟着那条连接没了。
    func testASecondSwapBeforeTheAllUpOfTheFirstWasWrittenSaysItAgain() async throws {
        let box = EventBox()
        let first = EventLink()
        await box.attach(transport: first, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { first.sent.count == 2 }
        try await settled(box, "按下那一份记成写成了")

        let second = EventLink(stallsAfterOpening: true)
        await box.attach(transport: second, cipher: cipher)
        try await eventually("第二条上开场发了") { second.sent.count == 1 }
        try await queued(0, in: box, "那一声「都抬起了」卡在发送里")

        let third = EventLink()
        await box.attach(transport: third, cipher: cipher)
        try await eventually("第三条上说了一声") { third.sent.count == 2 }
        // 第二条上卡着的那一下到没到手机说不准（连接被顶掉时它正在途中）：照没到办，再说一遍不碍事。
        XCTAssertEqual(try words(on: third), ["0↑ 1↑"], "上一条上的那一声可能没到手机：这一条上再说")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: third), ["0↑ 1↑"], "只说一次")
        await box.close()
    }

    /// 同上，第二条上的那一声写成了（到了手机）：第三条上不用再说。
    func testASecondSwapAfterTheAllUpWasWrittenSaysNothingMore() async throws {
        let box = EventBox()
        let first = EventLink()
        await box.attach(transport: first, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { first.sent.count == 2 }
        try await settled(box, "按下那一份记成写成了")

        let second = EventLink()
        await box.attach(transport: second, cipher: cipher)
        try await eventually("第二条上说了一声") { second.sent.count == 2 }
        try await settled(box, "那一声记成写成了")
        XCTAssertEqual(try words(on: second), ["0↑ 1↑"])

        let third = EventLink()
        await box.attach(transport: third, cipher: cipher)
        try await eventually("第三条上开场发了") { third.sent.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: third), [], "手机已经听到过那一声")
        await box.close()
    }

    func testASwapWithNoFingerDownSaysNothingAboutTouches() async throws {
        let box = EventBox()
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.ended, 0, x: 0.25, via: box)
        try await eventually("旧连接上一按一抬都发了") { old.sent.count == 3 }
        try await settled(box, "抬手那一份写完了")

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新连接的开场发出去了") { new.sent.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: new), [])
        await box.close()
    }

    /// 头一次挂上之前按下的那一份等得太久、过期了（很久以前的操作不在连上那一刻回放）：这一下整个不算——它
    /// 后面没过期的拖动也不发（发了手机看到的是凭空按在半路上的一指），到手指抬起为止都不理。
    func testAPressThatExpiredWhileWaitingForTheFirstChannelTakesItsWholeGestureWithIt() async throws {
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)
        await touch(.began, 0, x: 0.25, via: box)
        clock.advance(by: TimeSpan(nanos: EventBox.pendingLifetime.nanos + 1_000_000_000))
        await touch(.moved, 0, x: 0.5, via: box)
        await box.sendCommand(.dict(["type": .string("forceKeyFrame")]), coalescing: .unique("keyframe"))

        let link = EventLink()
        await box.attach(transport: link, cipher: cipher)
        try await eventually("要关键帧的那一条发出去了") { link.sent.count == 2 }
        await touch(.moved, 0, x: 0.75, via: box)
        await touch(.ended, 0, x: 0.75, via: box)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: link), ["forceKeyFrame"], "过期的那一下：按下、拖动、抬起都不发")

        await touch(.began, 0, x: 0.1, via: box)
        try await eventually("之后重新按下的照常发") { link.sent.count == 3 }
        XCTAssertEqual(try words(on: link).last, "0↓20 1↑")
        await box.close()
    }
}

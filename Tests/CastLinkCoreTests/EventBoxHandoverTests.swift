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

    /// 换通道时没有手指按着：新连接上不多说那一句「都抬起了」。
    func testASwapWithNoFingerDownSaysNothingAboutTouches() async throws {
        let box = EventBox()
        let old = EventLink()
        await box.attach(transport: old, cipher: cipher)
        await touch(.began, 0, x: 0.25, via: box)
        await touch(.ended, 0, x: 0.25, via: box)
        try await eventually("旧连接上一按一抬都发了") { old.sent.count == 3 }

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

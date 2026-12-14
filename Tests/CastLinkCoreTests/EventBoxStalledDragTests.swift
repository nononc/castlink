import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarPlayLoopback

/// 事件通道写不动的时候排着的纯移动只留最新一份（`EventBox` 的「低延迟」那一段）。只留最新会改意思的一种：
/// 手指按下、拖出去、又回到原地，都排在一条卡住的通道后面——留下的是回到原地的那一份，手机看到「原地按下、
/// 原地抬起」，一次拖动成了点一下。现在手机还没见过这根手指离开原地的时候，带着它离得最远的那一份留着不
/// 换，最新的位置排在它后面。
final class EventBoxStalledDragTests: XCTestCase {
    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while await !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// 一条挂上了、开场发完就写不动的通道：按下的那一份卡在发送里，之后的都排着。
    private func stalledBox() async throws -> (EventBox, EventLink) {
        let box = EventBox()
        let link = EventLink(stallsAfterOpening: true)
        await box.attach(transport: link, cipher: EventBoxWire.cipher)
        try await eventually("开场发出去了") { link.sent.count == 1 }
        return (box, link)
    }

    /// 按下、拖出去、回到原地、抬起，通道一直卡着：放行之后手机收到的里头有一份离开过原地的。
    func testADragOutAndBackOnAStalledChannelIsNotATap() async throws {
        let (box, link) = try await stalledBox()
        await EventBoxWire.touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下的那一份卡在发送里") { await box.pendingCount == 0 }
        for step in 1...50 { await EventBoxWire.touch(.moved, 0, x: 0.25 + Double(step) / 100, via: box) }
        for step in (0..<50).reversed() {
            await EventBoxWire.touch(.moved, 0, x: 0.25 + Double(step) / 100, via: box)
        }
        await EventBoxWire.touch(.ended, 0, x: 0.25, via: box)
        link.release()
        try await eventually("抬起发出去了") { (try? EventBoxWire.words(on: link).last) == "0↑ 1↑" }
        XCTAssertEqual(
            try EventBoxWire.words(on: link), ["0↓50 1↑", "0↓150 1↑", "0↓50 1↑", "0↑ 1↑"],
            "一百下移动留两份：拖得最远的那一下，和最新的位置")
        await box.close()
    }

    /// 一路往外拖（没有回头）：排着的移动照旧只留最新一份。
    func testAOneWayDragOnAStalledChannelStillKeepsOnlyTheLatestMove() async throws {
        let (box, link) = try await stalledBox()
        await EventBoxWire.touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下的那一份卡在发送里") { await box.pendingCount == 0 }
        for step in 1...50 { await EventBoxWire.touch(.moved, 0, x: 0.25 + Double(step) / 100, via: box) }
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 1)
        await EventBoxWire.touch(.cancelled, 0, x: 0.75, via: box)
        link.release()
        try await eventually("取消发出去了") { (try? EventBoxWire.words(on: link).last) == "0↑ 1↑" }
        XCTAssertEqual(try EventBoxWire.words(on: link), ["0↓50 1↑", "0↓150 1↑", "0↑ 1↑"])
        await box.close()
    }

    /// 按着不动、坐标抖了几个像素又回来：不算离开过原地，照旧只留最新一份。
    func testJitterAroundThePressPointIsNotADeparture() async throws {
        let (box, link) = try await stalledBox()
        await EventBoxWire.touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下的那一份卡在发送里") { await box.pendingCount == 0 }
        for x in [0.26, 0.28, 0.27, 0.25, 0.24, 0.25] { await EventBoxWire.touch(.moved, 0, x: x, via: box) }
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 1)
        await EventBoxWire.touch(.ended, 0, x: 0.25, via: box)
        link.release()
        try await eventually("抬起发出去了") { (try? EventBoxWire.words(on: link).last) == "0↑ 1↑" }
        XCTAssertEqual(try EventBoxWire.words(on: link), ["0↓50 1↑", "0↓50 1↑", "0↑ 1↑"])
        await box.close()
    }

    /// 手机已经见过这根手指离开原地（那一份发出去了）：之后通道卡住，来回拖多少下都只留最新一份。
    func testOnceThePhoneHasSeenTheFingerLeaveOnlyTheLatestMoveIsKept() async throws {
        let box = EventBox()
        let link = EventLink()
        await box.attach(transport: link, cipher: EventBoxWire.cipher)
        await EventBoxWire.touch(.began, 0, x: 0.25, via: box)
        await EventBoxWire.touch(.moved, 0, x: 0.75, via: box)
        try await eventually("按下和拖出去的那一份都发了") { link.sent.count == 3 }
        link.stall()
        await EventBoxWire.touch(.moved, 0, x: 0.7, via: box)
        try await eventually("这一份卡在发送里") { await box.pendingCount == 0 }
        for step in (0..<45).reversed() {
            await EventBoxWire.touch(.moved, 0, x: 0.25 + Double(step) / 100, via: box)
        }
        let queued = await box.pendingCount
        XCTAssertEqual(queued, 1, "回到原地的这一路只留最新一份")
        link.release()
        try await eventually("都发出去了") { link.sent.count == 5 }
        XCTAssertEqual(try EventBoxWire.words(on: link), ["0↓50 1↑", "0↓150 1↑", "0↓140 1↑", "0↓50 1↑"])
        await box.close()
    }

    /// 两根手指、通道卡着：一根拖出去又回来，另一根一路往外。留着的报告里两根都离开过原地；份数不随移动的
    /// 下数涨。
    func testWithTwoFingersEachOnesDepartureSurvives() async throws {
        let (box, link) = try await stalledBox()
        await EventBoxWire.touch(.began, 0, x: 0.25, via: box)
        try await eventually("头一份卡在发送里") { await box.pendingCount == 0 }
        await EventBoxWire.touch(.began, 1, x: 0.75, via: box)
        for step in 1...20 {
            await EventBoxWire.touch(.moved, 0, x: 0.25 + Double(step) / 100, via: box)
            await EventBoxWire.touch(.moved, 1, x: 0.75 - Double(step) / 200, via: box)
        }
        for step in (0..<20).reversed() {
            await EventBoxWire.touch(.moved, 0, x: 0.25 + Double(step) / 100, via: box)
            await EventBoxWire.touch(.moved, 1, x: 0.65 - Double(20 - step) / 200, via: box)
        }
        await EventBoxWire.touch(.ended, 0, x: 0.25, via: box)
        await EventBoxWire.touch(.ended, 1, x: 0.55, via: box)
        link.release()
        try await eventually("都抬起了") { (try? EventBoxWire.words(on: link).last) == "0↑ 1↑" }
        XCTAssertEqual(
            try EventBoxWire.words(on: link),
            ["0↓50 1↑", "0↓50 1↓150", "0↓90 1↓130", "0↓50 1↓110", "0↑ 1↓110", "0↑ 1↑"],
            "八十下移动留两份：0 号拖得最远的那一下，和两根最新的位置")
        await box.close()
    }
}

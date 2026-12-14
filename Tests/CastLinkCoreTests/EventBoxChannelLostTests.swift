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

/// 事件通道**没了**（新的一通顶上来、旧通道先被摘掉；手机关了事件连接；写不出去断了）之后再挂上一条，和旧的
/// 那条还挂着就被顶掉（`EventBoxHandoverTests`）是一个规矩：通道没了的那一刻还按着的手指作废——它之后的拖动、
/// 抬起都不理，到重新按下才再算。这一通还在的（断的只是事件连接），手机在那条通道上见过手指按着的话，下一条
/// 通道上先说一声「都抬起了」；这一通不在了的不说——手机那头这一通的触控设备跟着没了，下一通从头算。
///
/// 出过的事：通道没了的时候手指的账整个清掉，还按着的那根接着一动，就被当成新按下的一指排进队里，下一条通道
/// 挂上时发给手机——凭空按在半路上的一指；随后它抬起，手机看到的是在那里点了一下。手机重拨（新的一通顶上来）
/// 走的正是这条路：先摘旧通道，新的事件连接随后才到。
final class EventBoxChannelLostTests: XCTestCase {
    private var cipher: HAPSecureSession { EventBoxWire.cipher }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func settled(_ box: EventBox, _ what: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !(await box.touchWritesAreSettled) {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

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

    /// 第一通的通道上一根手指按下、发到了手机。
    private func boxWithAFingerTheFirstCallSaw() async throws -> (
        box: EventBox, old: EventLink, generation: Int
    ) {
        let box = EventBox()
        let old = EventLink()
        let attached = await box.attach(transport: old, cipher: cipher, call: 1)
        let generation = try XCTUnwrap(attached)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { old.sent.count == 2 }
        try await settled(box, "按下那一份记成写成了")
        return (box, old, generation)
    }

    // MARK: 还按着的手指作废

    /// 新的一通顶上来（旧通道先摘掉），手指接着拖、抬起，新一通的事件连接随后才到：那半截拖动和抬手不发。
    func testAFingerHeldWhenTheNextCallTookOverIsNotReplayedOnItsChannel() async throws {
        let (box, _, _) = try await boxWithAFingerTheFirstCallSaw()
        await box.callTookOver(2)
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 2)
        await mark("after", via: box)
        try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(
            try words(on: new).filter { $0.contains("↓") }, [], "通道没了的时候还按着的那一根：之后的拖动不当成新按下的一指")
        await box.close()
    }

    /// 手机关了事件连接（读到头了）：还按着的那一根到它抬起为止都不理，重新按下的照常算。
    func testAFingerHeldWhenThePhoneClosedTheChannelIsIgnoredUntilItPressesAgain() async throws {
        let (box, _, generation) = try await boxWithAFingerTheFirstCallSaw()
        await box.channelEnded(generation: generation)
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)
        await touch(.began, 0, x: 0.75, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        try await eventually("新通道上该发的发完了") { new.sent.count == 3 }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑", "0↓150 1↑"], "先说都抬起了；半截拖动不发；重新按下的照常发")
        await box.close()
    }

    /// 按下的那一份排着还没交给写任务（前面一条卡在发送里），通道断了：手机没见过它，下一条通道上什么都不说；
    /// 这一下整个不算，重新按下的照常。
    func testAPressThePhoneNeverSawIsVoidAfterTheChannelBroke() async throws {
        let box = EventBox()
        let old = EventLink(stallsAfterOpening: true)
        await box.attach(transport: old, cipher: cipher)
        try await eventually("开场发出去了") { old.sent.count == 1 }
        await mark("stuck", via: box)
        try await queued(0, in: box, "那一条卡在发送里")
        await touch(.began, 0, x: 0.25, via: box)
        // 连接断了：卡着的那一下报错，通道摘掉。
        await old.close()
        try await queued(0, in: box, "通道摘掉了，排着的清了")
        await touch(.moved, 0, x: 0.5, via: box)
        await touch(.ended, 0, x: 0.5, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        await mark("after", via: box)
        try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(try words(on: new), ["after"], "手机没见过那一下：不说什么，半截的也不发")

        await touch(.began, 0, x: 0.1, via: box)
        try await eventually("重新按下的照常发") { (try? self.words(on: new).last) == "0↓20 1↑" }
        await box.close()
    }

    // MARK: 已经摘掉的通道晚到的「到头了」

    /// 这一通结束了、通道摘掉了；它那条事件连接的读循环随后才读到头，又来说一遍「到头了」（接收端里每回都是
    /// 这个先后：摘通道时关连接，读的那一头被关醒）。这当中排进来等下一条通道的命令、按下的手指都留着——
    /// 出过：晚到的那一遍又摘了一次，把排着的清掉了。
    func testALateEndOfAChannelAlreadyTakenDownLeavesWhatWasQueuedSince() async throws {
        let box = EventBox()
        let old = EventLink()
        let attached = await box.attach(transport: old, cipher: cipher, call: 1)
        let generation = try XCTUnwrap(attached)
        try await eventually("开场发出去了") { old.sent.count == 1 }
        await box.callEnded(1)
        await mark("queued", via: box)
        await touch(.began, 0, x: 0.25, via: box)
        await box.channelEnded(generation: generation)
        await touch(.moved, 0, x: 0.5, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 2)
        try await eventually("新通道上该发的发完了") { new.sent.count == 4 }
        XCTAssertEqual(try words(on: new), ["queued", "0↓50 1↑", "0↓100 1↑"], "排着等下一条通道的：一条不少")
        await box.close()
    }

    // MARK: 这一通还在：下一条通道上说一声「都抬起了」

    /// 手机在断了的那条事件连接上见过手指按着，这一通还在：它重连事件口时先听到一声「都抬起了」，只说一次。
    func testTheNextChannelOfTheSameCallHearsTheFingersAreUp() async throws {
        let (box, _, generation) = try await boxWithAFingerTheFirstCallSaw()
        await box.channelEnded(generation: generation)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 1)
        try await eventually("新通道上说了一声") { new.sent.count == 2 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(try words(on: new), ["0↑ 1↑"], "不说的话手机那头一直当它按着")
        await box.close()
    }

    /// 按下的那一份正卡在发送里的当口通道断了：它到没到手机说不准，照到了办——下一条通道上说一声。
    func testAPressStuckInTheWriteWhenTheChannelBrokeIsReleasedOnTheNextOne() async throws {
        let box = EventBox()
        let old = EventLink(stallsAfterOpening: true)
        await box.attach(transport: old, cipher: cipher)
        try await eventually("开场发出去了") { old.sent.count == 1 }
        await touch(.began, 0, x: 0.25, via: box)
        try await queued(0, in: box, "按下的那一份卡在发送里")
        await old.close()
        // 卡着的那一下报错、通道摘掉了（写任务手上不再有东西）。
        try await settled(box, "断了的那条摘掉了")

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        await mark("after", via: box)
        try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑", "after"], "卡着的那一下可能到了手机：先说都抬起了，只说一次")
        await box.close()
    }

    /// 换通道时该说的那一声还卡在新通道的发送里，新通道断了（这一通还在）：手机看到的多半还是按着，再下一条上
    /// 还得说——这时「手机最后看到的」已经清了，正写着的那一份说的又是「都抬起」，只有欠着的这一笔记着。
    func testTheAllUpStuckOnAChannelThatBrokeIsSaidOnTheNextOne() async throws {
        let (box, _, _) = try await boxWithAFingerTheFirstCallSaw()
        let second = EventLink(stallsAfterOpening: true)
        await box.attach(transport: second, cipher: cipher, call: 1)
        try await eventually("第二条上开场发了") { second.sent.count == 1 }
        try await queued(0, in: box, "那一声卡在发送里")
        await second.close()
        try await settled(box, "断了的那条摘掉了")

        let third = EventLink()
        await box.attach(transport: third, cipher: cipher, call: 1)
        await mark("after", via: box)
        try await eventually("第三条上后来的那一条发了") { (try? self.words(on: third).last) == "after" }
        XCTAssertEqual(try words(on: third), ["0↑ 1↑", "after"])
        await box.close()
    }

    /// 抬手已经写到了手机，事件连接才断的：下一条通道上不多说。
    func testNothingIsSaidOnTheNextChannelWhenTheLiftHadReachedThePhone() async throws {
        let (box, old, generation) = try await boxWithAFingerTheFirstCallSaw()
        await touch(.ended, 0, x: 0.25, via: box)
        try await eventually("抬手发到了手机") { old.sent.count == 3 }
        try await settled(box, "抬手那一份记成写成了")
        await box.channelEnded(generation: generation)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 1)
        await mark("after", via: box)
        try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(try words(on: new), ["after"])
        await box.close()
    }

    /// 两根都按着的时候事件连接断了：下一条通道上说一次「都抬起了」；断了之后才按下的另一根手指照常算，排在
    /// 那一声后面。
    func testAFingerPressedAfterTheChannelWentAwayIsCarriedBehindTheAllUp() async throws {
        let (box, old, generation) = try await boxWithAFingerTheFirstCallSaw()
        await touch(.began, 1, x: 0.75, via: box)
        try await eventually("第二根也发到了手机") { old.sent.count == 3 }
        try await settled(box, "记成写成了")
        await box.channelEnded(generation: generation)
        await touch(.ended, 1, x: 0.75, via: box)
        await touch(.began, 1, x: 0.5, via: box)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 1)
        try await eventually("新通道上该发的发完了") { new.sent.count == 3 }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑", "0↑ 1↓100"], "0 号还按着没抬：作废；1 号是抬起之后重新按下的")
        await box.close()
    }

    // MARK: 这一通不在了：不欠

    /// 这一通结束了 / 被新的一通顶掉了：手机那头这一通的触控设备跟着没了，下一通的通道上不说那一声。
    func testTheNextCallHearsNothingAboutTheFingersOfTheOneBefore() async throws {
        for takenOver in [false, true] {
            let (box, _, _) = try await boxWithAFingerTheFirstCallSaw()
            if takenOver { await box.callTookOver(2) } else { await box.callEnded(1) }

            let new = EventLink()
            await box.attach(transport: new, cipher: cipher, call: 2)
            await mark("after", via: box)
            try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
            XCTAssertEqual(try words(on: new), ["after"], takenOver ? "被新的一通顶掉" : "这一通结束了")
            await box.close()
        }
    }

    /// 手机挂断时事件连接先读到头、控制连接随后才到头：先记上的那一声到这一通结束时勾掉，下一通听到的和
    /// 「控制连接先到头」一样——什么都没有。
    func testTheAllUpOwedWithinACallIsDroppedWhenThatCallEnds() async throws {
        let (box, _, generation) = try await boxWithAFingerTheFirstCallSaw()
        await box.channelEnded(generation: generation)
        await box.callEnded(1)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 2)
        await mark("after", via: box)
        try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(try words(on: new), ["after"])
        await box.close()
    }

    /// 上一通晚到的「结束了」（新一通的事件连接已经断过一回、正等它重连）：欠新一通的那一声不归它勾。
    func testALateEndOfAnOlderCallDoesNotDropWhatIsOwedToTheNewerOne() async throws {
        let box = EventBox()
        let link = EventLink()
        let attached = await box.attach(transport: link, cipher: cipher, call: 2)
        let generation = try XCTUnwrap(attached)
        await touch(.began, 0, x: 0.25, via: box)
        try await eventually("按下发到了手机") { link.sent.count == 2 }
        try await settled(box, "按下那一份记成写成了")
        await box.channelEnded(generation: generation)
        await box.callEnded(1)

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher, call: 2)
        try await eventually("新通道上说了一声") { new.sent.count == 2 }
        XCTAssertEqual(try words(on: new), ["0↑ 1↑"])
        await box.close()
    }

    /// 换通道时欠着的那一声还卡在发送里就喊停了：再开之后也不说。
    func testWhatWasStillOwedAfterASwapIsDroppedAtAStop() async throws {
        let (box, _, _) = try await boxWithAFingerTheFirstCallSaw()
        let second = EventLink(stallsAfterOpening: true)
        await box.attach(transport: second, cipher: cipher, call: 1)
        try await eventually("第二条上开场发了") { second.sent.count == 1 }
        try await queued(0, in: box, "那一声卡在发送里")
        await box.close()
        await box.open()

        let third = EventLink()
        await box.attach(transport: third, cipher: cipher)
        await mark("after", via: box)
        try await eventually("再开之后的那一条发了") { (try? self.words(on: third).last) == "after" }
        XCTAssertEqual(try words(on: third), ["after"])
        await box.close()
    }

    /// 喊停再开不是一回事（整个接收端收了，下一次是新的一场）：不欠那一声。
    func testAStopAndRestartOwesNothing() async throws {
        let (box, _, _) = try await boxWithAFingerTheFirstCallSaw()
        await box.close()
        await box.open()

        let new = EventLink()
        await box.attach(transport: new, cipher: cipher)
        await mark("after", via: box)
        try await eventually("新通道上后来的那一条发了") { (try? self.words(on: new).last) == "after" }
        XCTAssertEqual(try words(on: new), ["after"])
        await box.close()
    }
}

import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 这里的几台车。我的车握手里报的编号和它的身份对上过；原来的地址上现在答话的是别人的车。
private enum Cars {
    static let address = "192.168.43.1:10930"
    static let mine = DiscoveredPeer(
        id: address, name: "我的车", sinkID: HeldSink.sinkID, identity: "HU-MINE")
    /// 原来的地址上一行没有编号的（没人宣告、试连到的）。
    static let unnamed = DiscoveredPeer(
        id: address, name: "192.168.43.1", sinkID: HeldSink.sinkID, origin: .probed)
    static let theirs = "HU-THEIRS"
}

/// 说了要投的是哪一台（经蓝牙替它去要、车机答「网已经通了」回来开投），握上手报的却是别的编号：那是另一台，
/// 当场拆掉，它一帧画面都不该收到。
///
/// 清单里宣告着别的编号的行早就不投（`NetworkAlreadyUpForANamedCarTests`）。漏的是连之前看不出来的两种：
/// - 清单里那一行**没有编号**（没人宣告、试连到的）——可能是它，握上手才知道；
/// - 那一行宣告的是它的编号，可那是它留下的旧宣告，那个地址上已经换了一台。
/// 出过的事：这两种选中那一行之后照平常开投，握手里报什么都不核，别人的车收到了画面。
///
/// 只对握手里的编号和身份**对上过**的车机这样认（各家车机这两串是不是同一串不一定，这一台自己对上过才作数）。
/// 用户起头的那一回，拆掉之后接着等它（不出失败卡、不自动再试、不回头找蓝牙）。
final class TheCarThatAnswersIsNotTheOneNamedTests: XCTestCase {
    private final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        var all: [String] { lock.withLock { said } }
        func add(_ what: String) { lock.withLock { said.append(what) } }
    }

    /// 我的车用过、握手里的编号对上过、名下记着蓝牙记号、没存着热点，手机不在它的网上：点它走的是经蓝牙去要。
    /// 开始找的时候网络上一台都没有。
    private struct Rig: Sendable {
        let world = World()
        let sink = HeldSink(announcing: Cars.mine)
        let asks = Asks()
        let controller: CastController
        let key = ReceiverInterfaceSize.key(for: Cars.mine)

        init() throws {
            sink.leaveTheNetwork()
            RememberedCars(store: world.store).used(
                Cars.mine, at: Date(timeIntervalSince1970: 1_800_000_000), identityHeardInHandshake: true)
            ReceiverMemory(store: world.store).remember(Cars.mine)
            world.store.set(
                try JSONEncoder().encode(BluetoothCarMarks(device: "sha256:aaaa0000")),
                forKey: BluetoothCarConnector.marksKeyPrefix + key)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
            environment.allowsBluetoothCast = true
            environment.carListProtocols = [HeldSink.sinkID]
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false },
                askCar: { [asks] in asks.add("asked") },
                stopAsking: { [asks] in asks.add("stop") },
                aim: { _ in })
            controller = CastController(environment)
        }

        /// 点我的车（经蓝牙去要），蓝牙那一头办到了交接；这时 `row` 出现在清单里，车机说「网已经通了」。
        /// 握手里答话的那一台报 `saying`。
        func theCarSaysTheNetworkIsUp(withListed row: DiscoveredPeer, saying identity: String) async throws {
            await controller.startDiscovery()
            await controller.cast(toCar: key)
            XCTAssertEqual(asks.all, ["asked"], "前提：替我的车要着")
            await controller.bluetoothConnection(.working(.handing))
            sink.report(.appeared(row))
            let controller = self.controller
            try await waitUntil("那一行出现在清单里") {
                await controller.snapshot.receivers.rows.map(\.peer) == [row]
            }
            sink.sayIdentity(identity)
            let answer = await controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
            XCTAssertEqual(answer, .taken, "前提：那一行可能是它，接了")
        }

        var ends: [[String: String]] {
            world.notes.notes(about: "cast.end").map { note in
                var fields: [String: String] = [:]
                for name in ["cause", "why", "frames"] { fields[name] = note[name] }
                return fields
            }
        }

        /// 握上手不是它：拆掉了，那一台一帧没收到，不算失败，接着等我的车。
        func assertTheOtherCarGotNothing(file: StaticString = #filePath, line: UInt = #line) async throws {
            let (sink, controller) = (self.sink, self.controller)
            // 拆掉在前、控制器收场（记一笔、接着等）在后：等到「正等着」再看，那时这一次的账都记完了。
            try await waitUntil("握上手不是它：拆掉了，接着等", timeoutSeconds: 10, file: file, line: line) {
                let waiting = await controller.snapshot.awaitedReceiver?.state == .waiting
                return sink.teardowns == 1 && waiting
            }
            for _ in 0..<200 { await Task.yield() }
            XCTAssertEqual(sink.connects, 1, "只连过那一次", file: file, line: line)
            XCTAssertEqual(
                sink.videoFrames(inSession: 1).count, 0, "别人的车一帧画面都没收到", file: file, line: line)
            XCTAssertEqual(
                ends, [["cause": "withdrawn", "why": "another_receiver", "frames": "0"]],
                "记的是「撤回：答话的是另一台」", file: file, line: line)
            let after = await controller.snapshot
            XCTAssertNil(after.session, file: file, line: line)
            XCTAssertNil(after.lastEnding, "不出失败卡", file: file, line: line)
            XCTAssertEqual(after.awaitedReceiver?.state, .waiting, "接着等我的车", file: file, line: line)
            XCTAssertEqual(
                after.awaitedReceiver?.peer.identity, Cars.mine.identity, file: file, line: line)
            XCTAssertEqual(asks.all, ["asked"], "不回头再找蓝牙", file: file, line: line)
            XCTAssertEqual(
                RememberedCars(store: world.store).all().map(\.identity), [Cars.mine.identity],
                "没把别人的车记成用过的", file: file, line: line)
        }
    }

    /// 清单里那一行没有编号，握上手报的是别人的编号。
    func testAnotherCarAnsweringOnTheUnnamedRowGetsNoPicture() async throws {
        let rig = try Rig()
        try await rig.theCarSaysTheNetworkIsUp(withListed: Cars.unnamed, saying: Cars.theirs)
        try await rig.assertTheOtherCarGotNothing()
        await rig.controller.stopWaitingForReceiver()
        await rig.controller.stopDiscovery()
    }

    /// 清单里那一行宣告的是我的车的编号（它留下的旧宣告），握上手报的是别人的编号。
    func testAnotherCarAnsweringBehindMyCarsOldAnnouncementGetsNoPicture() async throws {
        let rig = try Rig()
        try await rig.theCarSaysTheNetworkIsUp(withListed: Cars.mine, saying: Cars.theirs)
        try await rig.assertTheOtherCarGotNothing()
        await rig.controller.stopWaitingForReceiver()
        await rig.controller.stopDiscovery()
    }

    /// 那一行没有编号，握上手报的就是我的车的编号：照常投，画面到它那里。
    func testMyCarAnsweringOnTheUnnamedRowIsCastAsUsual() async throws {
        let rig = try Rig()
        try await rig.theCarSaysTheNetworkIsUp(withListed: Cars.unnamed, saying: Cars.mine.identity ?? "")
        let (world, sink, controller) = (rig.world, rig.sink, rig.controller)
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        for index in 0..<3 { try await world.emitFrame(index) }
        try await waitUntil("三帧都到了我的车") { sink.videoFrames(inSession: 1).count == 3 }
        let streaming = await controller.snapshot
        XCTAssertTrue(isStreaming(streaming))
        XCTAssertNil(streaming.awaitedReceiver)
        XCTAssertEqual(sink.teardowns, 0)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }
}

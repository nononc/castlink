import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 等一台「对上过」的车机时，清单里来来去去、用户点来点去、钟往前走，这些事随便排着来：照固定的种子排，
/// 每一遍都是同一串。不管怎么排，这几条都得成立：
/// - 握手里报的是别的编号的那几条会话（不管连的是那一行没有编号的，还是宣告着我的车的编号的那一行），一帧
///   画面都没收到；
/// - 「上次用的」始终是我的车，没被记成别人的；
/// - 不留失败卡片、不排自动再试（这里没有一步是连不上、掉线）；
/// - 报别的编号被握手的回数，不超过开始等它的回数的两倍（一次等待里每一行最多握一次，这里一共两行）；
/// - 最后都停下来，没有留着的会话、没有还等着的。
final class AwaitedCarRandomWalkTests: XCTestCase {
    private enum Cars {
        static let address = "192.168.43.1:10930"
        static let mine = DiscoveredPeer(
            id: address, name: "我的车", sinkID: HeldSink.sinkID, identity: "HU-MINE")
        static let mineMoved = DiscoveredPeer(
            id: "192.168.43.91:10930", name: "我的车", sinkID: HeldSink.sinkID, identity: "HU-MINE")
        static let unnamed = DiscoveredPeer(
            id: address, name: "192.168.43.1", sinkID: HeldSink.sinkID, origin: .probed)
        static let theirs = "HU-THEIRS"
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

    private func settle(_ controller: CastController) async {
        for _ in 0..<200 { await Task.yield() }
        for _ in 0..<20 { _ = await controller.intentsSoFar }
    }

    func testWhateverTheOrderNoPictureReachesAnUnnamedCarThatSaidItIsAnother() async throws {
        for seed in 1...16 {
            try await walk(seed: UInt64(seed), steps: 36)
        }
    }

    private func walk(seed: UInt64, steps: Int) async throws {
        let world = World()
        let sink = HeldSink(announcing: Cars.mine)
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        environment.carListProtocols = [HeldSink.sinkID]
        let controller = CastController(environment)

        // 先投成一次（握手里报的就是它的编号）：从此我的车是对上过的。再停掉、下线。
        sink.sayIdentity(Cars.mine.identity)
        await controller.startDiscovery()
        try await waitUntil("我的车出现在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }
        sink.report(.disappeared(id: Cars.address))
        try await waitUntil("我的车下线了") { await controller.snapshot.receivers.rows.isEmpty }

        var dice = Dice(state: seed)
        var trail: [String] = []
        var waitsBegun = 0
        var frame = 1
        for _ in 0..<steps {
            switch dice.below(12) {
            case 0, 1:
                trail.append("等它")
                waitsBegun += 1
                await controller.castWhenListed(Cars.mine)
            case 2, 3:
                trail.append("那一行出现·报别的")
                sink.sayIdentity(Cars.theirs)
                sink.report(.appeared(Cars.unnamed))
            case 4:
                trail.append("那一行出现·报我的")
                sink.sayIdentity(Cars.mine.identity)
                sink.report(.appeared(Cars.unnamed))
            case 5:
                trail.append("那一行下线")
                sink.report(.disappeared(id: Cars.address))
            case 6:
                // 一半的时候那个地址上答话的其实是另一台（宣告是我的车留下的旧的）。
                let stale = dice.below(2) == 0
                trail.append(stale ? "换地址宣告·答话的是别的" : "我的车换地址宣告")
                sink.sayIdentity(stale ? Cars.theirs : Cars.mine.identity)
                sink.report(.appeared(Cars.mineMoved))
            case 7:
                trail.append("换地址的下线")
                sink.report(.disappeared(id: Cars.mineMoved.id))
            case 8:
                trail.append("不等了")
                await controller.stopWaitingForReceiver()
            case 9:
                trail.append("停止")
                await controller.stopCasting()
            case 10:
                let seconds = 1 + dice.below(25)
                trail.append("过\(seconds)秒")
                world.clock.advance(by: .seconds(Int64(seconds)))
            default:
                trail.append("出一帧")
                if world.captures.latestSource?.isStarted == true {
                    world.captures.latestCapture?.emit(ptsNanos: Int64(frame) * 33_333_333)
                    frame += 1
                }
            }
            await settle(controller)
            let snapshot = await controller.snapshot
            let soFar = "种子 \(seed)，走到：\(trail.joined(separator: " → "))"
            XCTAssertEqual(snapshot.lastReceiver?.identity, Cars.mine.identity, "上次用的被记成了别的。\(soFar)")
            XCTAssertNotEqual(snapshot.session?.peer.identity, Cars.theirs, "这一次投屏被认成了别人的车。\(soFar)")
            XCTAssertNil(snapshot.lastFailure, "留下了失败卡片。\(soFar)")
            XCTAssertNil(snapshot.autoRetry, "排上了自动再试。\(soFar)")
            try check(sink, waitsBegun: waitsBegun, soFar)
        }

        // 收场：都停下来。
        await controller.stopCasting()
        await controller.stopWaitingForReceiver()
        await settle(controller)
        let soFar = "种子 \(seed)，走完：\(trail.joined(separator: " → "))"
        try await waitUntil("都拆完了。\(soFar)") { sink.teardowns == sink.connects }
        let last = await controller.snapshot
        XCTAssertNil(last.session, soFar)
        XCTAssertNil(last.awaitedReceiver, soFar)
        try check(sink, waitsBegun: waitsBegun, soFar)
        await controller.stopDiscovery()
    }

    /// 清单里可能是我的车的不止一行：它原来的地址上一行没有编号的、或者宣告着它的编号的，另两个地址上各一条
    /// 宣告着它的编号的；各个地址上答话的是谁随时换（宣告是旧的、那里已经换了一台）。不管怎么排：
    /// - 报别的编号的那几条会话一帧画面都没收到，「上次用的」始终是我的车；
    /// - 清单里的行、车机表里的项，标识不重复；
    /// - **不干等**：正等着它，清单里有一行可能是它、那个地址上答话的正是它、这一次等待里没在那一行上握到过
    ///   别人——这时它该已经去投那一行了，不该还只是等着。出过：旧的那条宣告排在前面，握到过别人之后每一回
    ///   还是只看那一行，后面真的那一行轮不到，一直等到点。
    func testWhicheverRowIsStaleTheRealCarIsNotLeftWaiting() async throws {
        for seed in 1...24 {
            try await walkAmongSeveralRows(seed: UInt64(seed), steps: 40)
        }
    }

    private enum Rows {
        static let original = Cars.address
        static let second = "192.168.43.91:10930"
        static let third = "192.168.43.20:10930"
        static let addresses = [original, second, third]
        static func announced(at address: String) -> DiscoveredPeer {
            DiscoveredPeer(id: address, name: "我的车", sinkID: HeldSink.sinkID, identity: "HU-MINE")
        }
        static func key(_ peer: DiscoveredPeer) -> String { "\(peer.id)|\(peer.identity ?? "")" }
    }

    private func walkAmongSeveralRows(seed: UInt64, steps: Int) async throws {
        let world = World()
        let sink = HeldSink(announcing: Cars.mine)
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        environment.carListProtocols = [HeldSink.sinkID]
        let controller = CastController(environment)

        // 先投成一次（握手里报的就是它的编号）：从此我的车是对上过的。再停掉、下线。
        sink.sayIdentity(Cars.mine.identity)
        await controller.startDiscovery()
        try await waitUntil("我的车出现在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }
        sink.report(.disappeared(id: Cars.address))
        try await waitUntil("我的车下线了") { await controller.snapshot.receivers.rows.isEmpty }

        var dice = Dice(state: seed &* 7919)
        var trail: [String] = []
        var frame = 1
        // 各个地址上此刻答话的是谁；这一次等待里握到过别人的那几行；看过的会话数到第几条。
        var answers: [String: String] = [:]
        for address in Rows.addresses {
            answers[address] = "HU-MINE"
            sink.sayIdentity("HU-MINE", at: address)
        }
        var rejected: Set<String> = []
        var sessionsSeen = sink.connects
        for _ in 0..<steps {
            switch dice.below(14) {
            case 0, 1:
                trail.append("等它")
                let before = await controller.snapshot
                // 这会儿没在等、也没在投：新的一次等待，握到过别人的那几行从头记。
                if before.session == nil, before.awaitedReceiver?.state != .waiting { rejected = [] }
                await controller.castWhenListed(Cars.mine)
            case 2:
                trail.append("原地址·没有编号的一行")
                sink.report(.appeared(Cars.unnamed))
            case 3, 4, 5:
                let address = Rows.addresses[dice.below(3)]
                trail.append("\(address)·宣告着它的编号")
                sink.report(.appeared(Rows.announced(at: address)))
            case 6:
                let address = Rows.addresses[dice.below(3)]
                trail.append("\(address)·下线")
                sink.report(.disappeared(id: address))
            case 7, 8:
                let address = Rows.addresses[dice.below(3)]
                let now = answers[address] == "HU-MINE" ? Cars.theirs : "HU-MINE"
                answers[address] = now
                sink.sayIdentity(now, at: address)
                trail.append("\(address)·答话的换成\(now == "HU-MINE" ? "我的车" : "别的")")
            case 9:
                trail.append("不等了")
                await controller.stopWaitingForReceiver()
            case 10:
                trail.append("停止")
                await controller.stopCasting()
            case 11:
                let seconds = 1 + dice.below(25)
                trail.append("过\(seconds)秒")
                world.clock.advance(by: .seconds(Int64(seconds)))
            default:
                trail.append("出一帧")
                if world.captures.latestSource?.isStarted == true {
                    world.captures.latestCapture?.emit(ptsNanos: Int64(frame) * 33_333_333)
                    frame += 1
                }
            }
            await settle(controller)
            let soFar = "种子 \(seed)，走到：\(trail.joined(separator: " → "))"
            // 新建的会话里报别的编号的：记下是哪一行；一帧都不该收到。
            while sessionsSeen < sink.connects {
                sessionsSeen += 1
                guard let made = sink.made(session: sessionsSeen), made.identity == Cars.theirs else {
                    continue
                }
                rejected.insert(Rows.key(made.target))
            }
            for number in 1...max(1, sink.connects) {
                guard let made = sink.made(session: number), made.identity == Cars.theirs else { continue }
                XCTAssertEqual(
                    sink.videoFrames(inSession: number).count, 0,
                    "第 \(number) 条会话（连的是 \(made.target.id)）是别人的车，却收到了画面。\(soFar)")
            }
            let snapshot = await controller.snapshot
            XCTAssertEqual(snapshot.lastReceiver?.identity, Cars.mine.identity, "上次用的被记成了别的。\(soFar)")
            let rows = snapshot.receivers.rows
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "清单里有两行同一个标识。\(soFar)")
            XCTAssertEqual(Set(snapshot.cars.map(\.id)).count, snapshot.cars.count, "车机表里有两项同一个标识。\(soFar)")
            guard snapshot.session == nil, snapshot.awaitedReceiver?.state == .waiting else { continue }
            for row in rows.map(\.peer) {
                let mightBeIt = row.identity == nil ? row.id == Rows.original : row.identity == "HU-MINE"
                guard mightBeIt, answers[row.id] == "HU-MINE", !rejected.contains(Rows.key(row)) else {
                    continue
                }
                XCTFail("清单里 \(row.id) 那一行就是它、没握到过别人，却还只是等着。\(soFar)")
            }
        }

        await controller.stopCasting()
        await controller.stopWaitingForReceiver()
        await settle(controller)
        let soFar = "种子 \(seed)，走完：\(trail.joined(separator: " → "))"
        try await waitUntil("都拆完了。\(soFar)") { sink.teardowns == sink.connects }
        let last = await controller.snapshot
        XCTAssertNil(last.session, soFar)
        XCTAssertNil(last.awaitedReceiver, soFar)
        await controller.stopDiscovery()
    }

    /// 握手里报别的编号的那几条会话：一帧都没收到；回数不超过开始等的回数的两倍（每一行一次等待里最多一次）。
    private func check(_ sink: HeldSink, waitsBegun: Int, _ soFar: String) throws {
        var strangers = 0
        for number in 1...max(1, sink.connects) {
            guard let made = sink.made(session: number), made.identity == Cars.theirs else { continue }
            strangers += 1
            XCTAssertEqual(
                sink.videoFrames(inSession: number).count, 0,
                "第 \(number) 条会话（连的是 \(made.target.id)）是别人的车，却收到了画面。\(soFar)")
        }
        XCTAssertLessThanOrEqual(strangers, 2 * waitsBegun, "一次等待里同一行被握了不止一次手。\(soFar)")
    }
}

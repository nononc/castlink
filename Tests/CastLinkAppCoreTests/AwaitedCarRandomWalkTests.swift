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

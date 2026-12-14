import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「在后台开始投屏」（不打开 App 的那个操作）办事时，控制器照前台的规矩办——App 其实在后台。这一回到头了
/// （没有可办的、到了时限、被停了）而没有投屏在走，控制器就不再当自己在前台：找接收端停掉，之后别的车机出现
/// 也不自己去投。
///
/// 出过的事：上次用的那一台删掉之后运行这个操作，答「没有车机」，可控制器还当自己在前台、发现还开着——另一台
/// 用过的车机一出现就自动投了上去，保活收了又点起来，手机在口袋里投着一台没人要投的车。
final class BackgroundShortcutLeavesTheFrontTests: XCTestCase {
    private static let car = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "车机", sinkID: HeldSink.sinkID, identity: "HU-CAR")
    private static let other = DiscoveredPeer(
        id: "192.168.43.7:10930", name: "另一台", sinkID: HeldSink.sinkID, identity: "HU-OTHER")

    /// 被叫了哪几样记着的保活。
    private final class KeepAlive: CastKeepAlive, @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        var calls: [String] { lock.withLock { entries } }

        func castWillStart() async { lock.withLock { entries.append("willStart") } }
        func castDidEnd() async { lock.withLock { entries.append("didEnd") } }
        func appDidEnterBackgroundWhileCasting() async -> Bool {
            lock.withLock { entries.append("background") }
            return true
        }
        func appWillEnterForegroundWhileCasting() async { lock.withLock { entries.append("foreground") } }
    }

    /// 车机没在网络上报到时控制器没有别的路去够它（没接蓝牙那一套）：上次用的那一台不在，就是等它出现。
    private struct Rig: Sendable {
        let world = World(picturesLater: true)
        let sink = HeldSink(announcing: BackgroundShortcutLeavesTheFrontTests.car)
        let keepAlive = KeepAlive()
        let controller: CastController
        let key = ReceiverInterfaceSize.key(for: BackgroundShortcutLeavesTheFrontTests.car)

        init() {
            let captures = world.captures
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink],
                sources: [
                    SourceOption(id: TestScreenSource.sourceID, makeFor: { _ in captures.makeSource() })
                ],
                store: world.store)
            environment.carListProtocols = [HeldSink.sinkID]
            environment.keepAlive = keepAlive
            controller = CastController(environment)
        }

        var probes: [String] {
            world.notes.notes(about: "shortcut.probe").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        /// 此刻还开着几路「找接收端」。
        var discoveriesLive: Int { sink.discoveriesBegun - sink.discoveriesEnded }
        var keepAliveStarts: Int { keepAlive.calls.filter { $0 == "willStart" }.count }

        func castUntilStreamingThenStop(_ peer: DiscoveredPeer, frame: Int) async throws {
            let (controller, world) = (self.controller, self.world)
            let row = try unwrap(await controller.snapshot.receivers.rows.first { $0.peer == peer })
            let sources = world.captures.count
            await controller.cast(to: row)
            try await waitUntil("内容源起来了") {
                world.captures.count == sources + 1 && world.captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(frame)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
        }

        /// 两台都用过（先投另一台、再投车机：车机是上次用的），都是用户停的；之后两台都下线。
        func twoUsedCarsBothGoOffline() async throws {
            let controller = self.controller
            await controller.startDiscovery()
            sink.report(.appeared(BackgroundShortcutLeavesTheFrontTests.other))
            try await waitUntil("两台都在列表里") { await controller.snapshot.receivers.rows.count == 2 }
            try await castUntilStreamingThenStop(BackgroundShortcutLeavesTheFrontTests.other, frame: 0)
            try await castUntilStreamingThenStop(BackgroundShortcutLeavesTheFrontTests.car, frame: 1)
            let last = await controller.snapshot.lastReceiver
            XCTAssertEqual(last?.identity, "HU-CAR", "前提：车机是上次用的那一台")
            // 之后重新开始找，车机也不再报到（它真的不在）。
            sink.leaveTheNetwork()
            sink.report(.disappeared(id: BackgroundShortcutLeavesTheFrontTests.other.id))
            try await waitUntil("两台都下线了") { await controller.snapshot.receivers.rows.isEmpty }
        }

        /// 让出去好多轮，再到控制器那儿走几个来回：有不该来的东西的话，这会儿它就来了。
        func settle() async {
            for _ in 0..<200 { await Task.yield() }
            for _ in 0..<20 { _ = await controller.intentsSoFar }
        }

        /// 钟一格一格（保活每十秒问一次）往前走，每走一格等那一问记下来。
        func passProbeTicks(_ count: Int) async throws {
            for tick in 1...count {
                let before = probes.count
                world.clock.advance(by: CastController.shortcutProbeTick)
                try await waitUntil("第 \(tick) 格问过保活了") { probes.count > before }
            }
        }

        /// 另一台用过的车机这时候在网络上露面了。
        func theOtherCarShowsUp() async {
            sink.report(.appeared(BackgroundShortcutLeavesTheFrontTests.other))
            await settle()
        }
    }

    /// 上次用的那一台删掉了，这一回没有车机可投：答「没有车机」，先点起来的保活当场收掉——控制器也不再当自己在
    /// 前台，发现停了；另一台用过的车机随后出现，不自己去投，保活不再点起来。
    func testARunWithNoCarToCastDoesNotLeaveTheControllerActingInFront() async throws {
        let rig = Rig()
        try await rig.twoUsedCarsBothGoOffline()
        let deleted = await rig.controller.deleteCar(receiverKey: rig.key)
        XCTAssertTrue(deleted)
        await rig.controller.applicationDidEnterBackground()
        try await waitUntil("前提：退到后台、没在投，不找了") { rig.discoveriesLive == 0 }
        let (starts, keptAlive) = (rig.starts.count, rig.keepAliveStarts)

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .noCar)
        XCTAssertEqual(rig.probes.last, "state=released")

        // 取消发现任务当场作废了这一轮，但流的 onTermination 要等消费任务走到才回报。
        // 先报另一台出现，连收尾的间隙也要挡住；再核实发现和保活两边都确实停了。
        await rig.theOtherCarShowsUp()
        try await waitUntil("没有可办的：不留着一路发现在后台开着") { rig.discoveriesLive == 0 }
        try await waitUntil("这一回的保活启动和收尾都已送到") {
            rig.keepAliveStarts > keptAlive && rig.keepAlive.calls.last == "didEnd"
        }
        XCTAssertEqual(rig.starts.count, starts, "另一台出现了：不自己去投")
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertFalse(after.receivers.rows.contains { $0.peer == Self.other }, "不接收已取消的发现结果")
        XCTAssertEqual(rig.keepAliveStarts, keptAlive + 1, "保活只为这一回点过一次，没有再点起来")
    }

    /// 这一回等上次用的那一台等到了时限、没等到：到点保活收掉，控制器不再当自己在前台——发现停了，之后另一台
    /// 出现不自己去投。
    func testWhenTheRunsTimeIsUpWithNothingCastTheControllerLeavesTheFront() async throws {
        let rig = Rig()
        try await rig.twoUsedCarsBothGoOffline()
        await rig.controller.applicationDidEnterBackground()
        let starts = rig.starts.count

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .waiting)
        XCTAssertEqual(rig.discoveriesLive, 1, "这一回办着的时候照前台的规矩找车机")
        try await waitUntil("保活那一头办完了「要开始了」") { rig.probes.last == "state=ready" }
        let ticks = Int(CastController.shortcutProbeLimit.nanos / CastController.shortcutProbeTick.nanos)
        try await rig.passProbeTicks(ticks)
        try await waitUntil("到点：保活收了") { rig.probes.last == "state=done" }
        await rig.settle()
        XCTAssertEqual(rig.discoveriesLive, 0, "到点了、没有投屏：不再找")

        await rig.theOtherCarShowsUp()
        XCTAssertEqual(rig.starts.count, starts, "另一台出现了：不自己去投")
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
    }

    /// 这一回办着的当口人真的打开了 App：之后到了时限，照常在前台——发现接着开着，列表照常更新。
    func testOpeningTheAppDuringTheRunKeepsLookingForCarsAfterItsTimeIsUp() async throws {
        let rig = Rig()
        try await rig.twoUsedCarsBothGoOffline()
        await rig.controller.applicationDidEnterBackground()
        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .waiting)
        try await waitUntil("保活那一头办完了「要开始了」") { rig.probes.last == "state=ready" }

        await rig.controller.applicationWillEnterForeground()
        await rig.controller.stopWaitingForReceiver()
        let ticks = Int(CastController.shortcutProbeLimit.nanos / CastController.shortcutProbeTick.nanos)
        try await rig.passProbeTicks(ticks)
        try await waitUntil("到点：保活收了") { rig.probes.last == "state=done" }
        await rig.settle()
        XCTAssertEqual(rig.discoveriesLive, 1, "人在前台：发现照常开着")

        rig.sink.report(.appeared(Self.other))
        let controller = rig.controller
        try await waitUntil("另一台出现在列表里") {
            await controller.snapshot.receivers.rows.contains { $0.peer == Self.other }
        }
        await controller.stopCasting()
    }

    /// 这一回等到了车机、投上了：到了时限那一次投屏不动。之后它被停了（「快捷指令」里的停止，App 还在后台）：
    /// 控制器不再当自己在前台，发现停了。
    func testACastTheRunStartedGoesOnPastTheLimitAndTheFrontIsLeftWhenItEnds() async throws {
        let rig = Rig()
        try await rig.twoUsedCarsBothGoOffline()
        let controller = rig.controller
        await controller.applicationDidEnterBackground()

        let answer = await controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .waiting)
        let (world, sources) = (rig.world, rig.world.captures.count)
        rig.sink.comeOnline()
        try await waitUntil("车机出现了、开投，内容源起来了") {
            world.captures.count == sources + 1 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(2)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }

        world.clock.advance(by: CastController.shortcutProbeLimit)
        await rig.settle()
        let casting = await controller.snapshot
        XCTAssertTrue(isStreaming(casting), "到了时限：正投着的那一次不动")
        XCTAssertEqual(rig.discoveriesLive, 1, "正投着：发现留着（重连要靠它）")

        await controller.stopCasting()
        await rig.settle()
        XCTAssertEqual(rig.discoveriesLive, 0, "投屏收了、App 在后台：不再找")
    }
}

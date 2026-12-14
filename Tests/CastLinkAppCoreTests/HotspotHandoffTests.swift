import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 选中一台已保存的车机，从暂定接收端交接到新网络上的实际接收端。
final class HotspotHandoffTests: XCTestCase {
    private static let mine = DiscoveredPeer(
        id: "192.0.2.1:10930", name: "甲", sinkID: HeldSink.sinkID, identity: "A")
    private static let other = DiscoveredPeer(
        id: "192.0.2.2:10930", name: "乙", sinkID: HeldSink.sinkID, identity: "B")
    private static let hotspot = CarWiFiCredentials(networkName: "Example", password: "sample-only")

    private struct Rig: Sendable {
        let link = VirtualConnectivityMonitor(initial: .down)
        let sink = HeldSink(announcing: mine)
        let world: World
        let wifi = InMemoryCarWiFiStore()
        let bound = OneShotSignal()
        let controller: CastController

        init(
            keepAlive: (any CastKeepAlive)? = nil, confirmed: Bool = true, saved: Bool = true,
            reformats: Bool = true, configure: (inout CastEnvironment) -> Void = { _ in }
        ) {
            world = World(reformats: reformats, picturesLater: true, connectivity: link)
            sink.leaveTheNetwork()
            RememberedCars(store: world.store).used(
                mine, at: Date(timeIntervalSince1970: 1_800_000_000), identityHeardInHandshake: confirmed)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store,
                keepAlive: keepAlive)
            environment.carListProtocols = [sink.id]
            environment.allowsBluetoothCast = true
            environment.carWiFi = wifi
            environment.bluetoothCarLocated = { [bound] _ in bound.fire() }
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in saved }, askCar: {},
                savedHotspot: { _ in saved ? hotspot : nil })
            configure(&environment)
            controller = CastController(environment)
        }

        func start(bluetooth: Bool = false) async {
            await controller.startDiscovery()
            if bluetooth {
                await controller.castToCarHeardOverBluetooth(named: mine.name, wifi: hotspot, via: sink.id)
            } else {
                await controller.cast(toCar: ReceiverInterfaceSize.key(for: mine))
            }
        }

        func join(bluetooth: Bool = false) async throws {
            await start(bluetooth: bluetooth)
            try await phoneJoins()
        }

        func phoneJoins() async throws {
            try await waitUntil("编排器等网络") { await controller.snapshot.session?.phase == .waitingForLink }
            link.set(.up)
            try await waitUntil("热点连通，已在新网络重新开始发现") { sink.discoveriesBegun == 2 }
        }

        /// 等这条连接核对完。错车被撤回就不再送；误接的也真出一幅，看它交给了谁。
        func pictureIfAccepted(on number: Int) async throws {
            try await waitUntil("第 \(number) 条会话握手、核对结束") {
                let snapshot = await controller.snapshot
                if snapshot.awaitedReceiver != nil { return true }
                guard case .starting? = snapshot.session?.phase else { return false }
                return sink.connects == number && world.captures.latestSource?.isStarted == true
            }
            guard await controller.snapshot.awaitedReceiver == nil else { return }
            try await world.emitFrame(0)
            try await waitUntil("第 \(number) 条会话收到画面") {
                let state = await controller.snapshot
                return isStreaming(state) && !sink.videoFrames(inSession: number).isEmpty
            }
        }

        /// 与界面一样读已推送的快照。直接问 controller.snapshot 会重算清单，掩盖漏发。
        func published() async throws -> CastSnapshot {
            let latest = try await withTimeout("控制器最后发布的状态") {
                var updates = controller.snapshots.makeAsyncIterator()
                return await updates.next()
            }
            return try XCTUnwrap(latest)
        }

        func stop() async {
            await controller.stopCasting()
            await controller.stopDiscovery()
        }
    }

    func testSavedHotspotSkipsAnEarlierAnnouncementFromAnotherCar() async throws {
        for confirmed in [true, false] {
            let rig = Rig(confirmed: confirmed)
            try await rig.join()
            rig.sink.report(.appeared(Self.other))
            try await waitUntil("先看到乙") {
                await rig.controller.snapshot.receivers.rows.contains { $0.peer == Self.other }
            }
            rig.sink.comeOnline()
            try await waitUntil("选定接收端") { rig.sink.connects == 1 }
            XCTAssertEqual(rig.sink.connectTargets, [Self.mine], "不邀请同协议中先出现的另一台")
            await rig.stop()
        }
    }

    func testSavedHotspotChecksTheFirstHandshakeEvenOnAProvisionalRow() async throws {
        let unnumbered = DiscoveredPeer(
            id: Self.mine.id, name: "临时", sinkID: HeldSink.sinkID, origin: .probed)
        for row in [unnumbered, Self.mine] {
            let rig = Rig()
            try await rig.join()
            rig.sink.sayIdentity(Self.other.identity)
            rig.sink.report(.appeared(row))
            try await waitUntil("握手完成，或者发现不是甲并回到等待") {
                let state = await rig.controller.snapshot
                if case .starting? = state.session?.phase { return true }
                return state.awaitedReceiver != nil
            }
            let state = await rig.controller.snapshot
            XCTAssertEqual(rig.sink.teardowns, 1, "发现不是它应当在发帧前结束会话")
            XCTAssertEqual(state.awaitedReceiver?.peer.identity, Self.mine.identity)
            XCTAssertEqual(rig.sink.videoFrames(inSession: 1).count, 0)

            let back = DiscoveredPeer(
                id: "192.0.2.3:10930", name: Self.mine.name, sinkID: rig.sink.id, identity: Self.mine.identity
            )
            rig.sink.sayIdentity(Self.mine.identity)
            rig.sink.report(.appeared(back))
            try await waitUntil("甲在新地址回来，重新连上") {
                guard case .starting? = await rig.controller.snapshot.session?.phase else { return false }
                return rig.sink.connects == 2 && rig.world.captures.latestSource?.isStarted == true
            }
            try await rig.world.emitFrame(0)
            try await waitUntil("只有甲收到了画面") { rig.sink.videoFrames(inSession: 2).count == 1 }
            XCTAssertEqual(rig.sink.connectTargets, [row, back])
            await rig.stop()
        }
    }

    /// 点名要来的新热点：旧宣告可能已经过时。核对之前不能绑定蓝牙记号、写入热点。
    func testNamedBluetoothHandoffSavesOnlyAfterTheRightCarAnswers() async throws {
        for answering in [Self.other, Self.mine] {
            let rig = Rig(saved: false)
            await rig.start()
            await rig.controller.bluetoothConnection(.working(.handing))
            let answer = await rig.controller.castToCarHeardOverBluetooth(
                named: Self.mine.name, wifi: Self.hotspot, via: rig.sink.id)
            XCTAssertEqual(answer, .taken)
            try await rig.phoneJoins()
            rig.sink.holdConnects()
            rig.sink.sayIdentity(answering.identity)
            rig.sink.comeOnline()
            try await waitUntil("按甲的宣告去连，握手还没完成") { rig.sink.connectsBegun == 1 }
            XCTAssertFalse(rig.bound.isFired)
            rig.sink.releaseConnects()
            if answering == Self.other {
                try await waitUntil("答话的是乙，接着等甲") { await rig.controller.snapshot.awaitedReceiver != nil }
                XCTAssertFalse(rig.bound.isFired)
                let saved = await rig.wifi.summaries()
                XCTAssertTrue(saved.isEmpty)
            } else {
                try await waitUntil("握到了甲，出画面之前就记下热点") {
                    await rig.controller.snapshot.carWiFiSaves == 1
                }
                XCTAssertTrue(rig.bound.isFired)
                let saved = await rig.wifi.credentials(for: ReceiverInterfaceSize.key(for: Self.mine))
                XCTAssertEqual(saved, Self.hotspot)
            }
            await rig.stop()
        }
    }

    func testSavedHotspotDoesNotCompareIdentifiersThatWereNeverConfirmed() async throws {
        let rig = Rig(confirmed: false)
        try await rig.join()
        rig.sink.sayIdentity("a-different-namespace")
        rig.sink.comeOnline()
        try await waitUntil("没有核对过的编号不强行比较") {
            if case .starting? = await rig.controller.snapshot.session?.phase { return true }
            return false
        }
        XCTAssertEqual(rig.sink.teardowns, 0)
        await rig.stop()
    }

    /// 甲重连时改了布局，内容源换不了：控制器重开的第三条连接也必须先核对，不能把前一条的确认当作这一条的。
    func testFormatRestartChecksTheNewHandshakeBeforeSending() async throws {
        for (confirmed, answer) in [(true, Self.mine), (true, Self.other), (false, Self.other)] {
            let rig = Rig(confirmed: confirmed, reformats: false)
            try await rig.join()
            rig.sink.sayIdentity(Self.mine.identity)
            rig.sink.comeOnline()
            try await rig.pictureIfAccepted(on: 1)

            rig.sink.setFormat(.init(width: 1760, height: 720, fps: 30, videoCodec: .h264, hasAudio: false))
            let mark = rig.world.clock.scheduledCount
            rig.sink.dropSession()
            try await waitUntil("第一条已结束") { rig.sink.teardowns == 1 }
            rig.sink.holdTeardowns()
            defer { rig.sink.releaseTeardowns() }
            await rig.world.passTheBackoff(since: mark)
            try await waitUntil("第二条握到甲，换尺寸准备重开") { rig.sink.made(session: 2) != nil }
            rig.sink.sayIdentity(answer.identity)
            rig.sink.releaseTeardowns()
            try await rig.pictureIfAccepted(on: 3)

            XCTAssertEqual(rig.world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
            XCTAssertEqual(rig.sink.made(session: 3)?.identity, answer.identity)
            let snapshot = await rig.controller.snapshot
            if answer == Self.other {
                XCTAssertTrue(rig.sink.videoFrames(inSession: 3).isEmpty, "换布局重开也不能发给乙")
                XCTAssertEqual(snapshot.awaitedReceiver?.peer.identity, Self.mine.identity)
            } else {
                XCTAssertEqual(rig.sink.videoFrames(inSession: 3).count, 1)
                XCTAssertEqual(snapshot.cars.first?.activity, .session(.savedHotspot))
            }
            await rig.stop()
        }
    }

    private static let atTheSameAddress = DiscoveredPeer(
        id: mine.id, name: other.name, sinkID: mine.sinkID, identity: other.identity)

    func testAnUnnamedAnnouncementKeepsTheConfirmedCarOnReconnect() async throws {
        for origin in [DiscoveredPeer.Origin.announced, .probed] {
            let rig = Rig()
            try await rig.join()
            rig.sink.sayIdentity(Self.mine.identity)
            rig.sink.report(
                .appeared(.init(id: Self.mine.id, name: "临时", sinkID: rig.sink.id, origin: origin)))
            try await rig.pictureIfAccepted(on: 1)
            let casting = await rig.controller.snapshot
            XCTAssertEqual(casting.session?.peer.identity, Self.mine.identity)

            rig.sink.sayIdentity(nil)
            rig.sink.report(.updated(Self.atTheSameAddress))
            try await waitUntil("甲的地址改报乙") {
                await rig.controller.snapshot.receivers.rows.map(\.peer) == [Self.atTheSameAddress]
            }
            let mark = rig.world.clock.scheduledCount
            rig.sink.dropSession()
            await rig.world.passTheBackoff(since: mark)
            try await waitUntil("本轮重连已决定连还是等") {
                !rig.world.notes.notes(about: "cast.reconnect.held").isEmpty || rig.sink.connectsBegun > 1
            }
            XCTAssertEqual(rig.sink.connectsBegun, 1, "已确认是甲，不能再邀请同址乙")
            await rig.stop()
        }
    }

    func testAnAddressChangingDuringTheHandshakeOverridesASilentAnswer() async throws {
        let probed = DiscoveredPeer(id: Self.mine.id, name: "临时", sinkID: Self.mine.sinkID, origin: .probed)
        for row in [probed, Self.mine] {
            for latest in [Self.atTheSameAddress, Self.mine] {
                let rig = Rig()
                try await rig.join()
                rig.sink.holdConnects()
                defer { rig.sink.releaseConnects() }
                rig.sink.report(.appeared(row))
                try await waitUntil("握手在途") { rig.sink.connectsBegun == 1 }
                rig.sink.report(.updated(latest))
                try await waitUntil("握手返回前，已经看到最新宣告") {
                    await rig.controller.snapshot.receivers.rows.map(\.peer) == [latest]
                }
                rig.sink.releaseConnects()
                try await rig.pictureIfAccepted(on: 1)
                let snapshot = await rig.controller.snapshot
                if latest == Self.mine {
                    XCTAssertEqual(rig.sink.videoFrames(inSession: 1).count, 1, "没有冲突时兼容不报编号的握手")
                } else {
                    XCTAssertTrue(rig.sink.videoFrames(inSession: 1).isEmpty)
                    XCTAssertEqual(snapshot.awaitedReceiver?.peer.identity, Self.mine.identity)
                    // 这一次是清单明确改报乙，不是「甲的宣告背后握到了乙」。换回甲时这行不能一直被排除。
                    rig.sink.sayIdentity(Self.mine.identity)
                    rig.sink.report(.updated(Self.mine))
                    try await waitUntil("同址再次宣告甲") {
                        await rig.controller.snapshot.receivers.rows.map(\.peer) == [Self.mine]
                    }
                    try await rig.pictureIfAccepted(on: 2)
                    XCTAssertEqual(rig.sink.videoFrames(inSession: 2).count, 1, "甲回来照常接上")
                }
                await rig.stop()
            }
        }
    }

    func testAReconnectionAlsoChecksWhoMovedInDuringItsHandshake() async throws {
        let rig = Rig()
        try await rig.join()
        rig.sink.sayIdentity(Self.mine.identity)
        rig.sink.comeOnline()
        try await rig.pictureIfAccepted(on: 1)
        rig.sink.holdConnects()
        defer { rig.sink.releaseConnects() }
        rig.sink.sayIdentity(nil)
        let mark = rig.world.clock.scheduledCount
        rig.sink.dropSession()
        await rig.world.passTheBackoff(since: mark)
        try await waitUntil("重连握手在途") { rig.sink.connectsBegun == 2 }
        rig.sink.report(.updated(Self.atTheSameAddress))
        try await waitUntil("地址已经换成乙") {
            await rig.controller.snapshot.receivers.rows.map(\.peer) == [Self.atTheSameAddress]
        }
        rig.sink.releaseConnects()
        try await waitUntil("编排器决定拆掉还是接上") {
            let state = await rig.controller.snapshot
            return rig.sink.teardowns == 2 || state.session?.reconnects == 1
        }
        XCTAssertEqual(rig.sink.teardowns, 2)
        XCTAssertTrue(rig.sink.videoFrames(inSession: 2).isEmpty)
        let state = await rig.controller.snapshot
        XCTAssertEqual(state.session?.reconnects, 0)
        XCTAssertNil(state.awaitedReceiver, "出过画面的照重连等，不重新摆一个首连的等待")
        await rig.stop()
    }

    private func waitingToRetryWithANewHotspot(blocked: Bool = false) async throws
        -> (Rig, StateBroadcast<SourceRequest>, CarWiFiCredentials)
    {
        let asked = OneShotSignal()
        let handed = OneShotSignal()
        defer { handed.fire() }
        let requests = StateBroadcast<SourceRequest>()
        let rig = Rig { environment in
            let source = environment.sources[0]
            environment.sources[0] = SourceOption(
                id: source.id,
                makeFor: { request in
                    requests.send(request)
                    return source.make(request)
                })
            environment.hotspotFlow?.carIsHeard = { true }
            environment.hotspotFlow?.askCarAndWait = {
                asked.fire()
                _ = await handed.wait()
                return .handed
            }
            if blocked { environment.autoConnectBlocker = { _, _ in "blocked" } }
        }
        let key = ReceiverInterfaceSize.key(for: Self.mine)
        let old = Self.hotspot
        let fresh = CarWiFiCredentials(networkName: "Updated", password: "updated-example")
        await rig.wifi.save(networkName: old.networkName, password: old.password, for: key)
        await rig.start()
        try await waitUntil("点名重新取热点") { asked.isFired }
        await rig.controller.bluetoothConnection(.working(.handing))
        await rig.controller.castToCarHeardOverBluetooth(named: Self.mine.name, wifi: fresh, via: rig.sink.id)
        handed.fire()
        try await rig.phoneJoins()
        XCTAssertEqual(requests.current?.wifiForThisCast, fresh)
        rig.sink.failNextConnect(TransportError.refused)
        rig.sink.sayIdentity(Self.mine.identity)
        rig.sink.comeOnline()
        try await waitUntil("已发现甲，握手被拒，排着再试") { await rig.controller.snapshot.autoRetry != nil }
        let beforeRetry = await rig.wifi.credentials(for: key)
        XCTAssertEqual(beforeRetry, old, "还没核对，不能覆盖存储")
        XCTAssertFalse(rig.bound.isFired)
        return (rig, requests, fresh)
    }

    func testRetryAfterRefusedHandshakeKeepsTheFreshHotspotUntilConfirmed() async throws {
        let (rig, requests, fresh) = try await waitingToRetryWithANewHotspot()
        let key = ReceiverInterfaceSize.key(for: Self.mine)
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("同一轮再试，握到了甲") {
            guard case .starting? = await rig.controller.snapshot.session?.phase else { return false }
            return rig.sink.connectsBegun == 2
        }
        XCTAssertEqual(requests.current?.wifiForThisCast, fresh, "不能再交回过期的那一组")
        XCTAssertEqual(requests.current?.joinsWiFiFirst, false, "甲在清单里，不再要求换网")
        XCTAssertTrue(rig.bound.isFired)
        if rig.bound.isFired {
            try await waitUntil("核对通过才保存一次") { await rig.controller.snapshot.carWiFiSaves == 1 }
        }
        let afterRetry = await rig.wifi.credentials(for: key)
        XCTAssertEqual(afterRetry, fresh)
        await rig.stop()
    }

    func testAManualSaveSupersedesTheUnconfirmedHotspotOnRetry() async throws {
        let (rig, requests, _) = try await waitingToRetryWithANewHotspot()
        let key = ReceiverInterfaceSize.key(for: Self.mine)
        let manual = CarWiFiCredentials(networkName: "Manual", password: "manual-example")
        await rig.wifi.save(networkName: manual.networkName, password: manual.password, for: key)
        await rig.controller.carWiFiSaved(for: key, networkName: manual.networkName)
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("采用用户刚存的值重试") {
            if case .starting? = await rig.controller.snapshot.session?.phase { return true }
            return false
        }
        XCTAssertNil(requests.current?.wifiForThisCast)
        XCTAssertFalse(rig.bound.isFired, "用户改过，不能再回写先前蓝牙给的那一组")
        let saved = await rig.wifi.credentials(for: key)
        XCTAssertEqual(saved, manual)
        await rig.stop()
    }

    func testARetryWithAFreshHotspotStillHonoursTheAutoConnectBlocker() async throws {
        let (rig, _, _) = try await waitingToRetryWithANewHotspot(blocked: true)
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("这一轮已经决定是否重试") { await rig.controller.snapshot.autoRetry == nil }
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertEqual(rig.world.notes.notes(about: "cast.retry").last?["state"], "gave_up")
        await rig.stop()
    }

    private struct Starting: CastKeepAlive {
        let ready = OneShotSignal()
        func castWillStart() async { _ = await ready.wait() }
        func castDidEnd() async {}
        func appDidEnterBackgroundWhileCasting() async -> Bool { false }
        func appWillEnterForegroundWhileCasting() async {}
    }

    func testHotspotIsNotAlreadyCheckedOffWhileStarting() async throws {
        for bluetooth in [false, true] {
            let start = Starting()
            defer { start.ready.fire() }
            let rig = Rig(keepAlive: start)
            await rig.start(bluetooth: bluetooth)
            let first = try await rig.published()
            XCTAssertEqual(first.session?.joinWait?.elapsedSeconds, 0)
            XCTAssertTrue(
                first.cars.contains {
                    $0.activity
                        == .joiningHotspot(
                            elapsedSeconds: 0, limitSeconds: 30, hotspot: bluetooth ? .fromBluetooth : .saved)
                })
            start.ready.fire()
            await rig.stop()
        }
    }

    func testLocatingIsPublishedBeforeTheCarAppearsOrAnUnrelatedTimerFires() async throws {
        for bluetooth in [false, true] {
            let rig = Rig()
            try await rig.join(bluetooth: bluetooth)
            let expected = CarActivity.locating(hotspot: bluetooth ? .fromBluetooth : .saved)
            let actual = await rig.controller.snapshot
            XCTAssertTrue(actual.cars.contains { $0.activity == expected }, "前提：确实在找，时钟还没动")
            let delivered = try await rig.published()
            XCTAssertNil(delivered.session?.joinWait)
            XCTAssertTrue(delivered.cars.contains { $0.activity == expected }, "不能让界面等到八秒后才看见查找")
            await rig.stop()
        }
    }
}

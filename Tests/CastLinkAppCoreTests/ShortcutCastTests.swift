import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「快捷指令」里的「开始投屏」问控制器（`castForShortcut()`）：投上次用的
/// 那一台。车机在网络上、或者手机已经在它的网上：走用户在首页点它的那条路；否则经蓝牙去找它、向它要热点
/// （名下存着热点也不带着那一份摸黑去连）；已经有一次投屏了不动；一条路都没有就记着它，等它出现再投，最多
/// 60 秒。
///
/// 每运行一次记一笔 `shortcut.run`（`action=cast`、`outcome=`；开了投的带那一次投屏的编号 `n=`）。
final class ShortcutCastTests: XCTestCase {
    private static let car = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "车机", sinkID: HeldSink.sinkID, identity: "HU-CAR")
    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let hotspot = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")

    /// 配件证书此刻的情形由用例说。
    private final class Identity: @unchecked Sendable {
        private let lock = NSLock()
        private var status = AccessoryIdentityStatus.bundled

        func set(_ value: AccessoryIdentityStatus) { lock.withLock { status = value } }
        var current: AccessoryIdentityStatus { lock.withLock { status } }
    }

    /// 「车机没在网络上报到时照记着的端点去够它」那一套此刻归不归它管（`HotspotFlow.applies`）。
    private final class Flow: @unchecked Sendable {
        private let lock = NSLock()
        private var applying = false
        private var asked = 0
        private var saved: CarWiFiCredentials?

        func setApplies(_ value: Bool) { lock.withLock { applying = value } }
        var applies: Bool { lock.withLock { applying } }
        /// 这台车名下存没存着热点。
        func setSaved(_ value: CarWiFiCredentials?) { lock.withLock { saved = value } }
        var savedHotspot: CarWiFiCredentials? { lock.withLock { saved } }

        /// 蓝牙里此刻听没听到车机。
        private var hearing = false
        func setHears(_ value: Bool) { lock.withLock { hearing = value } }
        var hears: Bool { lock.withLock { hearing } }
        /// 「向车机要、等它收了场才回来」的那个口子：停在这里，到 `finishTheAsk()` 才以「交出去了」回来。
        private let gate = AsyncStream<Never>.makeStream()
        private var waited = 0
        var asksThatWait: Int { lock.withLock { waited } }
        func askAndWait() async -> BluetoothCarAskOutcome {
            lock.withLock { waited += 1 }
            for await _ in gate.stream {}
            return .handed
        }
        func finishTheAsk() { gate.continuation.finish() }

        /// 这一台要先填 Wi‑Fi 才投得了时的原因（`CastEnvironment.autoConnectBlocker`）；不拦为 nil。
        private var blocked: String?
        func setBlocker(_ why: String?) { lock.withLock { blocked = why } }
        var blocker: String? { lock.withLock { blocked } }
        /// 控制器叫了几回「经蓝牙向车机要热点」。
        func askCar() {
            lock.withLock {
                asked += 1
                said.append("ask")
            }
        }
        var asks: Int { lock.withLock { asked } }

        /// 控制器对蓝牙那一头说的话，照先后：`front` 是「App 在前台了」（`HotspotFlow.appIsInFront`），`ask` 是去要。
        private var said: [String] = []
        func cameToFront() { lock.withLock { said.append("front") } }
        /// `background` 是「紧接着的那一回许在后台起」（`HotspotFlow.asksInBackground`）。
        func mayAskInBackground() { lock.withLock { said.append("background") } }
        var saidToBluetooth: [String] { lock.withLock { said } }
    }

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

    private struct Rig {
        let world = World(picturesLater: true)
        let sink = HeldSink(announcing: ShortcutCastTests.car)
        let addresses = VirtualLocalAddresses([ShortcutCastTests.onTheCarsNetwork])
        let identity = Identity()
        let flow = Flow()
        let keepAlive = KeepAlive()
        /// 控制器是照它建的；「重开 App」的用例照同一份再建一个（记着的东西在 `world.store` 里）。
        let environment: CastEnvironment
        let controller: CastController
        let key = ReceiverInterfaceSize.key(for: ShortcutCastTests.car)

        /// - Parameter reachesCarsOffTheList: 车机没在网络上报到时控制器有没有路去够它（照记着的端点直接连、
        ///   带着热点去连、经蓝牙要）。真机上有；没有的那一种用来验「等它出现」。
        init(reachesCarsOffTheList: Bool = true) {
            let (captures, identity, flow) = (world.captures, identity, flow)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink],
                sources: [
                    SourceOption(id: TestScreenSource.sourceID, makeFor: { _ in captures.makeSource() })
                ],
                store: world.store, localAddresses: addresses)
            environment.carListProtocols = [HeldSink.sinkID]
            environment.accessoryIdentity = { identity.current }
            environment.autoConnectBlocker = { _, _ in flow.blocker }
            environment.keepAlive = keepAlive
            if reachesCarsOffTheList {
                environment.allowsBluetoothCast = true
                environment.hotspotFlow = HotspotFlow(
                    applies: { _ in flow.applies }, hasSavedHotspot: { _ in flow.savedHotspot != nil },
                    askCar: { flow.askCar() }, savedHotspot: { _ in flow.savedHotspot },
                    askCarAndWait: { await flow.askAndWait() }, carIsHeard: { flow.hears },
                    appIsInFront: { flow.cameToFront() }, asksInBackground: { flow.mayAskInBackground() })
            }
            self.environment = environment
            controller = CastController(environment)
        }

        var runs: [String] {
            world.notes.notes(about: "shortcut.run").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var joins: [String] {
            world.notes.notes(about: "cast.join").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var awaits: [String?] { world.notes.notes(about: "cast.await").map { $0["status"] } }
        var probes: [String] {
            world.notes.notes(about: "shortcut.probe").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }
        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }

        func waitUntilListed() async throws {
            let controller = self.controller
            await controller.startDiscovery()
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        }

        func waitUntilStreaming(frame: Int) async throws {
            let (controller, world) = (self.controller, self.world)
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(frame)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        }

        /// 这台车以前投成过、用户停的（人工断开：之后十分钟里不自动连）；它还在列表里。
        func usedTheCarOnceAndStopped() async throws {
            try await waitUntilListed()
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntilStreaming(frame: 0)
            await controller.stopCasting()
        }
    }

    // MARK: 开始投屏

    /// 上次用的那一台就在列表里：当场开投，和用户点它那一行一样（记录里是 `by=user`）；人工断开之后「十分钟里
    /// 不自动连」拦不住它——这是明说了要投。答复是「已开始」，那一笔带着这一次投屏的编号。
    func testItCastsTheLastUsedCarAsIfItsRowWereTapped() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        XCTAssertEqual(rig.starts, ["user"], "前提：停了之后没有自动连回去")

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(rig.runs, ["action=cast outcome=started n=2"])
        XCTAssertEqual(rig.starts, ["user", "user"])
        let casting = await rig.controller.snapshot
        XCTAssertEqual(casting.session?.peer.identity, "HU-CAR")

        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
    }

    /// 已经有一次投屏了：不动它（不停掉重来），照它此刻的情形答「正在连接」或「正在投屏」。
    func testWhileACastIsUnderWayItIsLeftAlone() async throws {
        let rig = Rig()
        try await rig.waitUntilListed()
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))

        let whileConnecting = await rig.controller.castForShortcut()
        XCTAssertEqual(whileConnecting, .connecting)
        try await rig.waitUntilStreaming(frame: 0)
        let whileCasting = await rig.controller.castForShortcut()
        XCTAssertEqual(whileCasting, .casting)

        XCTAssertEqual(rig.runs, ["action=cast outcome=connecting", "action=cast outcome=casting"])
        XCTAssertEqual(rig.starts, ["user"], "还是原来那一次")
        XCTAssertEqual(rig.sink.connectsBegun, 1)
        XCTAssertEqual(rig.sink.teardowns, 0, "没有停掉重来")
        await rig.controller.stopCasting()
    }

    /// 一台车都没用过：没有「上次用的那一台」可投，答复里说明；车机就在列表里也不替用户挑。
    func testWithoutAUsedCarItSaysSo() async throws {
        let rig = Rig()
        try await rig.waitUntilListed()

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .noCar)
        XCTAssertEqual(rig.runs, ["action=cast outcome=no_car"])
        XCTAssertEqual(rig.starts, [])
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
    }

    /// 配件证书此刻拿不出来：不开投（开了也是当场失败一遍）。读不出来的（手机重启后还没解锁过）答「请解锁」，
    /// 没有的答「没有证书」；拿得出来之后再运行照常投。
    func testWhenTheCertificateCannotBeProducedNothingStarts() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()

        rig.identity.set(.unreadable)
        let locked = await rig.controller.castForShortcut()
        XCTAssertEqual(locked, .locked)
        rig.identity.set(.missing)
        let missing = await rig.controller.castForShortcut()
        XCTAssertEqual(missing, .noCertificate)
        XCTAssertEqual(rig.runs, ["action=cast outcome=locked", "action=cast outcome=no_certificate"])
        XCTAssertEqual(rig.starts, ["user"])

        rig.identity.set(.bundled)
        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(rig.starts, ["user", "user"])
        await rig.controller.stopCasting()
    }

    /// 自动化触发的那一刻车机还没在网络上报到、手机已经在它的网上（「接入车机热点」触发的常是这样）：不等它
    /// 报到，照用户点它的那条路去够它（这里是照记着的端点直接连）。
    func testWhenTheCarHasNotAnnouncedYetItIsReachedTheWayATapWould() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.flow.setApplies(true)

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(rig.joins, ["state=direct"])
        XCTAssertEqual(rig.runs, ["action=cast outcome=started n=2"])
        let reached = await rig.controller.snapshot
        XCTAssertNil(reached.awaitedReceiver, "够得着就不用等")
        await rig.controller.stopCasting()
    }

    /// 系统为了运行「开始投屏」正把 App 带到前台，场景那一声「到前台了」常晚一步到（真机记录里差 0.3 秒，控制器
    /// 那时还当 App 在后台）：这个操作到控制器这里时 App 就算在前台——经蓝牙向车机要热点的那条路（在后台不走）
    /// 照走，不落到「等它出现」。
    func testItCountsAsBeingInFrontEvenIfTheSceneHasNotSaidSoYet() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.applicationDidEnterBackground()

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .searching)
        XCTAssertEqual(rig.joins, ["state=ask_car"], "名下没存着热点、手机不在它的网上：经蓝牙向车机要")
        XCTAssertEqual(rig.flow.asks, 1)
        XCTAssertEqual(rig.runs, ["action=cast outcome=searching"])
        let after = await rig.controller.snapshot
        XCTAssertNil(after.awaitedReceiver, "不是落到「等它出现」")
    }

    /// 蓝牙那一头听系统那一声「到前台了」比这个操作运行晚（真机记录里差 0.5 秒）：那时去叫它，它当 App 还在后台、
    /// 不接（`ble.connect state=not_started why=background`），答了「正在查找」却没有人在找——那一回是靠自动连接
    /// 那条路才要到热点的，关着自动连接就没有下文。经蓝牙去要之前先对它说一声 App 在前台。
    func testItTellsTheBluetoothSideTheAppIsInFrontBeforeAsking() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.applicationDidEnterBackground()

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .searching)
        XCTAssertEqual(rig.flow.saidToBluetooth, ["front", "ask"], "先说在前台，再去要")
    }

    /// 「在后台开始投屏」（不把 App 带到前台的那个操作，`castInBackgroundForShortcut()`）：走的是「开始投屏」
    /// 同一条路，答的也是同一套。经蓝牙去要之前对蓝牙那一头说的是「这一回许在后台起」，不是「App 在前台」
    /// ——App 并不在前台，说了前台那一头之后就一直当自己在前台。记录里是 `action=cast_background`。
    func testInTheBackgroundItPermitsTheBluetoothAskInsteadOfClaimingTheFront() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.applicationDidEnterBackground()

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .searching)
        XCTAssertEqual(rig.joins, ["state=ask_car"])
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask"], "许这一回在后台起，再去要；不说在前台")
        XCTAssertEqual(rig.runs, ["action=cast_background outcome=searching"])
    }

    /// 「在后台开始投屏」当场开了投屏：先点起来的那一段保活不当场收（没有 `state=released`），到下一格看见有
    /// 投屏了让开（`state=yielded`），保活留给那一次投屏——投屏收场时才收。
    func testInTheBackgroundTheKeepAliveIsHandedOverToTheCastItStarts() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(rig.runs, ["action=cast_background outcome=started n=2"])
        try await rig.waitUntilStreaming(frame: 1)
        try await waitUntil("保活点过两回：先点的那一段、这一次投屏自己的") {
            rig.keepAlive.calls.filter { $0 == "willStart" }.count == 3
        }
        XCTAssertEqual(rig.probes.first, "state=started limitS=120")
        XCTAssertFalse(rig.probes.contains("state=released"))
        let notes = rig.world.notes
        try await waitUntil("先点的那一段办完了「要开始了」") {
            notes.notes(about: "shortcut.probe").contains { $0["state"] == "ready" }
        }
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("下一格让开") { rig.probes.last == "state=yielded" }
        XCTAssertEqual(rig.keepAlive.calls.filter { $0 == "didEnd" }.count, 1, "没有替这一次投屏收保活")
        await rig.controller.stopCasting()
        try await waitUntil("投屏收场时才收保活") { rig.keepAlive.calls.last == "didEnd" }
    }

    /// 「在后台开始投屏」起的那一遍（App 一直在后台，控制器照前台的规矩办事）里，进程被系统暂停过、醒来手机
    /// 没有回音，控制器对同一台车重新开始了一次（换了编号）：保活照「在后台」再问一次，记在新的编号下——和
    /// 这一遍开投时、和听过「退到后台了」的那一种一样。真机上被暂停的正是这样起的投屏；不问的话，重新开始的
    /// 那一段保没保着，记录里找不到。
    func testARestartInsideABackgroundRunAsksTheKeepAliveAgainUnderTheNewNumber() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        try await rig.waitUntilStreaming(frame: 1)
        let notes = rig.world.notes
        try await waitUntil("这一遍开投时问过保活") {
            notes.notes(about: "cast.keepalive.background").map { $0["n"] } == ["2"]
        }
        let asked = rig.keepAlive.calls.filter { $0 == "background" }.count

        let captures = rig.world.captures
        let source = try XCTUnwrap(captures.latestSource)
        source.answerAboutInterruption(.says(.phoneSilentAfterFreeze))
        captures.latestCapture?.finish()
        try await waitUntil("重新开始了一次") {
            notes.notes(about: "cast.start").map { $0["by"] }.last == "freeze"
        }
        try await waitUntil("重新开始的那一趟也问了，记在新的编号下") {
            notes.notes(about: "cast.keepalive.background").map { $0["n"] } == ["2", "3"]
        }
        XCTAssertEqual(rig.keepAlive.calls.filter { $0 == "background" }.count, asked + 1, "保活又被问了一次")
        await rig.controller.stopCasting()
    }

    /// 「在后台开始投屏」当场开了投屏、先点起来的那一段保活还没轮到下一格让开，人就点了停止：保活只由那一次
    /// 投屏收一回——停止不另替先点的那一段收（不记 `state=released`），那一段到下一格自己让开。
    func testStoppingACastTheRunJustStartedEndsTheKeepAliveOnce() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        try await rig.waitUntilStreaming(frame: 1)
        try await waitUntil("保活点过两回：先点的那一段、这一次投屏自己的") {
            rig.keepAlive.calls.filter { $0 == "willStart" }.count == 3
        }
        await rig.controller.stopCasting()
        try await waitUntil("投屏收场时收了保活") { rig.keepAlive.calls.last == "didEnd" }
        XCTAssertFalse(rig.probes.contains("state=released"), "那一段保活已经归了这一次投屏")
        let notes = rig.world.notes
        try await waitUntil("先点的那一段办完了「要开始了」") {
            notes.notes(about: "shortcut.probe").contains { $0["state"] == "ready" }
        }
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("下一格让开") { rig.probes.last == "state=yielded" }
        XCTAssertEqual(rig.keepAlive.calls.filter { $0 == "didEnd" }.count, 2, "头一次投屏一回、这一次一回")
    }

    /// 「许在后台起」跟着这一回走：这一回里后来再经蓝牙去要的（头一遍被收掉了、试投到点转去蓝牙……）照样先说；
    /// 过了保着进程的那一段（`shortcutProbeLimit`）就不说了——那时候再来要的不是这一回的事，照在后台的老规矩办。
    func testThePermissionCoversLaterAsksOfTheSameRunButNotBeyondItsLimit() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.applicationDidEnterBackground()
        _ = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask"])

        // 这一回里又要了一遍。
        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask", "background", "ask"])

        // 过了那一段再要：不说了。
        rig.world.clock.advance(by: CastController.shortcutProbeLimit)
        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask", "background", "ask", "ask"])
    }

    /// 人点了停止，这一回就到此为止：时限还没过，之后再经蓝牙去要的也不说「许在后台起」了；操作先点起来的
    /// 那一段保活当场收掉，不接着播到时限。
    func testStoppingEndsTheRunItsPermissionAndItsKeepAlive() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.applicationDidEnterBackground()
        let endedBefore = rig.keepAlive.calls.filter { $0 == "didEnd" }.count
        _ = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask"])

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.probes.last, "state=released")
        try await waitUntil("先点起来的那一段保活收掉了") {
            rig.keepAlive.calls.filter { $0 == "didEnd" }.count == endedBefore + 1
        }
        // 这一回到头了，控制器不再当自己在前台（在后台不经蓝牙去要）。人打开 App、点了这台车：
        await rig.controller.applicationWillEnterForeground()
        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask", "ask"], "停止之后再要的不算这一回的")
        let probes = rig.probes.count
        rig.world.clock.advance(by: CastController.shortcutProbeLimit)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.probes.count, probes, "不再一格一格地问保活")
    }

    /// 已经有一次投屏时运行「在后台开始投屏」：不动它，也不留下「许在后台起」——这一回什么都没起。
    func testRunningItWhileAlreadyCastingLeavesNoPermissionBehind() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await rig.waitUntilStreaming(frame: 1)
        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .casting)

        await rig.controller.stopCasting()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.flow.saidToBluetooth, ["ask"], "没有留下「许在后台起」")
    }

    /// 「在后台开始投屏」是在后台办的，控制器只是照前台的规矩办事。人之后真的打开 App，那一下还是「从后台
    /// 回来」：「先不自动连」照常全放开（`cast.auto.released by=foreground`）。
    func testOpeningTheAppAfterABackgroundRunStillCountsAsComingBack() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        await rig.controller.applicationDidEnterBackground()
        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
        let released = { rig.world.notes.notes(about: "cast.auto.released").count }
        let before = released()

        await rig.controller.applicationWillEnterForeground()
        XCTAssertEqual(released(), before + 1, "人工断开按着的那一格，打开 App 时放开")
    }

    /// 「在后台开始投屏」起的那一回里头一次投屏没成、控制器隔一会儿自己再试：没成的那一下保活跟着收了，可这
    /// 一回还没到点——把保活再点起来（`shortcut.probe state=held_again`）。在后台，保活一收进程几秒里就被挂起，
    /// 到点的那一遍再试就起不来。
    func testInTheBackgroundTheKeepAliveIsHeldAgainWhileARetryIsPending() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        await rig.controller.applicationDidEnterBackground()
        rig.sink.failNextConnect(TransportError.refused)

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        let notes = rig.world.notes
        try await waitUntil("这一次没成，排上了再试") {
            notes.notes(about: "cast.retry").contains { $0["state"] == "scheduled" }
        }
        try await waitUntil("保活收了又点起来") {
            rig.keepAlive.calls.filter { $0 != "background" }.suffix(2) == ["didEnd", "willStart"]
        }
        XCTAssertTrue(rig.probes.contains("state=held_again"), "\(rig.probes)")

        // 到点再试的那一遍照常投上；保活归它，那一段在下一格让开。
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("再试的那一遍起了") { rig.starts.suffix(2) == ["user", "auto"] }
        let captures = rig.world.captures
        try await waitUntil("它的内容源起来了") { captures.count == 3 && captures.latestSource?.isStarted == true }
        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
    }

    /// 「在后台开始投屏」运行在前、系统那一声「退到后台了」在后（人刚离开 App 自动化就触发了；系统在后台把 App
    /// 叫起来、场景先报不活动再报后台也是这个先后）：这一回照旧办下去——排着的再试不停表，到点照试。
    func testABackgroundRunIsNotPausedWhenTheSceneSaysItLeftTheFrontLate() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        rig.sink.failNextConnect(TransportError.refused)

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        let notes = rig.world.notes
        let retries: @Sendable () -> [String?] = { notes.notes(about: "cast.retry").map { $0["state"] } }
        try await waitUntil("这一次没成，排上了再试") { retries().contains("scheduled") }
        await rig.controller.applicationDidEnterBackground()
        XCTAssertFalse(retries().contains("paused"), "\(retries())")

        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("再试的那一遍起了") { rig.starts.suffix(2) == ["user", "auto"] }
        let captures = rig.world.captures
        try await waitUntil("它的内容源起来了") { captures.count == 3 && captures.latestSource?.isStarted == true }
        try await rig.waitUntilStreaming(frame: 1)
        XCTAssertTrue(rig.keepAlive.calls.contains("background"), "正投着、App 在后台：照旧问保活一声")
        await rig.controller.stopCasting()
    }

    /// 同一个先后，这一回落在「等它出现」上：找车机不因为那一声停下，它一报到就投。
    func testWaitingForTheCarGoesOnWhenTheSceneSaysItLeftTheFrontLate() async throws {
        let rig = Rig(reachesCarsOffTheList: false)
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .waiting)
        await rig.controller.applicationDidEnterBackground()

        rig.addresses.set([Self.onTheCarsNetwork])
        rig.sink.comeOnline()
        try await waitUntil("它出现了：开投") { rig.starts.count == 2 }
        XCTAssertEqual(rig.awaits, ["waiting", "appeared"])
        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
    }

    /// 平常的「退到后台」不变：没有「在后台开始投屏」在办的时候，排着的再试照旧停表。
    func testWithoutABackgroundRunLeavingTheFrontStillPausesTheRetry() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.failNextConnect(TransportError.refused)

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .started)
        let notes = rig.world.notes
        let retries: @Sendable () -> [String?] = { notes.notes(about: "cast.retry").map { $0["state"] } }
        try await waitUntil("这一次没成，排上了再试") { retries().contains("scheduled") }
        await rig.controller.applicationDidEnterBackground()
        XCTAssertTrue(retries().contains("paused"), "\(retries())")
    }

    /// 系统在后台把 App 叫起来运行这个操作（控制器从头到尾没听过「退到后台了」）：人之后打开 App，照样算
    /// 「从后台回来」。
    func testOpeningTheAppAfterAColdBackgroundRunCountsAsComingBackToo() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
        let released = { rig.world.notes.notes(about: "cast.auto.released").count }
        let before = released()

        await rig.controller.applicationWillEnterForeground()
        XCTAssertEqual(released(), before + 1, "人工断开按着的那一格，打开 App 时放开")
    }

    /// 上一回「在后台开始投屏」照前台的规矩办完了事，之后 App 一直在后台、进程多半被挂起过：列表、手机连着哪张
    /// 网都是那时候的。再运行一回，照「退到后台、又回来」从头来——找车机重新起一遍，不照留着的那一份办。
    func testALaterBackgroundRunLooksForTheCarAfresh() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        await rig.controller.applicationDidEnterBackground()
        let first = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(first, .started)
        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
        try await waitUntil("那一次的收尾做完了") { rig.keepAlive.calls.filter { $0 == "didEnd" }.count == 2 }
        let begun = rig.sink.discoveriesBegun

        let second = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(second, .started)
        XCTAssertEqual(rig.sink.discoveriesBegun, begun + 1, "从头找了一遍")
        try await rig.waitUntilStreaming(frame: 2)
        await rig.controller.stopCasting()
    }

    /// 同样的情形，这一回是人打开了 App，或者运行的是把 App 带到前台的那个操作：也从头找一遍（平常从后台回来
    /// 就是这样——没在投的时候退后台，找车机是停了的）。
    func testComingToTheFrontAfterABackgroundRunLooksForTheCarAfresh() async throws {
        for opens in ["app", "shortcut"] {
            let rig = Rig()
            try await rig.usedTheCarOnceAndStopped()
            await rig.controller.applicationDidEnterBackground()
            let first = await rig.controller.castInBackgroundForShortcut()
            XCTAssertEqual(first, .started, opens)
            try await rig.waitUntilStreaming(frame: 1)
            await rig.controller.stopCasting()
            try await waitUntil("那一次的收尾做完了") {
                rig.keepAlive.calls.filter { $0 == "didEnd" }.count == 2
            }
            let begun = rig.sink.discoveriesBegun

            if opens == "app" {
                await rig.controller.applicationWillEnterForeground()
                XCTAssertEqual(rig.sink.discoveriesBegun, begun + 1, opens)
            } else {
                let answer = await rig.controller.castForShortcut()
                XCTAssertEqual(answer, .started, opens)
                XCTAssertEqual(rig.sink.discoveriesBegun, begun + 1, opens)
                // 场景那一声「到前台了」随后才到：不再重来一遍。
                await rig.controller.applicationWillEnterForeground()
                XCTAssertEqual(rig.sink.discoveriesBegun, begun + 1, opens)
                await rig.controller.stopCasting()
            }
        }
    }

    /// 系统在后台把 App 叫起来运行操作时可能没有窗口——找车机这件事平常是窗口出来的那一下起的头。没人起过头
    /// 的，这个操作自己起：不然列表一直是空的，「等它出现」等不到。
    func testOnAColdStartWithNoWindowTheRunStartsLookingForTheCarItself() async throws {
        let rig = Rig(reachesCarsOffTheList: false)
        try await rig.usedTheCarOnceAndStopped()
        await rig.controller.stopDiscovery()
        let cold = CastController(rig.environment)
        let before = rig.starts.count

        let answer = await cold.castInBackgroundForShortcut()
        XCTAssertNotEqual(answer, .notStarted)
        XCTAssertNotEqual(answer, .noCar)
        try await waitUntil("车机报到了：开投") { rig.starts.count == before + 1 }
        await cold.stopCasting()
    }

    /// 同样是没有窗口的冷启动：手机连着哪张网也没人读过。名下存着热点、手机已经在车机的网上——照旧认得出，
    /// 带着存着的去连，不绕蓝牙。
    func testOnAColdStartWithNoWindowItStillSeesThatThePhoneIsOnTheCarsNetwork() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        await rig.controller.stopDiscovery()
        rig.sink.goOffline()
        rig.flow.setApplies(true)
        rig.flow.setSaved(Self.hotspot)
        let cold = CastController(rig.environment)
        let joinsBefore = rig.joins

        let answer = await cold.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(Array(rig.joins.dropFirst(joinsBefore.count)), ["state=saved"])
        XCTAssertEqual(rig.flow.asks, 0, "没去找蓝牙")
        await cold.stopCasting()
    }

    /// 「在后台开始投屏」那一回过了点（保活不再点）之后投屏才没成：排上的自动再试当场作罢——进程随后被挂起，
    /// 闹钟留着的话要到下一次被叫醒才响，抢在下一回操作前面去连一台多半早就不在的车。
    func testAfterTheBackgroundRunsTimeIsUpAFailedCastIsNotRetriedLater() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        await rig.controller.applicationDidEnterBackground()
        rig.sink.holdConnects()
        rig.sink.failNextConnect(TransportError.refused)

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        try await waitUntil("连车机的那一步卡着") { rig.sink.connectsBegun == 2 }
        rig.world.clock.advance(by: CastController.shortcutProbeLimit)
        rig.sink.releaseConnects()

        let notes = rig.world.notes
        let retries: @Sendable () -> [String] = {
            notes.notes(about: "cast.retry").map { "\($0["state"] ?? "")/\($0["why"] ?? "")" }
        }
        try await waitUntil("排上的再试作罢了") { retries().contains("gave_up/background_run_over") }
        let after = await rig.controller.snapshot
        XCTAssertNil(after.autoRetry)
        XCTAssertFalse(rig.probes.contains("state=held_again"), "\(rig.probes)")
        let starts = rig.starts.count
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.starts.count, starts, "到点也不再试")
    }

    /// 排着再试的当口这一回到点了（又点起来的那一段保活数满收掉）：同样作罢。
    func testWhenTheBackgroundRunsTimeIsUpAPendingRetryIsDropped() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        await rig.controller.applicationDidEnterBackground()
        rig.sink.failNextConnect(TransportError.refused)

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        let notes = rig.world.notes
        let retries: @Sendable () -> [String] = {
            notes.notes(about: "cast.retry").map { "\($0["state"] ?? "")/\($0["why"] ?? "")" }
        }
        let scheduled: @Sendable () -> Int = { retries().filter { $0.hasPrefix("scheduled/") }.count }
        let heldAgain: @Sendable () -> Int = { rig.probes.filter { $0 == "state=held_again" }.count }
        try await waitUntil("头一次没成：排上再试，保活又点起来") { scheduled() == 1 && heldAgain() == 1 }

        // 再试的那一遍连车机卡了很久，离这一回到点还有 8 秒时没成：排上第二遍（15 秒之后），保活再点起来。
        rig.sink.holdConnects()
        rig.sink.failNextConnect(TransportError.refused)
        rig.world.clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("再试的那一遍卡在连车机上") { rig.sink.connectsBegun == 3 }
        let left = CastController.shortcutProbeLimit.nanos - CastController.autoRetryDelays[0].nanos
        rig.world.clock.advance(by: TimeSpan(nanos: left - TimeSpan.seconds(8).nanos))
        rig.sink.releaseConnects()
        try await waitUntil("第二遍排上了，保活又点起来") { scheduled() == 2 && heldAgain() == 2 }
        // 最新点起来的那一段办完了「要开始了」（前面被顶掉的那几段办没办完、记没记都不管）。
        try await waitUntil("保活那一头办完了") { rig.probes.last == "state=ready" }

        // 又点起来的那一段 10 秒后问一次：这一回已经过了点，收掉——排着的第二遍作罢。
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("到点：保活收了，再试作罢") { retries().contains("gave_up/background_run_over") }
        XCTAssertEqual(rig.probes.last, "state=done", "\(rig.probes)")
        let after = await rig.controller.snapshot
        XCTAssertNil(after.autoRetry)
    }

    /// 进程是系统在后台叫起来运行操作的、窗口后到：窗口出来时场景可能已经在前台，「到前台了」那一声不会再报
    /// （界面只在场景的状态变了时才报）。视图模型补记启动那一笔的同时也告诉控制器——不然控制器一直记着「照这个
    /// 操作的规矩在后台办事」，人明明在看着 App。视图模型只在有 SwiftUI 的平台上编得到，这里核它的源码。
    func testAWindowThatAppearsAlreadyInFrontTellsTheControllerSo() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(
            contentsOf: repository.appendingPathComponent("Sources/AppUI/CastViewModel.swift"),
            encoding: .utf8)
        let wired =
            "        updateTicking(restart: true)\n        guard foreground, onboarding == nil else { return }\n"
            + "        let controller = self.controller\n"
            + "        actions.send { await controller.applicationWillEnterForeground() }\n    }\n"
        XCTAssertTrue(model.contains(wired), "CastViewModel.swift 的 noteLaunchScene 里没有 \(wired)")
    }

    /// 上一回先点起来的那一段保活还挂着名（这期间一次投屏没成收了场、把保活一起收了，那一段要到下一格才让开；
    /// 或者上一回还在办）时又运行了一回：这一回自己从头点一段、从这一刻数满时限——不因为「上一段还在」就不点。
    /// 不点的话这一回接着要经蓝牙找车机时进程没有保活，几秒里被挂起。
    func testEveryBackgroundRunHoldsTheKeepAliveAnew() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        await rig.controller.applicationDidEnterBackground()
        rig.sink.failNextConnect(TransportError.addressInUse)

        let first = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(first, .started)
        let notes = rig.world.notes
        try await waitUntil("这一次没成，不再试") {
            notes.notes(about: "cast.retry").contains { $0["state"] == "not_tried" }
        }
        try await waitUntil("保活跟着收了") { rig.keepAlive.calls.filter { $0 != "background" }.last == "didEnd" }
        XCTAssertFalse(rig.probes.contains("state=yielded"), "前提：上一段还没到下一格")

        let second = await rig.controller.castInBackgroundForShortcut()
        XCTAssertFalse(second.isFailure)
        let started = rig.probes.filter { $0.hasPrefix("state=started") }
        XCTAssertEqual(started.count, 2, "\(rig.probes)")
        XCTAssertFalse(rig.probes.contains { $0.hasPrefix("state=not_taken") }, "\(rig.probes)")
        try await waitUntil("保活又点起来了") {
            let calls = rig.keepAlive.calls.filter { $0 != "background" }
            return calls.last == "willStart" && calls.filter { $0 == "willStart" }.count >= 4
        }
        await rig.controller.stopCasting()
    }

    /// 排着自动再试的当口又运行了一回、这一回没有可办的（证书此刻读不出来）：保活当场收掉，排着的再试也作罢
    /// ——不留一只要到进程下一次被叫醒才响的闹钟。
    func testARunWithNothingToDoDropsAPendingRetryToo() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        await rig.controller.applicationDidEnterBackground()
        rig.sink.failNextConnect(TransportError.refused)
        let first = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(first, .started)
        let notes = rig.world.notes
        let retries: @Sendable () -> [String] = {
            notes.notes(about: "cast.retry").map { "\($0["state"] ?? "")/\($0["why"] ?? "")" }
        }
        try await waitUntil("排上了再试") { retries().contains { $0.hasPrefix("scheduled/") } }

        rig.identity.set(.unreadable)
        let second = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(second, .locked)
        XCTAssertEqual(rig.probes.last, "state=released", "\(rig.probes)")
        XCTAssertTrue(retries().contains("gave_up/background_run_over"), "\(retries())")
        let after = await rig.controller.snapshot
        XCTAssertNil(after.autoRetry)
    }

    /// 没成的那一种再试也一样（不排再试）：不再点保活，这一回到此为止。
    func testInTheBackgroundTheKeepAliveIsNotHeldAgainWhenNothingMoreIsToCome() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        try await waitUntil("前提：头一次投屏收场、保活收了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        await rig.controller.applicationDidEnterBackground()
        rig.sink.failNextConnect(TransportError.addressInUse)

        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .started)
        let notes = rig.world.notes
        try await waitUntil("这一次没成，不再试") {
            notes.notes(about: "cast.retry").contains { $0["state"] == "not_tried" }
        }
        try await waitUntil("保活收了") { rig.keepAlive.calls.filter { $0 != "background" }.last == "didEnd" }
        XCTAssertFalse(rig.probes.contains("state=held_again"))
    }

    /// 「在后台开始投屏」之后用户自己点的那一回（App 这时在前台）：不再替它说「许在后台起」。
    func testThePermissionDoesNotOutliveTheBackgroundRun() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        await rig.controller.applicationDidEnterBackground()
        _ = await rig.controller.castInBackgroundForShortcut()
        await rig.controller.stopCasting()

        await rig.controller.applicationWillEnterForeground()
        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.flow.saidToBluetooth, ["background", "ask", "ask"])
    }

    /// 场景那一声「到前台了」没到、控制器还当 App 在后台时运行：先算到前台。这一下会放开「先不自动连」，车机就在
    /// 列表里的话自动连当场把它投上——这时不再照「点它」办一遍（再点是把刚开始的那一次停掉重来，车机一秒里收
    /// 两次邀请）。答「已开始」，那一笔带的是自动连起的那一次的编号。
    func testWhenComingToTheFrontAlreadyAutoConnectsItIsNotTappedAgain() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        await rig.controller.applicationDidEnterBackground()
        await rig.controller.startDiscovery()
        try await waitUntil("车机又在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        XCTAssertEqual(rig.starts, ["user"], "前提：人工断开按着，没有自动连回去")
        let connectsBefore = rig.sink.connectsBegun

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(rig.starts, ["user", "auto"], "自动连投上的，没有再点一遍")
        XCTAssertEqual(rig.runs, ["action=cast outcome=started n=2"])
        try await rig.waitUntilStreaming(frame: 1)
        XCTAssertEqual(rig.starts, ["user", "auto"])
        XCTAssertEqual(rig.sink.connectsBegun, connectsBefore + 1, "只连了这一次")
        await rig.controller.stopCasting()
    }

    /// 名下存着热点、蓝牙里此刻听得到车机：照用户点它的那条路先经蓝牙向车机取一遍（取不到再用存着的）。这时
    /// 还没有投屏，答的是「正在查找」，不是「已开始」。
    func testWhenTheCarIsHeardItIsAskedFirstAndTheAnswerSaysItIsBeingSought() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        rig.flow.setSaved(Self.hotspot)
        rig.flow.setHears(true)

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .searching)
        XCTAssertEqual(rig.joins, ["state=ask_car then=saved"])
        XCTAssertEqual(rig.runs, ["action=cast outcome=searching"])
        try await waitUntil("去问了") { rig.flow.asksThatWait == 1 }
        let asking = await rig.controller.snapshot
        XCTAssertNil(asking.session)
        rig.flow.finishTheAsk()
    }

    /// 正经蓝牙找车机的那几秒里又运行了一次（自动化的触发条件连着响两下）：不另起一遍，答的还是「正在查找」。
    func testRunningItAgainWhileTheCarIsBeingSoughtDoesNotAskTwice() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)

        let first = await rig.controller.castForShortcut()
        await rig.controller.bluetoothConnection(.working(.searching))
        let second = await rig.controller.castForShortcut()
        XCTAssertEqual([first, second], [.searching, .searching])
        XCTAssertEqual(rig.flow.asks, 1, "第二次没有再去叫蓝牙")
        XCTAssertEqual(rig.joins, ["state=ask_car"])
        XCTAssertEqual(rig.runs, ["action=cast outcome=searching", "action=cast outcome=searching"])
    }

    /// 车机就在列表里，可这条路要先填 Wi‑Fi 才投得了（用户点它时界面会先弹表单；自动连也照这一句不连）：不投，
    /// 答「未能开始」——App 已经被带到前台，表单由用户自己点出来。
    func testAListedCarThatNeedsItsWiFiFilledInFirstIsNotStarted() async throws {
        let rig = Rig(reachesCarsOffTheList: false)
        try await rig.usedTheCarOnceAndStopped()
        rig.flow.setBlocker("no_wifi")

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .notStarted)
        XCTAssertEqual(rig.runs, ["action=cast outcome=not_started"])
        XCTAssertEqual(rig.starts, ["user"])
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertNil(after.awaitedReceiver)

        rig.flow.setBlocker(nil)
        let later = await rig.controller.castForShortcut()
        XCTAssertEqual(later, .started)
        await rig.controller.stopCasting()
    }

    /// 名下存着热点、车机没在网络上、手机也不在它的网上（真机上头两遍就是这样）：不带着存着的那一份摸黑去连
    /// ——这台车的热点平常关着，要经蓝牙请它才开；摸黑去连只是让手机白白离开当前的网半分钟，最后「未找到车机」。
    /// 照没存着的办：经蓝牙去找（蓝牙那一头自己先听一段，听不到以「未通过蓝牙发现车机」收场）。答「正在查找」。
    /// 用户在首页点这台车的那条路不变（`CastToARememberedCarOnItsNetworkTests`）。
    func testWithAHotspotSavedItStillLooksForTheCarOverBluetoothRatherThanJoiningBlind() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.flow.setApplies(true)
        rig.flow.setSaved(Self.hotspot)
        let connectsBefore = rig.sink.connectsBegun

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .searching)
        XCTAssertEqual(rig.joins, ["state=ask_car"])
        XCTAssertEqual(rig.flow.asks, 1)
        XCTAssertEqual(rig.runs, ["action=cast outcome=searching"])
        XCTAssertEqual(rig.starts, ["user"], "没有带着存着的热点开一次投屏")
        XCTAssertEqual(rig.sink.connectsBegun, connectsBefore)
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)

        // 同样的情形，用户在首页点这台车：照旧带着存着的去连。
        await rig.controller.cast(toCar: rig.key)
        XCTAssertEqual(rig.joins, ["state=ask_car", "state=saved"])
        await rig.controller.stopCasting()
    }

    /// 名下存着热点、手机已经在车机的网上（系统自己连上了）、车机还没报到：这不是摸黑——照用户点它的那条路，
    /// 带着存着的去连（那条路自己先在手机此刻的网上找它），不用蓝牙。
    func testWithAHotspotSavedAndThePhoneOnTheCarsNetworkItJoinsWithoutBluetooth() async throws {
        let rig = Rig()
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.flow.setApplies(true)
        rig.flow.setSaved(Self.hotspot)

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .started)
        XCTAssertEqual(rig.joins, ["state=saved"])
        XCTAssertEqual(rig.flow.asks, 0, "没去找蓝牙")
        XCTAssertEqual(rig.runs, ["action=cast outcome=started n=2"])
        await rig.controller.stopCasting()
    }

    /// 车机没在网络上、此刻也没有路去够它（「连上车的蓝牙」触发时手机常常还没连上车机的热点）：记着它，
    /// 答「正在等待」；它一出现就投（`by=user`），不用再运行一次。到 60 秒没出现就不等了，之后它出现也不自己投。
    func testWhenTheCarCannotBeReachedYetItIsAwaitedAndCastOnceItAppears() async throws {
        let rig = Rig(reachesCarsOffTheList: false)
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()

        let answer = await rig.controller.castForShortcut()
        XCTAssertEqual(answer, .waiting)
        XCTAssertEqual(rig.runs, ["action=cast outcome=waiting"])
        XCTAssertEqual(rig.awaits, ["waiting"])
        let waiting = await rig.controller.snapshot
        XCTAssertNil(waiting.session)
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting)
        XCTAssertEqual(waiting.awaitedReceiver?.peer.identity, "HU-CAR")
        rig.addresses.set([Self.onTheCarsNetwork])
        rig.sink.comeOnline()
        try await waitUntil("它出现了：开投") { rig.starts.count == 2 }
        XCTAssertEqual(rig.starts, ["user", "user"])
        XCTAssertEqual(rig.awaits, ["waiting", "appeared"])
        try await rig.waitUntilStreaming(frame: 1)
        await rig.controller.stopCasting()
    }

    /// 等的那 60 秒里又运行了一次：还是等着同一台，不另起一头。
    func testRunningItAgainWhileWaitingKeepsWaitingForTheSameCar() async throws {
        let rig = Rig(reachesCarsOffTheList: false)
        try await rig.usedTheCarOnceAndStopped()
        rig.sink.goOffline()
        try await waitUntil("车机不在列表里了") { await rig.controller.snapshot.receivers.rows.isEmpty }

        let first = await rig.controller.castForShortcut()
        let second = await rig.controller.castForShortcut()
        XCTAssertEqual([first, second], [.waiting, .waiting])
        XCTAssertEqual(rig.awaits, ["waiting"], "第二次没有把等着的作废再等一遍")
        let stillWaiting = await rig.controller.snapshot
        XCTAssertEqual(stillWaiting.awaitedReceiver?.state, .waiting)
        await rig.controller.stopWaitingForReceiver()
    }
}

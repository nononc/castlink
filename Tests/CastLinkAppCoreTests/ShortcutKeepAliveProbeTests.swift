import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「快捷指令」里的「后台保活试验」（`CastController.probeKeepAliveForShortcut()`）：不投屏，只把保活照「一次
/// 投屏要开始了、App 在后台」那样点起来，保 120 秒，每 10 秒问一次还保不保着、记一笔（`shortcut.probe`），到点
/// 收掉。真机上看的是那一串记录断没断。
final class ShortcutKeepAliveProbeTests: XCTestCase {
    /// 听用例指挥的保活：被叫了哪几样记着；问「还保着吗」时怎么答可以定。
    private final class ScriptedKeepAlive: CastKeepAlive, @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        private var alive = true

        var calls: [String] { lock.withLock { entries } }
        func answer(_ alive: Bool) { lock.withLock { self.alive = alive } }

        func castWillStart() async { lock.withLock { entries.append("willStart") } }
        func castDidEnd() async { lock.withLock { entries.append("didEnd") } }
        func appDidEnterBackgroundWhileCasting() async -> Bool {
            lock.withLock {
                entries.append("background")
                return alive
            }
        }
        func appWillEnterForegroundWhileCasting() async { lock.withLock { entries.append("foreground") } }
    }

    private struct Rig {
        let world = World()
        let keepAlive = ScriptedKeepAlive()
        let controller: CastController

        init(wiresKeepAlive: Bool = true) {
            controller = CastController(
                CastEnvironment(
                    runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                    keepAlive: wiresKeepAlive ? keepAlive : nil))
        }

        var probes: [String] {
            world.notes.notes(about: "shortcut.probe").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        /// 钟往前走一格（10 秒），等那一格的那一笔记上。
        func tick(expecting count: Int) async throws {
            let notes = world.notes
            world.clock.advance(by: CastController.shortcutProbeTick)
            try await waitUntil("第 \(count) 笔记上了") { notes.notes(about: "shortcut.probe").count >= count }
        }

        func startCasting() async throws {
            let (controller, world) = (self.controller, self.world)
            world.startCar()
            await controller.startDiscovery()
            world.announceCar()
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        }
    }

    /// 「在后台开始投屏」先把保活点起来（和试验同一套，`shortcut.probe` 那一串照记）：经蓝牙向车机要热点的那
    /// 十几秒还没有投屏，不点的话进程撑不到要到。这一回没有可办的（没有用过的车机）：当场收掉，不白保两分钟。
    func testTheBackgroundCastLetsGoOfTheKeepAliveAtOnceWhenThereIsNothingToDo() async throws {
        let rig = Rig()
        let answer = await rig.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .noCar)
        try await waitUntil("点起来又收掉了") { rig.keepAlive.calls == ["willStart", "didEnd"] }
        XCTAssertEqual(rig.probes, ["state=started limitS=120", "state=released"])
        // 收掉之后那一串不再往下记。
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        XCTAssertEqual(rig.probes.count, 2)
    }

    /// 试验那一段保活不归「停止」管：点停止收的是「在后台开始投屏」点起来的那一段（`stopCasting`），试验照旧
    /// 保满、一格一格地记。
    func testStoppingDoesNotEndTheProbeOfTheKeepAliveTrial() async throws {
        let rig = Rig()
        let answer = await rig.controller.probeKeepAliveForShortcut()
        XCTAssertEqual(answer, .started)
        try await waitUntil("办完了「要开始了」") { rig.probes.contains("state=ready") }
        await rig.controller.stopCasting()
        XCTAssertFalse(rig.probes.contains("state=released"))
        XCTAssertEqual(rig.keepAlive.calls, ["willStart"], "没有替试验收保活")
        try await rig.tick(expecting: 3)
        XCTAssertEqual(rig.probes.last, "state=tick t=10 alive=1", "照旧一格一格地问")
    }

    /// 没接保活：不办，记一笔为什么。
    func testItIsNotTakenWithoutAKeepAlive() async throws {
        let unwired = Rig(wiresKeepAlive: false)
        let withoutKeepAlive = await unwired.controller.probeKeepAliveForShortcut()
        XCTAssertEqual(withoutKeepAlive, .unavailable)
        XCTAssertEqual(unwired.probes, ["state=not_taken reason=unwired"])
    }

    /// 平常的一遍：点起保活（和一次投屏要开始时叫的是同一声）→ 每 10 秒问一次、记一笔 → 满 120 秒收掉。
    /// 不开投屏。
    func testItHoldsTheKeepAliveForTwoMinutesNotingEveryTenSeconds() async throws {
        let rig = Rig()
        let answer = await rig.controller.probeKeepAliveForShortcut()
        XCTAssertEqual(answer, .started)
        try await waitUntil("保活点起来了") { rig.probes == ["state=started limitS=120", "state=ready"] }
        XCTAssertEqual(rig.keepAlive.calls, ["willStart"])

        for step in 1...12 {
            try await rig.tick(expecting: 2 + step)
            XCTAssertEqual(rig.probes[1 + step], "state=tick t=\(step * 10) alive=1")
        }
        try await waitUntil("到点收掉") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.probes.count, 15)
        XCTAssertEqual(
            rig.keepAlive.calls, ["willStart"] + Array(repeating: "background", count: 12) + ["didEnd"])
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session, "试验不开投屏")
        XCTAssertEqual(rig.world.notes.notes(about: "cast.start").count, 0)

        // 收掉之后可以再来一遍。
        let again = await rig.controller.probeKeepAliveForShortcut()
        XCTAssertEqual(again, .started)
    }

    /// 到点时经蓝牙向车机要的那一回还在办（车机冷启动得慢：后台里蓝牙听得久，听到之后连上、要到热点还要一阵，
    /// 加起来会超过这一段的时限）：不收，接着每 10 秒一笔——收了进程就被挂起，要到一半的热点没人接。那一回收了场
    /// 之后的下一格才收。
    func testItOutlastsTheLimitWhileTheCarIsStillBeingAskedOverBluetooth() async throws {
        let rig = Rig()
        _ = await rig.controller.probeKeepAliveForShortcut()
        try await waitUntil("保活点起来了") { rig.probes.count == 2 }
        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.searching))

        for step in 1...13 {
            try await rig.tick(expecting: 2 + step)
            XCTAssertEqual(rig.probes[1 + step], "state=tick t=\(step * 10) alive=1")
        }
        XCTAssertFalse(rig.probes.contains("state=done"), "\(rig.probes)")
        XCTAssertFalse(rig.keepAlive.calls.contains("didEnd"))

        await rig.controller.bluetoothConnection(.failed(.carNotHeard))
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("那一回收了场：下一格收掉") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.probes.suffix(2), ["state=tick t=140 alive=1", "state=done"])
        try await waitUntil("保活收了") { rig.keepAlive.calls.last == "didEnd" }
    }

    /// 多保的那一段有个头：蓝牙那一回万一一直报着「在办」不收场，到两倍时限也收——不让静音在后台一直播下去。
    func testTheExtraHoldForABluetoothAskIsCappedAtTwiceTheLimit() async throws {
        let rig = Rig()
        _ = await rig.controller.probeKeepAliveForShortcut()
        try await waitUntil("保活点起来了") { rig.probes.count == 2 }
        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.searching))

        for step in 1...23 { try await rig.tick(expecting: 2 + step) }
        XCTAssertFalse(rig.probes.contains("state=done"), "\(rig.probes.suffix(3))")
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("两倍时限到了：收掉") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.probes.suffix(2), ["state=tick t=240 alive=1", "state=done"])
        try await waitUntil("保活收了") { rig.keepAlive.calls.last == "didEnd" }
    }

    /// 保活说没保着（静音没播上）：照实记 `alive=0`，试验接着走完。
    func testWhenTheKeepAliveSaysItIsNotAliveTheNoteSaysSo() async throws {
        let rig = Rig()
        _ = await rig.controller.probeKeepAliveForShortcut()
        try await waitUntil("保活点起来了") { rig.probes.count == 2 }
        rig.keepAlive.answer(false)
        try await rig.tick(expecting: 3)
        XCTAssertEqual(rig.probes[2], "state=tick t=10 alive=0")
        rig.keepAlive.answer(true)
        try await rig.tick(expecting: 4)
        XCTAssertEqual(rig.probes[3], "state=tick t=20 alive=1")
    }

    /// 上一遍还没完、正投着：不另起一遍。
    func testItIsBusyWhileAnEarlierProbeOrACastIsUnderWay() async throws {
        let probing = Rig()
        _ = await probing.controller.probeKeepAliveForShortcut()
        let second = await probing.controller.probeKeepAliveForShortcut()
        XCTAssertEqual(second, .busy)
        // 头一遍「保活那一头办完了」那一笔是另起的一下记的，落在这一笔前面还是后面不一定：只看有没有。
        XCTAssertTrue(probing.probes.contains("state=not_taken reason=busy"), "\(probing.probes)")
        try await waitUntil("头一遍照常点起来") { probing.keepAlive.calls == ["willStart"] }

        let casting = Rig()
        try await casting.startCasting()
        let whileCasting = await casting.controller.probeKeepAliveForShortcut()
        XCTAssertEqual(whileCasting, .busy)
        XCTAssertEqual(casting.probes, ["state=not_taken reason=busy"])
        await casting.controller.stopCasting()
    }

    /// 两次问之间来过一次投屏、又收场了（保活已经跟着那一次收掉）：下一次问的时候试验也到此为止——不接着问一个
    /// 已经收掉的保活，到点也不再收它一遍。
    func testACastThatCameAndWentBetweenTwoTicksAlsoEndsTheProbe() async throws {
        let rig = Rig()
        _ = await rig.controller.probeKeepAliveForShortcut()
        try await waitUntil("保活点起来了") { rig.probes.count == 2 }
        try await rig.tick(expecting: 3)

        try await rig.startCasting()
        await rig.controller.stopCasting()
        try await waitUntil("那一次投屏把保活收了") { rig.keepAlive.calls.last == "didEnd" }
        let asked = rig.keepAlive.calls.filter { $0 == "background" }.count
        try await rig.tick(expecting: 4)
        XCTAssertEqual(rig.probes.last, "state=yielded")
        XCTAssertEqual(rig.probes.count, 4)
        XCTAssertEqual(rig.keepAlive.calls.filter { $0 == "background" }.count, asked, "没有再问")
        rig.world.clock.advance(by: CastController.shortcutProbeLimit)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.keepAlive.calls.filter { $0 == "didEnd" }.count, 1, "试验没有再收一遍")
    }

    /// 试验当中开始了一次投屏：试验到此为止，保活留给那一次投屏——试验不替它收（收了投屏就没有保活了）。
    func testACastStartingMidwayTakesTheKeepAliveOver() async throws {
        let rig = Rig()
        _ = await rig.controller.probeKeepAliveForShortcut()
        try await waitUntil("保活点起来了") { rig.probes.count == 2 }
        try await rig.tick(expecting: 3)

        try await rig.startCasting()
        let asked = rig.keepAlive.calls.filter { $0 == "background" }.count
        try await rig.tick(expecting: 4)
        XCTAssertEqual(
            rig.probes,
            ["state=started limitS=120", "state=ready", "state=tick t=10 alive=1", "state=yielded"])
        XCTAssertEqual(
            rig.keepAlive.calls.filter { $0 == "background" }.count, asked, "投屏开始之后不再替试验去问保活")
        XCTAssertFalse(rig.keepAlive.calls.contains("didEnd"), "保活还在给投屏用")
        let before = rig.probes.count
        rig.world.clock.advance(by: CastController.shortcutProbeLimit)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.probes.count, before, "让开之后不再记")
        await rig.controller.stopCasting()
        try await waitUntil("投屏收场时才收保活") { rig.keepAlive.calls.last == "didEnd" }
    }
}

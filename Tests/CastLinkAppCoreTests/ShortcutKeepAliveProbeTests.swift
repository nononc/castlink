import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「在后台开始投屏」先点起来的那一段保活（`CastController.castInBackgroundForShortcut()`）：还没有投屏的那一段
/// ——等车机出现、经蓝牙向车机要热点——靠它撑着进程。照「一次投屏要开始了、App 在后台」那样点起来，保 120 秒，
/// 每 10 秒问一次还保不保着、记一笔（`shortcut.probe`），到点收掉。真机上看的是那一串记录断没断。
final class ShortcutKeepAliveProbeTests: XCTestCase {
    /// 听用例指挥的保活：被叫了哪几样记着；问「还保着吗」时怎么答可以定。
    private final class ScriptedKeepAlive: CastKeepAlive, @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        private var observedCasts: [Int?] = []
        private var choices: [CastSettings.CallKeepAlive] = []
        private var alive = true

        var calls: [String] { lock.withLock { entries } }
        var audioScopes: [Int?] { lock.withLock { observedCasts } }
        func observeAudio(forCast number: Int?) { lock.withLock { observedCasts.append(number) } }
        var callKeepAliveScopes: [CastSettings.CallKeepAlive] { lock.withLock { choices } }
        func castKeepsRunningDuringCalls(with choice: CastSettings.CallKeepAlive) {
            lock.withLock { choices.append(choice) }
        }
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

        /// 这台车机投成过一次、用户停了，之后它不在网络上了；这时运行「在后台开始投屏」：这一回等它出现，还没有
        /// 投屏，保活点着。返回的是这一回之前保活被叫过的那几样有几个、`shortcut.probe` 记过几笔（那一次投屏的
        /// 不算在后面的核对里）。
        func aBackgroundRunWaitingForTheCar(
            file: StaticString = #filePath, line: UInt = #line
        ) async throws -> (calls: Int, probes: Int) {
            let (controller, world, keepAlive) = (self.controller, self.world, self.keepAlive)
            try await startCasting()
            await controller.stopCasting()
            try await waitUntil("那一次投屏收场、保活收了", file: file, line: line) {
                keepAlive.calls.last == "didEnd"
            }
            world.directory.withdraw(carServiceID)
            try await waitUntil("车机不在列表里了", file: file, line: line) {
                await controller.snapshot.receivers.rows.isEmpty
            }
            let before = (keepAlive.calls.count, probes.count)
            let answer = await controller.castInBackgroundForShortcut()
            XCTAssertEqual(answer, .waiting, "这一回等车机出现", file: file, line: line)
            let notes = world.notes
            try await waitUntil("保活点起来了", file: file, line: line) {
                notes.notes(about: "shortcut.probe").count == before.1 + 2
            }
            XCTAssertEqual(
                Array(probes.dropFirst(before.1)), ["state=started limitS=120", "state=ready"], file: file,
                line: line)
            return before
        }
    }

    func testCallAudioObservationBelongsToTheRealCastNotTheShortcutProbe() async throws {
        let rig = Rig()
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        XCTAssertEqual(rig.keepAlive.audioScopes, [1, nil], "只在第一遍真正投屏的起止各通知一次")
        for step in 1...12 {
            try await rig.tick(expecting: before.probes + 2 + step)
        }
        try await waitUntil("等车结束") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.keepAlive.audioScopes, [1, nil], "后台等车不监听通话")
        let session = await rig.controller.snapshot.session
        XCTAssertNil(session)
    }

    /// 设置里「通话期间保持运行」选着「使用定位」：定位只跟着真正的投屏——那一遍开投时报「使用定位」、收场时报
    /// 「关闭」。后台等车的那 120 秒只有保活、没有投屏（保活照样点着），从头到尾不报「使用定位」：不然车机一直
    /// 没出现，也白开两分钟定位。那一段点起来、收掉时报的都是「关闭」。
    func testLocationBelongsToTheRealCastNotTheShortcutProbe() async throws {
        let rig = Rig()
        var settings = await rig.controller.snapshot.settings
        settings.callKeepAlive = .location
        await rig.controller.updateSettings(settings)
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        XCTAssertEqual(
            rig.keepAlive.callKeepAliveScopes, [.location, .off, .off],
            "「使用定位」只在第一遍真正投屏开头报过一次；等车的这一段点起来时报的是「关闭」")
        XCTAssertEqual(
            Array(rig.keepAlive.calls.dropFirst(before.calls)), ["willStart"], "等车的这一段保活是点着的")
        for step in 1...12 {
            try await rig.tick(expecting: before.probes + 2 + step)
        }
        try await waitUntil("等车结束") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.keepAlive.callKeepAliveScopes, [.location, .off, .off, .off], "后台等车不开定位")
        let session = await rig.controller.snapshot.session
        XCTAssertNil(session)
    }

    /// 选着「播放静音」（默认）：后台等车的那一段虽然没有投屏，静音已经在保着进程——这一段点起来时就报「播放
    /// 静音」，通着电话上车的那一回静音也不让着，进程撑得到车机出现；这一段到点没投上，收掉时报「关闭」。
    func testTheShortcutProbePlaysSilentAudioThroughCallsWhenThatIsTheChoice() async throws {
        let rig = Rig()
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        XCTAssertEqual(
            rig.keepAlive.callKeepAliveScopes, [.silence, .off, .silence],
            "第一遍真正投屏的起止各报一次；等车的这一段点起来时再报「播放静音」")
        XCTAssertEqual(
            Array(rig.keepAlive.calls.dropFirst(before.calls)), ["willStart"], "等车的这一段保活是点着的")
        for step in 1...12 {
            try await rig.tick(expecting: before.probes + 2 + step)
        }
        try await waitUntil("等车结束") { rig.probes.last == "state=done" }
        XCTAssertEqual(
            rig.keepAlive.callKeepAliveScopes, [.silence, .off, .silence, .off], "到点没投上：撤掉")
    }

    /// 等车的那一段还没投上、人点了停止：这一段当场收掉，说过的「播放静音」一并撤掉。
    func testStoppingBeforeTheCarAppearsTakesTheProbesChoiceBack() async throws {
        let rig = Rig()
        _ = try await rig.aBackgroundRunWaitingForTheCar()
        XCTAssertEqual(rig.keepAlive.callKeepAliveScopes, [.silence, .off, .silence])
        await rig.controller.stopCasting()
        XCTAssertEqual(rig.probes.last, "state=released")
        XCTAssertEqual(rig.keepAlive.callKeepAliveScopes, [.silence, .off, .silence, .off])
    }

    /// 选着「关闭」：等车的那一段报的也是「关闭」，静音照旧让着通话。
    func testWithTheSettingOffTheShortcutProbeYieldsToCalls() async throws {
        let rig = Rig()
        var settings = await rig.controller.snapshot.settings
        settings.callKeepAlive = .off
        await rig.controller.updateSettings(settings)
        _ = try await rig.aBackgroundRunWaitingForTheCar()
        XCTAssertEqual(rig.keepAlive.callKeepAliveScopes, [.off, .off, .off])
    }

    /// 「在后台开始投屏」先把保活点起来（`shortcut.probe` 那一串照记）：经蓝牙向车机要热点的那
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

    /// 没接保活：不保，记一笔为什么。
    func testWithoutAKeepAliveNothingIsHeld() async throws {
        let unwired = Rig(wiresKeepAlive: false)
        let answer = await unwired.controller.castInBackgroundForShortcut()
        XCTAssertEqual(answer, .noCar)
        XCTAssertEqual(unwired.probes, ["state=not_taken reason=unwired"])
    }

    /// 平常的一遍：点起保活（和一次投屏要开始时叫的是同一声）→ 每 10 秒问一次、记一笔 → 满 120 秒收掉。
    func testItHoldsTheKeepAliveForTwoMinutesNotingEveryTenSeconds() async throws {
        let rig = Rig()
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        XCTAssertEqual(Array(rig.keepAlive.calls.dropFirst(before.calls)), ["willStart"])

        for step in 1...12 {
            try await rig.tick(expecting: before.probes + 2 + step)
            XCTAssertEqual(rig.probes[before.probes + 1 + step], "state=tick t=\(step * 10) alive=1")
        }
        try await waitUntil("到点收掉") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.probes.count, before.probes + 15)
        XCTAssertEqual(
            Array(rig.keepAlive.calls.dropFirst(before.calls)),
            ["willStart"] + Array(repeating: "background", count: 12) + ["didEnd"])
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session, "车机没出现：这一回没有投屏")
    }

    /// 到点时经蓝牙向车机要的那一回还在办（车机冷启动得慢：后台里蓝牙听得久，听到之后连上、要到热点还要一阵，
    /// 加起来会超过这一段的时限）：不收，接着每 10 秒一笔——收了进程就被挂起，要到一半的热点没人接。那一回收了场
    /// 之后的下一格才收。
    func testItOutlastsTheLimitWhileTheCarIsStillBeingAskedOverBluetooth() async throws {
        let rig = Rig()
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.searching))

        for step in 1...13 {
            try await rig.tick(expecting: before.probes + 2 + step)
            XCTAssertEqual(rig.probes[before.probes + 1 + step], "state=tick t=\(step * 10) alive=1")
        }
        XCTAssertFalse(rig.probes.contains("state=done"), "\(rig.probes)")
        XCTAssertNotEqual(rig.keepAlive.calls.last, "didEnd")

        await rig.controller.bluetoothConnection(.failed(.carNotHeard))
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("那一回收了场：下一格收掉") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.probes.suffix(2), ["state=tick t=140 alive=1", "state=done"])
        try await waitUntil("保活收了") { rig.keepAlive.calls.last == "didEnd" }
    }

    /// 多保的那一段有个头：蓝牙那一回万一一直报着「在办」不收场，到两倍时限也收——不让静音在后台一直播下去。
    func testTheExtraHoldForABluetoothAskIsCappedAtTwiceTheLimit() async throws {
        let rig = Rig()
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.searching))

        for step in 1...23 { try await rig.tick(expecting: before.probes + 2 + step) }
        XCTAssertFalse(rig.probes.contains("state=done"), "\(rig.probes.suffix(3))")
        rig.world.clock.advance(by: CastController.shortcutProbeTick)
        try await waitUntil("两倍时限到了：收掉") { rig.probes.last == "state=done" }
        XCTAssertEqual(rig.probes.suffix(2), ["state=tick t=240 alive=1", "state=done"])
        try await waitUntil("保活收了") { rig.keepAlive.calls.last == "didEnd" }
    }

    /// 保活说没保着（静音没播上）：照实记 `alive=0`，这一段接着走。
    func testWhenTheKeepAliveSaysItIsNotAliveTheNoteSaysSo() async throws {
        let rig = Rig()
        let before = try await rig.aBackgroundRunWaitingForTheCar()
        rig.keepAlive.answer(false)
        try await rig.tick(expecting: before.probes + 3)
        XCTAssertEqual(rig.probes[before.probes + 2], "state=tick t=10 alive=0")
        rig.keepAlive.answer(true)
        try await rig.tick(expecting: before.probes + 4)
        XCTAssertEqual(rig.probes[before.probes + 3], "state=tick t=20 alive=1")
    }
}

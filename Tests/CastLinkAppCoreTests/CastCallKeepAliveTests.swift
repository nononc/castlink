import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 记下控制器每一次说「这一遍投屏通话期间靠哪一样保持运行」的保活。
private final class ChoiceListeningKeepAlive: CastKeepAlive, @unchecked Sendable {
    private let lock = NSLock()
    private var said: [CastSettings.CallKeepAlive] = []

    var heard: [CastSettings.CallKeepAlive] { lock.withLock { said } }
    func castKeepsRunningDuringCalls(with choice: CastSettings.CallKeepAlive) {
        lock.withLock { said.append(choice) }
    }

    func castWillStart() async {}
    func castDidEnd() async {}
    func appDidEnterBackgroundWhileCasting() async -> Bool { true }
    func appWillEnterForegroundWhileCasting() async {}
}

/// 设置里的「通话期间保持运行」：控制器在实际开投的那一刻读它、告诉保活这一遍靠哪一样
/// （`CastKeepAlive.castKeepsRunningDuringCalls`），收场时说「关闭」。整条链路是真的：内容源 → 编排器 → 亿连宿
/// → 虚拟车机。
final class CastCallKeepAliveTests: XCTestCase {
    private func controller(_ world: World, _ keepAlive: ChoiceListeningKeepAlive) -> CastController {
        CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                keepAlive: keepAlive))
    }

    private func choose(_ choice: CastSettings.CallKeepAlive, _ controller: CastController) async {
        var settings = await controller.snapshot.settings
        settings.callKeepAlive = choice
        await controller.updateSettings(settings)
    }

    private func startCasting(_ world: World, _ controller: CastController) async throws {
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
    }

    /// 再投一次同一台车机并等到出画面（亿连宿对刚停掉的车机要留一小段冷却才再发邀请：等它挂上、拨过它）。
    private func castAgain(_ world: World, _ controller: CastController, sources: Int) async throws {
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let mark = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: mark)
        try await waitUntil("第 \(sources) 次出画面") {
            let snapshot = await controller.snapshot
            return world.captures.count == sources && isStreaming(snapshot)
        }
    }

    /// 选着「使用定位」开的投：开投时说「使用定位」，收场时说「关闭」。投着的时候改成别的档，这一遍不变——
    /// 下一遍才照新值。改了几时算数由控制器在开投那一刻定（和「投屏时传输声音」同一刻），不是保活那一头过后
    /// 再去读存着的设置：那样的话点了投屏、保活还没办完的那一小会儿里改选项，会改到已经开始的这一遍。
    func testACastKeepsTheChoiceItStartedWithAndAChangeCountsFromTheNextCast() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ChoiceListeningKeepAlive()
        let controller = controller(world, keepAlive)
        await choose(.location, controller)
        XCTAssertEqual(keepAlive.heard, [], "没在投：改选项不报")

        try await startCasting(world, controller)
        XCTAssertEqual(keepAlive.heard, [.location])
        await choose(.silence, controller)
        XCTAssertEqual(keepAlive.heard, [.location], "投着的时候改：这一遍不变")
        await controller.stopCasting()
        XCTAssertEqual(keepAlive.heard, [.location, .off], "收场：哪一样都不要了")

        try await castAgain(world, controller, sources: 2)
        XCTAssertEqual(keepAlive.heard, [.location, .off, .silence], "下一遍照新值")
        await choose(.off, controller)
        XCTAssertEqual(keepAlive.heard, [.location, .off, .silence], "投着的时候改：这一遍也不变")
        await controller.stopCasting()
        try await castAgain(world, controller, sources: 3)
        XCTAssertEqual(keepAlive.heard, [.location, .off, .silence, .off, .off])
        await controller.stopCasting()
        XCTAssertEqual(keepAlive.heard, [.location, .off, .silence, .off, .off, .off])
    }

    /// 不是用户停的、是这一遍自己结束的（内容源没了）：同样说「关闭」——不然定位一直开到下一遍投屏收场。
    func testACastThatEndsOnItsOwnAlsoSaysNothingIsNeededAnyMore() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ChoiceListeningKeepAlive()
        let controller = controller(world, keepAlive)
        await choose(.location, controller)
        try await startCasting(world, controller)
        XCTAssertEqual(keepAlive.heard, [.location])

        world.captures.latestCapture?.finish()
        try await waitUntil("这一遍结束了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        XCTAssertEqual(keepAlive.heard, [.location, .off])
    }

    /// 默认是「播放静音」：没动过这一项的，开投就说「播放静音」。
    func testByDefaultACastPlaysSilentAudioThroughCalls() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ChoiceListeningKeepAlive()
        let controller = controller(world, keepAlive)
        try await startCasting(world, controller)
        XCTAssertEqual(keepAlive.heard, [.silence])
        await controller.stopCasting()
        XCTAssertEqual(keepAlive.heard, [.silence, .off])
    }

    /// 选着「关闭」：每一遍开投都说「关闭」。
    func testWithTheSettingOffACastSaysSo() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ChoiceListeningKeepAlive()
        let controller = controller(world, keepAlive)
        await choose(.off, controller)
        try await startCasting(world, controller)
        XCTAssertEqual(keepAlive.heard, [.off])
        await controller.stopCasting()
        XCTAssertEqual(keepAlive.heard, [.off, .off])
    }

    /// 车机换了一档布局、内容源换不了尺寸，控制器自己把这一次停了重来：用户看来还是同一遍投屏。中间不说
    /// 「关闭」——多半是在后台重来的，定位关了在后台开不回来；重来的那一趟报的还是开投时的值，这当中改过选项
    /// 也不看。
    func testARestartForANewLayoutNeitherSaysOffNorRereadsTheSetting() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let keepAlive = ChoiceListeningKeepAlive()
        let controller = controller(world, keepAlive)
        await choose(.location, controller)
        try await startCasting(world, controller)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        XCTAssertEqual(keepAlive.heard, [.location])
        await choose(.silence, controller)

        car.setRequestedSize(width: 2348, height: 816)
        let dropped = world.dropTheSession()
        let reconnecting = await world.clock.pass(
            ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        await world.passTheInviteCooldown(since: reconnecting)
        try await waitUntil("重新开始的这一次出画面") {
            let snapshot = await controller.snapshot
            return world.captures.count == 2 && isStreaming(snapshot)
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        XCTAssertEqual(
            keepAlive.heard, [.location, .location], "重来的那一趟：还是开投时的那一档，中间没有「关闭」")

        await controller.stopCasting()
        XCTAssertEqual(keepAlive.heard, [.location, .location, .off])
    }
}

import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 预览用的每个定格场景，真的停在它说的那一刻；界面读出来的话也对。
final class DemoSceneTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    private func snapshot(_ world: DemoWorld) async -> CastSnapshot {
        await world.controller.snapshot
    }

    #if DEBUG
    func testSimulatorFixturesUseTheActualHomePresentationWithoutAdvancingDiscovery() async throws {
        XCTAssertNil(DemoScreen("unknown"))
        XCTAssertNil(DemoScreen("cars-xxx"))
        let variant = try XCTUnwrap(DemoScreen("joining-ax-en-dark"))
        XCTAssertTrue(variant.large && variant.english && variant.dark)
        for name in ["scan", "cars", "joining-ax", "browser", "detail"] {
            let sample = try XCTUnwrap(DemoScreen(name))
            let (world, state) = try await sample.freeze()
            let home = chinese.castHome(
                state, receiverProtocol: state.selectedReceiverProtocol,
                manualProtocols: DemoWorld.manualProtocols)
            let cars = chinese.carsAtHome(nil, home: home, snapshot: state, addsCars: true)
            let deck = chinese.homeDeck(home, cars: cars, snapshot: state)
            let hero = try XCTUnwrap(deck.featured, name)
            switch sample.page {
            case .scan:
                XCTAssertEqual(cars.scan?.meter?.count, "16 / 253")
                XCTAssertEqual(cars.scan?.tap, .stop)
                XCTAssertEqual(hero.title, "EC_MIRROR_0002")
                XCTAssertNotNil(deck.addCar)
                XCTAssertTrue(home.offersManualConnection)
            case .cars:
                XCTAssertEqual(deck.others.first?.title, "旅行车")
                XCTAssertTrue(deck.others.first?.canAct == true)
            case .joining:
                XCTAssertEqual(hero.subtitle, chinese.copy.bluetoothJoining)
                XCTAssertEqual(hero.joinWait, JoinWait(elapsedSeconds: 12, limitSeconds: 30))
                XCTAssertTrue(hero.cancelsConnection)
            case .browser, .detail:
                XCTAssertTrue(home.showsBrowserAddresses && hero.showsTitleActivity)
                XCTAssertTrue(hero.spokenLabel.contains(chinese.copy.statusWaitingForInCar))
                XCTAssertEqual(
                    chinese.castDetail(state, history: nil).status, chinese.copy.statusWaitingForInCar)
            default: XCTFail(name)
            }
            let source = await world.controller.snapshot
            XCTAssertNil(source.receiverScan, "进度只写入给 UI 的快照，不实际扫描")
            XCTAssertNil(source.session, "截图时不跑连接任务")
        }
    }

    func testSimulatorCarNamesMatchTheLanguageOfTheScreenAndTheSession() async throws {
        for (suffix, truck, wagon, family) in [
            ("", "皮卡", "旅行车", "家里的车"), ("-en", "Pickup", "Wagon", "Family car"),
        ] {
            let joining = try XCTUnwrap(DemoScreen("joining-ax" + suffix))
            let (_, state) = try await joining.freeze()
            XCTAssertEqual(state.session?.peer.name, truck)
            XCTAssertEqual(state.cars.first?.name, truck)
            let list = try XCTUnwrap(DemoScreen("cars" + suffix))
            let (_, snapshot) = try await list.freeze()
            XCTAssertEqual(snapshot.cars.map(\.name), ["EC_MIRROR_0002", wagon, family])
            XCTAssertEqual(snapshot.cars.compactMap { $0.receiver?.peer.name }, [wagon])
        }
    }

    /// iOS 16 的 sheet 会丢失预览传入的字号，造成 add-en 与 add-ax-en 除了时钟一模一样。
    func testPresentedConnectionFormsKeepTheSizeOfThePresentingScreen() throws {
        XCTAssertTrue(try XCTUnwrap(DemoScreen("add-ax-en")).large)
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/CastLinkRootView.swift"),
            encoding: .utf8)
        let code = source.filter { !$0.isWhitespace }
        for sheet in ["AddCarSheet", "WiFiEditorSheet", "ManualConnectionSheet"] {
            XCTAssertTrue(code.contains("\(sheet)(model:model).dynamicTypeSize(typeSize)"), sheet)
        }
    }

    func testWallpaperSimulatorUsesTheLastCarsExactSize() async throws {
        for page in [
            "single", "single-dark", "single-ax-en", "pair", "wallpaper", "manage", "pending", "studio",
        ] {
            let sample = try XCTUnwrap(DemoScreen(page), page)
            let (_, state) = try await sample.freeze()
            let last = try XCTUnwrap(state.lastReceiver)
            let key = ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity)
            XCTAssertEqual(state.interfaceSizes[key]?.pixelWidth, 1904)
            XCTAssertEqual(state.interfaceSizes[key]?.pixelHeight, 672)
            XCTAssertNil(state.session)
        }
    }
    #endif

    /// 刚打开：按默认的协议（注册的第一种）找车机，一台都还没有；车机浏览器要在设置里选了才出现。
    func testFirstLaunchSearchesTheDefaultProtocol() async throws {
        let world = try await DemoWorld.freeze(at: .firstLaunch)
        let first = await snapshot(world)
        XCTAssertEqual(first.selectedReceiverProtocol, SinkID("easyconn.reverse"))
        let layout = chinese.home(first)
        XCTAssertTrue(layout.nearby.isEmpty)
        XCTAssertTrue(layout.showsSearchHelp)
        XCTAssertEqual(layout.otherWays, [], "车机浏览器不是选定的协议，不列")

        await world.controller.selectReceiverProtocol(SinkID("browser.receiver"))
        try await world.waitUntil("车机浏览器出现") { !$0.receivers.rows.isEmpty }
        let browser = chinese.home(await snapshot(world))
        XCTAssertEqual(browser.otherWays.map { chinese.displayName(of: $0.peer) }, ["车机浏览器"])
    }

    func testCarNearby() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let layout = chinese.home(await snapshot(world))
        XCTAssertEqual(layout.nearby.map { chinese.displayName(of: $0.peer) }, ["我的车"])
        XCTAssertFalse(layout.showsSearchHelp)
    }

    func testLocalNetworkDenied() async throws {
        let world = try await DemoWorld.freeze(at: .localNetworkDenied)
        let layout = chinese.home(await snapshot(world))
        XCTAssertTrue(layout.localNetworkDenied)
        XCTAssertFalse(layout.showsSearchHelp)
    }

    func testConnectingStaysConnecting() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        try await Task.sleep(nanoseconds: 50_000_000)
        let session = await snapshot(world).session
        let connecting = try XCTUnwrap(session)
        XCTAssertEqual(connecting.phase, .connecting, "车机不应答、时钟不走：停在连接中")
        XCTAssertEqual(chinese.status(of: connecting.phase, receiver: connecting.peer).title, "正在连接")
    }

    func testCasting() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let session = await snapshot(world).session
        let casting = try XCTUnwrap(session)
        let status = chinese.status(of: casting.phase, receiver: casting.peer)
        XCTAssertEqual(status.title, "正在投屏")
        XCTAssertEqual(status.detail, "1904 × 672 · 60 帧/秒 · H.264")
        XCTAssertGreaterThan(casting.throughput.totalFrames, 0)
    }

    func testCastingToBrowser() async throws {
        let world = try await DemoWorld.freeze(at: .castingToBrowser)
        let current = await snapshot(world)
        let session = try XCTUnwrap(current.session)
        XCTAssertEqual(session.peer.sinkID.raw, "browser.receiver")
        XCTAssertEqual(chinese.status(of: session.phase, receiver: session.peer).title, "正在发送画面")
        XCTAssertEqual(
            chinese.browserAddresses(current.localAddresses, port: DemoWorld.browserReceiverPort).map(\.url),
            ["http://172.20.10.1:8080/", "http://192.168.1.23:8080/"])
    }

    func testFailedUnreachable() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        let current = await snapshot(world)
        XCTAssertNil(current.session)
        let failure = try XCTUnwrap(current.lastFailure)
        XCTAssertEqual(failure.stage, .link)
        XCTAssertEqual(failure.reason, .receiverUnreachable)
        XCTAssertEqual(chinese.failure(failure, receiver: nil).title, "无法连接车机")
    }

    /// 演示模式里屏幕一直在动：按给定的时钟送画面。这里用虚拟时钟一步步推。
    func testScreenKeepsMovingOnTheGivenClock() async throws {
        let clock = VirtualClock()
        let world = DemoWorld(clock: clock)
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        await world.controller.cast(
            to: try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" }))
        try await world.waitUntil("出画面") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }

        world.keepScreenMoving()
        var sent = 0
        for _ in 0..<200 where sent == 0 {
            clock.advance(by: .milliseconds(33))
            try await Task.sleep(nanoseconds: 2_000_000)
            await world.controller.refreshThroughput()
            sent = await world.controller.snapshot.session?.throughput.totalFrames ?? 0
        }
        world.stopScreen()
        XCTAssertGreaterThan(sent, 0, "时钟走起来，屏幕就一帧帧送出去")
        await world.controller.stopCasting()
    }

    /// 同一个世界里投了、停了、再投到同一台车：第二次也出画。亿连宿「同一台车刚收尾、再邀请前先等满冷却」
    /// （`EasyConnReverseSink.defaultInviteCooldown`，200 毫秒）这段按注入的钟睡——演示模式用系统钟会自己过去，
    /// 预览 / 测试用的虚拟钟不推就停在「连接中」。推过冷却之后第二次照样出画（预览世界里碰到过）。
    func testStoppingThenCastingAgainToTheSameCarReachesStreamingOnceTheCooldownIsUp() async throws {
        let clock = VirtualClock()
        let world = DemoWorld(clock: clock)
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "easyconn.reverse" }
        }
        let rows = await world.controller.snapshot.receivers.rows
        let row = try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "easyconn.reverse" })

        // 第一次：没有冷却（这台车还没收过尾），不推钟就出画。
        await world.controller.cast(to: row)
        try await world.waitUntil("第一次出画") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        await world.controller.stopCasting()
        try await world.waitUntil("停了") { $0.session == nil }

        // 第二次：冷却那一段趴在没推的钟上——先确认它真卡在「连接中」，再把钟推过冷却。
        await world.controller.cast(to: row)
        try await world.waitUntil("开始连第二次") { $0.session?.phase == .connecting }
        try await Task.sleep(nanoseconds: 50_000_000)
        let cooldown = try XCTUnwrap(EasyConnReverseSink.defaultInviteCooldown)
        let stillConnecting = await world.controller.snapshot.session?.phase
        XCTAssertEqual(stillConnecting, .connecting, "冷却没过：停在连接中")
        clock.advance(by: cooldown)
        try await world.waitUntil("冷却过了，第二次也出画") { snapshot in
            if case .streaming? = snapshot.session?.phase { return true }
            return false
        }
        let failure = await world.controller.snapshot.lastFailure
        XCTAssertNil(failure, "没有失败")
        await world.controller.stopCasting()
    }
}

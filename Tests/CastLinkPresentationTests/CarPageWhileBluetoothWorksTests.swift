import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkPresentation

/// 蓝牙那一头正替一台车机办着（查找、连接、配对、等热点，还没有哪一次投屏）的时候，首页它那一组的名字那一行
/// 照样点得进去，进去的那一页说的和那一组是同一句、给「停止投屏」，下面是它名下的设置。
///
/// 车机不在跟前时那一组一直是「正在通过蓝牙查找车机」，到蓝牙听满为止；这期间它名下的车机热点、屏幕 DPI 要看
/// 得到、改得了，不用先点「停止投屏」。清单是用例里现摆的；车名、身份、地址都是编的。
final class CarPageWhileBluetoothWorksTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let mine = ReceiverInterfaceSize.key(sinkID: easyConn.raw, identity: "HU-MINE")
    private static let wagon = ReceiverInterfaceSize.key(sinkID: easyConn.raw, identity: "HU-WAGON")

    /// 清单空着、没在投、没有刚才没成的；选的是亿连。
    private func nothingGoingOn() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.receivers = ReceiverList()
        snapshot.lastEnding = nil
        snapshot.lastReceiver = nil
        snapshot.lastReceiverEndpoint = nil
        snapshot.localAddresses = [Self.atHome]
        snapshot.cars = []
        snapshot.carSearch = CarSearch(network: CarSearch.Path(state: .searching))
        XCTAssertNil(snapshot.session, "前提：没在投")
        XCTAssertNil(snapshot.lastFailure, "前提：没有刚才没成的")
        return snapshot
    }

    /// 记着、没在网络上发现的一台。
    private func away(
        _ name: String, _ identity: String, last: Bool = false, usedAt: TimeInterval,
        activity: CarActivity = .none
    ) -> CarEntry {
        let key = ReceiverInterfaceSize.key(sinkID: Self.easyConn.raw, identity: identity)
        return CarEntry(
            id: key, name: name, sinkID: Self.easyConn, remembered: true,
            lastUsedAt: Date(timeIntervalSince1970: usedAt), isLastUsed: last, settingsKey: key,
            phoneIsOnItsNetwork: false, activity: activity)
    }

    /// 记着两台、都不在跟前；上次用的是「试驾车」。
    private func twoCarsAway(asking: CarActivity = .none, forTheLastCar: Bool = true) async throws
        -> CastSnapshot
    {
        var snapshot = try await nothingGoingOn()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [
            away("试驾车", "HU-MINE", last: true, usedAt: 300, activity: forTheLastCar ? asking : .none),
            away("旅行车", "HU-WAGON", usedAt: 200, activity: forTheLastCar ? .none : asking),
        ]
        return snapshot
    }

    private func cars(_ connection: BluetoothCarConnection?, _ snapshot: CastSnapshot) -> BluetoothCarHome {
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: nil)
        let order = CastPresentation.carTableOrder(
            CarTableOrder(), for: snapshot, connection: connection, bluetooth: .usable)
        return chinese.carsAtHome(
            connection, name: "TestCar-BT", home: home, snapshot: snapshot, bluetooth: .usable, order: order)
    }

    private struct NotACard: Error {}

    private func card(of key: String, in cars: BluetoothCarHome) throws -> BluetoothCarCard {
        let group = try XCTUnwrap(cars.table?.first { $0.id == key }, "前提：表里有这一台")
        guard case .card(let card) = group.body else {
            XCTFail("前提：这一组是蓝牙那一种样子")
            throw NotACard()
        }
        return card
    }

    /// 办到哪一步都点得进：算在上次用的那一台名下的（界面自己叫连接器的那一回），和控制器替另一台去要的。
    /// 没在办的那一台照旧点得进。
    func testTheGroupOfTheCarBeingAskedOpensItsPageAtEveryStep() async throws {
        for step in BluetoothCarConnection.Step.allCases {
            let connection = BluetoothCarConnection.working(step)
            let byTheConnector = cars(connection, try await twoCarsAway())
            let lastCar = try card(of: Self.mine, in: byTheConnector)
            XCTAssertEqual(lastCar.action, .stop, "前提：这一组正办着（\(step)）")
            XCTAssertEqual(lastCar.detailCarKey, Self.mine, "办着的时候也进得了它的车机页（\(step)）")
            XCTAssertNil(lastCar.detailRowID)
            XCTAssertEqual(try card(of: Self.wagon, in: byTheConnector).detailCarKey, Self.wagon)

            let forTheOther = cars(
                connection, try await twoCarsAway(asking: .bluetooth(step), forTheLastCar: false))
            let other = try card(of: Self.wagon, in: forTheOther)
            XCTAssertEqual(other.action, .stop, "前提：控制器替另一台去要的，那一组在它名下（\(step)）")
            XCTAssertEqual(other.detailCarKey, Self.wagon, "办着的时候也进得了它的车机页（\(step)）")
            XCTAssertEqual(try card(of: Self.mine, in: forTheOther).detailCarKey, Self.mine)
        }
    }

    /// 蓝牙里听到、认不出是哪一台的那一组名下什么都没有：办着的时候照旧不是能点进去的。
    func testTheGroupOfACarNobodyKnowsStillOpensNothing() async throws {
        let snapshot = try await nothingGoingOn()
        let home = cars(.working(.asking), snapshot)
        XCTAssertNil(home.table, "前提：清单空着，没有那张表")
        let card = try XCTUnwrap(home.card)
        XCTAssertEqual(card.action, .stop)
        XCTAssertNil(card.detailCarKey)
        XCTAssertNil(card.detailRowID)
    }

    /// 进去的那一页：名字是那一组的名字，那一句是那一组此刻那一句，按钮是「停止投屏」——停的是蓝牙那一头
    /// （`CastDetail.stopsBluetoothAsk`）。别的车机那一页照旧（没在投，这一页没有按钮）。
    func testThePageSaysWhatTheGroupSaysAndOffersStop() async throws {
        for step in BluetoothCarConnection.Step.allCases {
            let snapshot = try await twoCarsAway(asking: .bluetooth(step))
            let home = cars(.working(step), snapshot)
            let group = try card(of: Self.mine, in: home)

            let mine = try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: snapshot))
            XCTAssertFalse(mine.isListed, "前提：它不在清单里")
            let asking = try XCTUnwrap(
                chinese.bluetoothAsk(inDetailsOf: mine.row, rowID: nil, carKey: Self.mine, at: home),
                "这一页说的就是正办着的那一台（\(step)）")
            XCTAssertEqual(asking, group)
            let page = chinese.castDetail(
                snapshot, history: nil, receiver: mine.row, receiverIsListed: false, savedWiFi: nil,
                bluetoothIsAsking: true, asking: asking)
            XCTAssertEqual(page.title, "试驾车")
            XCTAssertEqual(page.status, group.subtitle, "和首页那一组同一句（\(step)）")
            XCTAssertEqual(page.state, .busy)
            XCTAssertEqual(page.action, .stop)
            XCTAssertTrue(page.stopsBluetoothAsk, "停的是蓝牙那一头")
            XCTAssertNil(page.explanation)

            let wagon = try XCTUnwrap(chinese.carDetails(forKey: Self.wagon, in: snapshot))
            XCTAssertNil(
                chinese.bluetoothAsk(inDetailsOf: wagon.row, rowID: nil, carKey: Self.wagon, at: home),
                "另一台那一页说的不是正办着的那一台（\(step)）")
            let other = chinese.castDetail(
                snapshot, history: nil, receiver: wagon.row, receiverIsListed: false, savedWiFi: nil,
                bluetoothIsAsking: true, asking: nil)
            XCTAssertEqual(other.status, "未在投屏")
            XCTAssertNil(other.action)
            XCTAssertFalse(other.stopsBluetoothAsk)
        }
        let looking = cars(.working(.searching), try await twoCarsAway(asking: .bluetooth(.searching)))
        XCTAssertEqual(try card(of: Self.mine, in: looking).subtitle, "正在通过蓝牙查找车机")
    }

    /// 那一页上它名下的设置照样在、改得了：车机热点读写的是它自己的键，「自动连接」摆着。「删除此车机」摆着、
    /// 灰着，下面那一句和正在投它时一样——先停下再删。别的车机那一页的照旧点得了。
    func testItsSettingsStayEditableOnThatPage() async throws {
        var snapshot = try await twoCarsAway(asking: .bluetooth(.searching))
        if snapshot.selectedSource?.isInCarInterface != true {
            snapshot.selectedSource = snapshot.sources.first { $0.isInCarInterface }
        }
        let mine = try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: snapshot))
        XCTAssertEqual(chinese.settingsCar(about: mine.row, in: snapshot), mine.row)
        let saved = [Self.mine: CarWiFiSummary(networkName: "Car-AP-TEST", hasPassword: true)]
        let hotspot = try XCTUnwrap(chinese.receiverWiFi(of: mine.row.peer, in: snapshot, savedWiFi: saved))
        XCTAssertEqual(hotspot.receiverKey, Self.mine)
        XCTAssertEqual(hotspot.value, "Car-AP-TEST")
        XCTAssertTrue(hotspot.isEditable)
        let management = try XCTUnwrap(
            chinese.carManagement(about: mine.row, in: snapshot, bluetoothIsAskingForIt: true))
        XCTAssertEqual(management.receiverKey, Self.mine)
        XCTAssertFalse(management.canDelete, "蓝牙那一头正替它办着：先停下再删")
        XCTAssertEqual(management.deleteDisabledNote, "正在连接或投屏时无法删除。")

        let wagon = try XCTUnwrap(chinese.carDetails(forKey: Self.wagon, in: snapshot))
        let other = try XCTUnwrap(chinese.carManagement(about: wagon.row, in: snapshot))
        XCTAssertTrue(other.canDelete)
        XCTAssertNil(other.deleteDisabledNote)
    }

    /// 车机在清单里、蓝牙那一头正替它要热点（试投没等来手机之后）：那一组并着它那一行，办着的时候点进去是
    /// 清单里这一台的详情，那一页同样说那一组那一句、给「停止投屏」。
    func testAListedCarBeingAskedOpensItsOwnDetails() async throws {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.cars = []
        let failed = try XCTUnwrap(snapshot.failedPeer)
        let own = try XCTUnwrap(snapshot.receivers.rows.first { $0.peer.id == failed.id }, "前提：它在清单里")
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        let cars = chinese.carsAtHome(
            .working(.asking), name: "TestCar-BT", home: home, snapshot: snapshot, bluetooth: .usable)
        let group = try XCTUnwrap(cars.card)
        XCTAssertEqual(group.action, .stop, "前提：那一组正办着")
        XCTAssertEqual(group.detailRowID, own.peer.id, "办着的时候也点得进这台车机的详情")

        let asking = try XCTUnwrap(
            chinese.bluetoothAsk(inDetailsOf: own, rowID: own.peer.id, carKey: nil, at: cars))
        let page = chinese.castDetail(
            snapshot, history: nil, receiver: own, savedWiFi: [:], bluetoothIsAsking: true, asking: asking)
        XCTAssertEqual(page.title, group.title)
        XCTAssertEqual(page.status, chinese.copy.bluetoothAsking)
        XCTAssertEqual(page.state, .busy)
        XCTAssertEqual(page.action, .stop)
        XCTAssertTrue(page.stopsBluetoothAsk)
    }

    /// 人在那一页上、蓝牙要到了热点、投屏起来了（还在暂定的那一台上，没在网络上认出车机）：这一次是替它起的
    /// （`CarInDetails.hostsTheCast`），那一页跟着说这一次——界面照没带着哪一行的详情画（`receiver` 为 nil），名字
    /// 还是它的，按钮是平常的「停止投屏」。没有投屏的时候不算。
    func testOnceTheCastStartsForItThePageFollowsTheCast() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let session = try XCTUnwrap(snapshot.session)
        XCTAssertEqual(session.peer.sinkID, Self.easyConn, "前提：演示里投的是亿连那一种")
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.receivers = ReceiverList()
        snapshot.lastReceiver = RememberedReceiver(
            sinkID: Self.easyConn.raw, identity: "HU-MINE", name: "试驾车")
        snapshot.cars = [
            away(
                "试驾车", "HU-MINE", last: true, usedAt: 300,
                activity: .joiningHotspot(elapsedSeconds: 3, limitSeconds: 30, hotspot: .fromBluetooth)),
            away("旅行车", "HU-WAGON", usedAt: 200),
        ]
        XCTAssertNotEqual(CastPresentation.wifiKey(for: session.peer), Self.mine, "前提：投着的那一台不带它的身份")

        let mine = try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: snapshot))
        XCTAssertTrue(mine.hostsTheCast, "这一次投屏是替它起的")
        let page = chinese.castDetail(snapshot, history: nil, receiver: nil, savedWiFi: nil)
        XCTAssertEqual(page.title, "试驾车")
        XCTAssertEqual(page.action, .stop)
        XCTAssertFalse(page.stopsBluetoothAsk, "有投屏了：停的是这一次投屏")

        let wagon = try XCTUnwrap(chinese.carDetails(forKey: Self.wagon, in: snapshot))
        XCTAssertFalse(wagon.hostsTheCast, "另一台没有投屏算在它名下")

        var idle = snapshot
        idle.session = nil
        XCTAssertFalse(try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: idle)).hostsTheCast)
    }

    /// 人在那一页上、那一回没要到，App 不等人点、自己接着办（等着再试、再经蓝牙去要，`CastSnapshot.autoRetry`）：
    /// 那一轮也是替它办的（清单里它那一项写着 `.retrying`），那一页顶上照旧跟着说——界面照没带着哪一行的详情
    /// 画，说的是 App 正自己接着办的那一句、给「停止投屏」。不然首页它那一组转着圈，这一页却写着「未在投屏」、
    /// 没有按钮。它名下的设置、「删除此车机」照旧是它自己的。
    func testThePageFollowsTheRoundTheAppCarriesOnByItself() async throws {
        var snapshot = try await twoCarsAway()
        let provisional = DiscoveredPeer(
            id: "bluetooth", name: "车机", sinkID: Self.easyConn, origin: .bluetooth)
        snapshot.autoRetry = AutoRetry(
            peer: provisional, step: .waiting(secondsLeft: 4), retriesDone: 0, limit: 3)
        snapshot.cars = [
            away(
                "试驾车", "HU-MINE", last: true, usedAt: 300,
                activity: .retrying(.waiting(secondsLeft: 4), retriesDone: 0, limit: 3)),
            away("旅行车", "HU-WAGON", usedAt: 200),
        ]
        let mine = try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: snapshot))
        XCTAssertTrue(mine.hostsTheCast, "App 自己接着办的那一轮是替它办的")
        let page = chinese.castDetail(snapshot, history: nil, receiver: nil, savedWiFi: nil)
        XCTAssertEqual(page.state, .busy)
        XCTAssertEqual(page.action, .stop)
        XCTAssertFalse(page.stopsBluetoothAsk, "停的是 App 自己接着办的那一轮")
        // 设置那几组还是它自己的：照它那一行问。
        XCTAssertEqual(chinese.settingsCar(about: mine.row, in: snapshot), mine.row)
        XCTAssertEqual(chinese.carManagement(about: mine.row, in: snapshot)?.receiverKey, Self.mine)

        let wagon = try XCTUnwrap(chinese.carDetails(forKey: Self.wagon, in: snapshot))
        XCTAssertFalse(wagon.hostsTheCast)
        snapshot.autoRetry = nil
        XCTAssertFalse(try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: snapshot)).hostsTheCast)
    }

    /// 界面那一层的接线（只在 Mac 上编得到，这里照源文件钉住）：详情页拿和首页同一份去认那一组、把它交给
    /// `castDetail`；投屏替它起来了照没带着哪一行画；「停止投屏」停蓝牙那一头还是停投屏照那一页说的分。
    func testTheDetailViewIsWiredToTheHomeGroup() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = { (path: String) in
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let detail = try source("Sources/AppUI/Views/CastDetailView.swift")
        for wired in [
            "let car = Self.subject(tapped: tapped, carKey: carKey, model: model)",
            "let receiver = car.flatMap { $0.hostsTheCast ? nil : $0.row }",
            // 顶上跟着那一次投屏说的时候，设置那几组还是照这台车机自己那一行问。
            "let owner = receiver ?? car?.row",
            "let settingsCar = model.presentation.settingsCar(about: owner, in: model.snapshot)",
            "about: owner, in: model.snapshot, bluetoothIsAskingForIt: detail.stopsBluetoothAsk)",
            "inCarInterfaceSection(settingsCar)",
            "inDetailsOf: receiver, rowID: receiverID, carKey: carKey, at: model.carsAtHome(model.castHome)",
            "bluetoothIsAsking: bluetoothIsAsking, asking: asking)",
            "if detail.stopsBluetoothAsk { model.stopBluetoothCar() } else { model.stopCasting() }",
        ] {
            XCTAssertTrue(detail.contains(wired), "CastDetailView.swift 缺少接线：\(wired)")
        }
        let home = try source("Sources/AppUI/Views/HomeView.swift")
        for wired in ["let home = model.castHome", "let cars = model.carsAtHome(home)"] {
            XCTAssertTrue(home.contains(wired), "HomeView.swift 缺少接线：\(wired)")
        }
    }

    /// 那一页说不说蓝牙那一组的话，只看那一组是不是正办着：听到了、没要到停下了的不算（那一页照旧）。
    func testOnlyAWorkingGroupSpeaksOnThePage() async throws {
        let snapshot = try await twoCarsAway()
        let mine = try XCTUnwrap(chinese.carDetails(forKey: Self.mine, in: snapshot))
        for connection in [
            BluetoothCarConnection.none, .notHeard(stillListening: true), .heard(name: "TestCar-BT"),
            .failed(.carNotHeard),
        ] {
            XCTAssertNil(
                chinese.bluetoothAsk(
                    inDetailsOf: mine.row, rowID: nil, carKey: Self.mine, at: cars(connection, snapshot)),
                "\(connection)")
        }
    }
}

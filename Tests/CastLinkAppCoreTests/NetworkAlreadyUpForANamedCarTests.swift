import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 经蓝牙替清单里**点了名的一台**去要，车机答「网已经通了」（没给热点）回来开投
/// （`CastController.castToCarAlreadyOnTheNetwork`）：投的只能是点名的那一台。
///
/// - 它此刻不在清单里、清单里是宣告着**别的编号**的另一台：不投那一台。出过的事：点名的不在就取清单里头一行，
///   头一行是别人的车。
/// - 它正在删、蓝牙那一头正被叫停：不接（带着热点回来的那一种早就不接）。
/// - 用户接手了（点了停止），蓝牙那一头还没停下：这一回不算数了，不接。
/// - 点名的那一台在清单里：投它，哪怕它不排在头一行。清单里只有一行没宣告编号的：可能就是它，照旧投。没点名的
///   （界面自己叫连接器的那一种）照旧取头一行。
final class NetworkAlreadyUpForANamedCarTests: XCTestCase {
    private static let easyConn = ServiceType("_EasyConn._tcp")

    private final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        private var held: OneShotSignal?
        private var waiting = 0
        var all: [String] { lock.withLock { said } }
        func add(_ what: String) { lock.withLock { said.append(what) } }

        /// 之后叫停蓝牙那一头的都停在半路（那一头停得慢），直到 `releaseStops()`。
        func holdStops() { lock.withLock { held = OneShotSignal() } }
        var stopsParked: Int { lock.withLock { waiting } }
        func releaseStops() {
            let signal = lock.withLock { () -> OneShotSignal? in
                defer { held = nil }
                return held
            }
            signal?.fire()
        }

        func stop() async {
            let signal = lock.withLock { () -> OneShotSignal? in
                said.append("stop")
                if held != nil { waiting += 1 }
                return held
            }
            guard let signal else { return }
            _ = await signal.wait()
            lock.withLock { waiting -= 1 }
        }
    }

    /// 两台用过的车机（甲是上次用的，乙更早用过，名下都记着蓝牙记号）都不在网络上；名下都没存着热点、手机也
    /// 不在它们的网上——点它们走的是经蓝牙去要，出现在清单里也不自动连。
    private struct Rig: Sendable {
        let world = World()
        let asks = Asks()
        let controller: CastController
        let (first, second): (String, String)

        init() throws {
            let sink = world.sink.id
            let one = DiscoveredPeer(id: "192.168.43.1:10930", name: "甲", sinkID: sink, identity: "HU-1")
            let two = DiscoveredPeer(id: "192.168.50.1:10930", name: "乙", sinkID: sink, identity: "HU-2")
            let cars = RememberedCars(store: world.store)
            cars.used(two, at: Date(timeIntervalSince1970: 1_800_000_000))
            cars.used(one, at: Date(timeIntervalSince1970: 1_800_000_600))
            ReceiverMemory(store: world.store).remember(one)
            (first, second) = (ReceiverInterfaceSize.key(for: one), ReceiverInterfaceSize.key(for: two))
            for (key, device) in [(first, "sha256:aaaa0000"), (second, "sha256:0a1b2c3d")] {
                world.store.set(
                    try JSONEncoder().encode(BluetoothCarMarks(device: device)),
                    forKey: BluetoothCarConnector.marksKeyPrefix + key)
            }
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store)
            environment.allowsBluetoothCast = true
            environment.carListProtocols = [sink]
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false },
                askCar: { [asks] in asks.add("asked") },
                stopAsking: { [asks] in await asks.stop() },
                aim: { _ in })
            controller = CastController(environment)
        }

        /// 一台车机出现在网络上（只是广播）。`huid` 为 nil：它不宣告编号。
        func list(_ name: String, at address: String, huid: String?) {
            var txt = ["ec_name": name, "port": "10930"]
            if let huid { txt["huid"] = huid }
            world.directory.publish(
                ServiceInstance(
                    id: ServiceInstanceID(name: name, type: NetworkAlreadyUpForANamedCarTests.easyConn),
                    addresses: [address], port: 49850, txt: txt))
        }

        func listed(_ count: Int) async throws {
            try await waitUntil("清单里有 \(count) 行") {
                await controller.snapshot.receivers.rows.count == count
            }
        }

        var starts: Int { world.notes.notes(about: "cast.start").count }
        /// 每一次开投投的是哪个地址。看这个、不看快照里此刻有没有会话：这里的地址上没有真的车机，连不上的那
        /// 一次转眼就收场，挤着跑的时候快照里已经没有它了。
        var startedAt: [String?] { world.notes.notes(about: "cast.start").map { $0["peer"] } }
        var notTaken: [String?] {
            world.notes.notes(about: "ble.cast.stage").filter { $0["stage"] == "not_taken" }.map {
                $0["reason"]
            }
        }

        /// 蓝牙那一头回来说「车机的网已经通了」。
        func theCarSaysTheNetworkIsUp() async -> BluetoothCarCastAnswer {
            await controller.castToCarAlreadyOnTheNetwork(via: world.sink.id)
        }
    }

    /// 替乙要着，乙不在清单里，清单里只有一台没用过的丙（宣告着自己的编号）：「网已经通了」回来不投丙。
    func testTheOtherCarListedIsNotCastWhenTheNamedOneIsNot() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.handing))
        XCTAssertEqual(rig.asks.all, ["asked"], "前提：替乙要着")

        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .notTaken, "清单里的是另一台车：不投")
        XCTAssertEqual(rig.notTaken, ["asked_car_not_listed"])
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session, "没有投屏替丙起来")
        XCTAssertEqual(rig.starts, 0)
        await rig.controller.stopCasting()
    }

    /// 乙的数据删完了、正叫蓝牙那一头停下（那一头停得慢）的当口，替乙要的那一回回来说「网已经通了」：不接
    /// ——这时已经认不出是替谁要的，接了投的就是清单里碰巧排在头一行的丙。
    func testTheNetworkBeingUpIsNotTakenWhileTheAskOfTheDeletedCarIsBeingStopped() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.handing))
        rig.asks.holdStops()
        let controller = rig.controller
        let second = rig.second
        let deleting = Task { await controller.deleteCar(receiverKey: second) }
        try await waitUntil("删完了，正叫蓝牙那一头停下") { rig.asks.stopsParked == 1 }

        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .notTaken)
        XCTAssertEqual(rig.notTaken, ["deleting"])
        XCTAssertEqual(rig.starts, 0)
        rig.asks.releaseStops()
        let deleted = await deleting.value
        XCTAssertTrue(deleted)
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertEqual(after.cars.map(\.id).contains(second), false)
    }

    /// 替乙要着的时候用户点了停止，蓝牙那一头还没停下，那一回回来说「网已经通了」：不接，丙不投。那一头停下
    /// 之后，界面自己叫连接器要的那一回（没点名）照旧接、投清单里的头一行。
    func testTheNetworkBeingUpIsNotTakenOnceTheUserStoppedTheNamedAsk() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.handing))
        rig.asks.holdStops()
        let controller = rig.controller
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("点了停止，正叫蓝牙那一头停下") { rig.asks.stopsParked == 1 }

        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .notTaken, "用户不要了：这一回不算数")
        XCTAssertEqual(rig.notTaken, ["taken_over"])
        XCTAssertEqual(rig.starts, 0)
        rig.asks.releaseStops()
        await stopping.value
        let stopped = await rig.controller.snapshot
        XCTAssertNil(stopped.session)

        // 那一头停下了。之后界面自己叫连接器要了一回（蓝牙里听到、认不出是哪一台的那一组），车机说网通了。
        await rig.controller.bluetoothConnection(.none)
        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.handing))
        let later = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(later, .taken, "没点名的：照旧投清单里的头一行")
        XCTAssertEqual(rig.startedAt, ["192.168.60.1:10930"], "投的是丙那一行")
        await rig.controller.stopCasting()
    }

    /// 连接器报了「没在办」（那一回收了场）之后，再回来的「网已经通了」不再照「被接手的那一回」拦着。
    func testOnceTheConnectorSaysTheStoppedAskIsOverLaterAnswersAreTakenAgain() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.asking))
        await rig.controller.stopCasting()
        await rig.controller.bluetoothConnection(.none)

        let later = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(later, .taken)
        XCTAssertEqual(rig.notTaken, [])
        await rig.controller.stopCasting()
    }

    /// 被接手之后，连接器还没来得及报「没在办」，用户又点起头了一回（蓝牙里听到的那一组，没点名）：新的这一回
    /// 回来的「网已经通了」照接，不照上一回「被接手了」拦着。
    func testANewAskBegunAfterTheStoppedOneIsTakenBeforeTheConnectorSaidItWasOver() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.asking))
        await rig.controller.stopCasting()

        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.handing))
        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .taken, "新起头的一回：照接")
        XCTAssertEqual(rig.notTaken, [])
        XCTAssertEqual(rig.startedAt, ["192.168.60.1:10930"])
        await rig.controller.stopCasting()
    }

    /// 被接手的那一回，连接器报的是「没办成」（不是「没在办」）：也是收了场，之后再回来的「网已经通了」照接。
    func testOnceTheStoppedAskIsReportedFailedLaterAnswersAreTakenAgain() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.asking))
        await rig.controller.stopCasting()
        await rig.controller.bluetoothConnection(.failed(.carNotReached))

        let later = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(later, .taken)
        XCTAssertEqual(rig.notTaken, [])
        await rig.controller.stopCasting()
    }

    /// 点名的乙在清单里，排在它前面的还有一台丙：投的是乙。
    func testTheNamedCarIsCastEvenWhenAnotherIsListedAheadOfIt() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        rig.list("乙", at: "192.168.50.1", huid: "HU-2")
        try await rig.listed(2)
        let rows = await rig.controller.snapshot.receivers.rows
        XCTAssertEqual(rows.map(\.peer.identity), ["HU-3", "HU-2"], "前提：丙排在乙前面")
        // 点乙：名下没存着热点、手机不在它的网上，走的是经蓝牙去要（点了名）。
        await rig.controller.cast(toCar: rig.second)
        XCTAssertEqual(rig.asks.all, ["asked"], "前提：替乙要着")
        await rig.controller.bluetoothConnection(.working(.handing))

        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.50.1:10930"], "投的是点名的那一台（乙的地址）")
        await rig.controller.stopCasting()
    }

    /// 点名的乙不在清单里，清单里只有一行没宣告编号的：可能就是它（握手里才知道），照旧投。
    func testARowThatAnnouncesNoNumberIsStillTriedForTheNamedCar() async throws {
        let rig = try Rig()
        await rig.controller.startDiscovery()
        rig.list("车机", at: "192.168.50.1", huid: nil)
        try await rig.listed(1)
        await rig.controller.cast(toCar: rig.second)
        XCTAssertEqual(rig.asks.all, ["asked"], "前提：替乙要着")
        await rig.controller.bluetoothConnection(.working(.handing))

        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.50.1:10930"])
        await rig.controller.stopCasting()
    }
}

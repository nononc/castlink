import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 一道可以关上的门：关着的时候 `pass()` 停住，直到 `open()`；所在任务被取消也放它走。
private final class Door: @unchecked Sendable {
    private let lock = NSLock()
    private var shut: OneShotSignal?
    private var waiting = 0

    func close() { lock.withLock { shut = OneShotSignal() } }
    /// 正停在门口的有几个。
    var parked: Int { lock.withLock { waiting } }

    func open() {
        let held = lock.withLock { () -> OneShotSignal? in
            defer { shut = nil }
            return shut
        }
        held?.fire()
    }

    func pass() async {
        let held = lock.withLock { () -> OneShotSignal? in
            if shut != nil { waiting += 1 }
            return shut
        }
        guard let held else { return }
        _ = await held.wait()
        lock.withLock { waiting -= 1 }
    }
}

/// 钥匙串那一头的替身：`clear` 可以叫它停在半路（等放行），可以叫它失败一回。别的什么都不存。
final class SlowCarWiFiStore: CarWiFiStore, @unchecked Sendable {
    struct Refused: Error {}

    private let lock = NSLock()
    private let door = Door()
    private var failsNext = false

    /// 之后的 `clear` 都停住，直到 `releaseClears()`。
    func holdClears() { door.close() }
    /// 正停在 `clear` 里的有几个。
    var clearsParked: Int { door.parked }
    /// 下一次 `clear`（放行之后）失败。
    func failNextClear() { lock.withLock { failsNext = true } }
    func releaseClears() { door.open() }

    func summaries() async -> [String: CarWiFiSummary] { [:] }
    func credentials(for receiver: String) async throws -> CarWiFiCredentials? { nil }
    func save(networkName: String, password: String?, for receiver: String) async throws {}

    func clear(for receiver: String) async throws {
        await door.pass()
        let fails = lock.withLock { () -> Bool in
            defer { failsNext = false }
            return failsNext
        }
        if fails { throw Refused() }
    }
}

/// 删一台车机，只收它自己名下正办着的事：
///
/// - 替**另一台**经蓝牙要着热点的那一回不动——删的是上次用的那一台也一样。出过的事：删甲（上次用的），替乙要着
///   的那一回被当成甲的一起清了，要来的热点带回来开投时认不出是替乙要的。
/// - 删它的那一下要等钥匙串回话。这当口替**它**要来的热点带回来开投：不接。出过的事：接了，投屏替它连了起来，
///   随后删除又答「删掉了」——同一台车机又是删掉了、又正在连。
/// - 钥匙串没删成：什么都不动，它还在，照旧可以投、可以再删。
final class DeleteCarAmongBluetoothAsksTests: XCTestCase {
    private static let hotspot = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")

    private final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private let door = Door()
        private var said: [String] = []
        var all: [String] { lock.withLock { said } }
        func add(_ what: String) { lock.withLock { said.append(what) } }

        /// 之后叫停蓝牙那一头的都停在半路（那一头停得慢），直到 `releaseStops()`。
        func holdStops() { door.close() }
        /// 正停在「叫停」里的有几个。
        var stopsParked: Int { door.parked }
        func releaseStops() { door.open() }

        func stop() async {
            add("stop")
            await door.pass()
        }
    }

    /// 两台用过的车机都不在网络上：甲是上次用的，乙更早用过，名下都记着蓝牙记号。
    private struct Rig: Sendable {
        let world = World()
        let asks = Asks()
        let wifi = SlowCarWiFiStore()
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
            environment.carWiFi = wifi
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false },
                askCar: { [asks] in asks.add("asked") },
                stopAsking: { [asks] in await asks.stop() },
                aim: { _ in })
            controller = CastController(environment)
        }

        func activities() async -> [String: CarActivity] {
            var byCar: [String: CarActivity] = [:]
            for car in await controller.snapshot.cars { byCar[car.id] = car.activity }
            return byCar
        }

        var starts: Int { world.notes.notes(about: "cast.start").count }
        var notTaken: [String?] {
            world.notes.notes(about: "ble.cast.stage").filter { $0["stage"] == "not_taken" }.map {
                $0["reason"]
            }
        }

        /// 蓝牙那一头要到了热点、带回来开投。
        func theHotspotArrives() async -> BluetoothCarCastAnswer {
            await controller.castToCarHeardOverBluetooth(
                named: "车机", wifi: DeleteCarAmongBluetoothAsksTests.hotspot, via: world.sink.id)
        }
    }

    /// 替乙要着热点，把甲（上次用的那一台）删了：乙的那一回不动——蓝牙那一头不叫停，那几步还挂在乙那一行；
    /// 要到了带回来开投，这一次投屏在乙那一行。
    func testDeletingTheLastUsedCarLeavesTheAskForAnotherCarAlone() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: second)
        await controller.bluetoothConnection(.working(.asking))
        var now = await rig.activities()
        XCTAssertEqual(now, [first: .none, second: .bluetooth(.asking)], "前提：替乙要着")

        let deleted = await controller.deleteCar(receiverKey: first)
        XCTAssertTrue(deleted)
        XCTAssertEqual(rig.asks.all, ["asked"], "替乙要的那一回不叫停")
        now = await rig.activities()
        XCTAssertEqual(now, [second: .bluetooth(.asking)], "甲没了；蓝牙那几步还挂在乙那一行")

        await controller.bluetoothConnection(.working(.handing))
        let answer = await rig.theHotspotArrives()
        XCTAssertEqual(answer, .taken)
        await controller.bluetoothConnection(.none)
        let casting = await controller.snapshot
        XCTAssertEqual(casting.cars.map(\.id), [second], "这一次投屏算在乙名下，不另起一行暂定的车机")
        switch casting.cars.first?.activity {
        case .joiningHotspot(_, _, .fromBluetooth)?, .locating(.fromBluetooth)?,
            .session(.hotspotFromBluetooth)?:
            break
        default:
            XCTFail("这一次投屏该在乙那一行：\(casting.cars.map(\.activity))")
        }
        await controller.stopCasting()
    }

    /// 删乙等着钥匙串回话的当口，替乙要来的热点带回来开投：不接，没有投屏起来；删除随后答「删掉了」，清单里
    /// 没有乙，也没有哪一次投屏在连它。
    func testAHotspotThatArrivesForTheCarBeingDeletedIsNotTaken() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: second)
        await controller.bluetoothConnection(.working(.handing))
        rig.wifi.holdClears()
        let deleting = Task { await controller.deleteCar(receiverKey: second) }
        try await waitUntil("删除停在等钥匙串回话那一步") { rig.wifi.clearsParked == 1 }

        let answer = await rig.theHotspotArrives()
        XCTAssertEqual(answer, .notTaken, "正在删的那一台：要来的热点不接")
        XCTAssertEqual(rig.notTaken, ["deleting"])
        let during = await controller.snapshot
        XCTAssertNil(during.session, "没有投屏替它起来")
        XCTAssertEqual(rig.starts, 0)

        rig.wifi.releaseClears()
        let deleted = await deleting.value
        XCTAssertTrue(deleted)
        let after = await controller.snapshot
        XCTAssertEqual(after.cars.map(\.id), [first])
        XCTAssertNil(after.session, "删掉了的那一台没有哪一次投屏在连它")
        XCTAssertEqual(rig.starts, 0)
    }

    /// 乙的数据删完了、正叫蓝牙那一头停下（那一头停得慢）的当口，替乙要的那一回带着热点回来：一样不接——这时
    /// 已经认不出是替谁要的，接了就是拿一台暂定的车机去连刚删掉的那一台。
    func testAHotspotThatArrivesWhileTheAskOfTheDeletedCarIsBeingStoppedIsNotTaken() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: second)
        await controller.bluetoothConnection(.working(.handing))
        rig.asks.holdStops()
        let deleting = Task { await controller.deleteCar(receiverKey: second) }
        try await waitUntil("删完了，正叫蓝牙那一头停下") { rig.asks.stopsParked == 1 }

        let answer = await rig.theHotspotArrives()
        XCTAssertEqual(answer, .notTaken)
        XCTAssertEqual(rig.notTaken, ["deleting"])
        rig.asks.releaseStops()
        let deleted = await deleting.value
        XCTAssertTrue(deleted)
        let after = await controller.snapshot
        XCTAssertEqual(after.cars.map(\.id), [first], "没有暂定的车机另占一行")
        XCTAssertNil(after.session)
        XCTAssertEqual(rig.starts, 0)

        // 那一头停下了：之后照常接（界面自己叫连接器、认不出是哪一台的那一种）。
        let later = await rig.theHotspotArrives()
        XCTAssertEqual(later, .taken)
        await controller.stopCasting()
    }

    /// 删乙等着钥匙串回话的当口，替**甲**要来的热点照接：两台互不相干。
    func testAHotspotForAnotherCarIsStillTakenWhileOneIsBeingDeleted() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: first)
        await controller.bluetoothConnection(.working(.handing))
        rig.wifi.holdClears()
        let deleting = Task { await controller.deleteCar(receiverKey: second) }
        try await waitUntil("删除停在等钥匙串回话那一步") { rig.wifi.clearsParked == 1 }

        let answer = await rig.theHotspotArrives()
        XCTAssertEqual(answer, .taken, "替甲要来的：照接")
        rig.wifi.releaseClears()
        let deleted = await deleting.value
        XCTAssertTrue(deleted, "乙照删")
        let after = await controller.snapshot
        XCTAssertEqual(after.cars.map(\.id), [first])
        XCTAssertNotNil(after.session, "甲的那一次投屏照旧在走")
        XCTAssertEqual(rig.asks.all, ["asked"], "没人叫停蓝牙那一头")
        await controller.stopCasting()
    }

    /// 钥匙串没删成：答「没删掉」，乙还在清单里，替它要着的那一回不动；之后再删一次删得掉。
    func testADeleteThatFailsLeavesTheCarAndItsAskAsTheyWere() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: second)
        await controller.bluetoothConnection(.working(.asking))
        rig.wifi.failNextClear()
        let failed = await controller.deleteCar(receiverKey: second)
        XCTAssertFalse(failed)
        var now = await rig.activities()
        XCTAssertEqual(now, [first: .none, second: .bluetooth(.asking)], "没删成：照旧")
        XCTAssertEqual(rig.asks.all, ["asked"])
        let kept = await controller.snapshot
        XCTAssertEqual(kept.cars.first { $0.id == second }?.isBeingDeleted, false, "不再标着「正在删」")

        let deleted = await controller.deleteCar(receiverKey: second)
        XCTAssertTrue(deleted, "再删一次删得掉")
        XCTAssertEqual(rig.asks.all, ["asked", "stop"], "这一回替它要着的才叫停")
        now = await rig.activities()
        XCTAssertEqual(now, [first: .none])
    }
}

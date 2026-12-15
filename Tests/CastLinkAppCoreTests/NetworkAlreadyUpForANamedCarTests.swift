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
///   （界面自己叫连接器的那一种）只有一台才试，不让清单顺序决定投给谁。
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
        let addresses: VirtualLocalAddresses?
        let controller: CastController
        let (first, second): (String, String)

        init(onLAN: Bool = false) throws {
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
            let lan = LocalAddress(interfaceName: "en0", address: "192.168.60.33", prefixLength: 24)
            addresses = onLAN ? VirtualLocalAddresses([lan]) : nil
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink, SelfSizedSink()], sources: world.sources,
                store: world.store, localAddresses: addresses)
            environment.allowsBluetoothCast = true
            environment.carListProtocols = [sink]
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false },
                askCar: { [asks] in asks.add("asked") },
                stopAsking: { [asks] in await asks.stop() },
                askCarAndWait: { [asks] in
                    asks.add("automatic")
                    return .calledOff
                },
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
        var stages: [String?] { world.notes.notes(about: "ble.cast.stage").map { $0["stage"] } }

        /// 蓝牙那一头回来说「车机的网已经通了」。
        func theCarSaysTheNetworkIsUp() async -> BluetoothCarCastAnswer {
            await controller.castToCarAlreadyOnTheNetwork(via: world.sink.id)
        }

        /// 等到控制器处理了「网已经通了」这一句。旧实现已经拒绝，新实现在等这一轮的公告。
        func handingOff(named key: String? = nil) async throws -> Task<BluetoothCarCastAnswer, Never> {
            if let key {
                await controller.cast(toCar: key)
            } else {
                await controller.theUserAsksTheCarHeardOverBluetooth()
            }
            await controller.bluetoothConnection(.working(.handing))
            let task = Task { await theCarSaysTheNetworkIsUp() }
            try await waitUntil("已经处理蓝牙的交接") {
                starts > 0 || !notTaken.isEmpty || stages.contains("waiting_for_listing")
                    || stages.contains("waiting_for_network")
            }
            return task
        }
    }

    /// 甲是上次用过的车，自动连接开着。用户点名乙之后，甲的局域网公告可能比连接器的第一声、
    /// 「网已经通了」那一声都早。要看所有启动记录，不能只看最后投的是不是乙。
    func testAnAutomaticLANStartCannotStealANamedBluetoothAskBeforeHandoff() async throws {
        for stage in [BluetoothCarConnection.none, .working(.asking), .working(.handing)] {
            let rig = try Rig(onLAN: true)
            await rig.controller.startDiscovery()
            await rig.controller.cast(toCar: rig.second)
            XCTAssertEqual(rig.asks.all, ["asked"])
            await rig.controller.bluetoothConnection(stage)
            // 真正在办的不会因为已经过了等公告的时限就失去优先权。
            if stage.isWorking { rig.world.clock.advance(by: .seconds(4)) }
            rig.list("甲", at: "192.168.60.1", huid: "HU-1")
            try await rig.listed(1)
            XCTAssertEqual(rig.startedAt, [], "乙已点名，甲不能抢先：\(stage)")
            await rig.controller.bluetoothConnection(.working(.handing))
            rig.list("乙", at: "192.168.60.2", huid: "HU-2")
            try await rig.listed(2)
            let answer = await rig.theCarSaysTheNetworkIsUp()
            XCTAssertEqual(answer, .taken)
            XCTAssertEqual(rig.startedAt, ["192.168.60.2:10930"])
            XCTAssertEqual(rig.world.notes.notes(about: "cast.start").map { $0["by"] }, ["user"])
            await rig.controller.stopCasting()
        }
    }

    func testAnUnidentifiedBluetoothAskCannotBeWonByTheFirstUsedCarToAnnounce() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        await rig.controller.theUserAsksTheCarHeardOverBluetooth()
        await rig.controller.bluetoothConnection(.working(.asking))
        rig.list("甲", at: "192.168.60.1", huid: "HU-1")
        try await rig.listed(1)
        await rig.controller.bluetoothConnection(.working(.handing))
        rig.list("乙", at: "192.168.60.2", huid: "HU-2")
        try await rig.listed(2)
        let answer = await rig.theCarSaysTheNetworkIsUp()
        XCTAssertEqual(answer, .notTaken)
        XCTAssertEqual(rig.notTaken, ["ambiguous"])
        XCTAssertEqual(rig.startedAt, [])
        await rig.controller.stopCasting()
    }

    /// 只听广播和向车机要热点的两路由不同任务上报，停扫之前最后一声可能在交接期间才送到。
    func testALateBluetoothSurveyCannotReplaceTheUsersListingWait() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        await rig.controller.bluetoothListening(.partBegan)
        let task = try await rig.handingOff(named: rig.second)
        defer { task.cancel() }
        await rig.controller.bluetoothListening(
            .heard(BluetoothCarHeard(device: "sha256:aaaa0000", name: "甲")))
        XCTAssertTrue(rig.world.notes.notes(about: "cast.auto.ask").isEmpty, "不能另起一次自动请求")
        rig.list("乙", at: "192.168.60.2", huid: "HU-2")
        try await rig.listed(1)
        rig.world.clock.advance(by: .seconds(3))
        let answer = await task.value
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.asks.all, ["asked"])
        XCTAssertEqual(rig.startedAt, ["192.168.60.2:10930"])
        await rig.controller.stopCasting()
    }

    func testTheUsersBluetoothAskDoesNotPermanentlyDisarmAutomaticDiscovery() async throws {
        for end in [BluetoothCarConnection.none, .failed(.carNotReached), nil] {
            let rig = try Rig(onLAN: true)
            await rig.controller.startDiscovery()
            await rig.controller.cast(toCar: rig.second)
            if let end {
                await rig.controller.bluetoothConnection(.working(.asking))
                await rig.controller.bluetoothConnection(end)
            } else {
                // 连接器没能起头、连一声「在办」都没有的，也不能永远拦住自动连接。
                rig.world.clock.advance(by: .seconds(3))
            }
            rig.list("甲", at: "192.168.60.1", huid: "HU-1")
            try await rig.listed(1)
            XCTAssertEqual(rig.startedAt, ["192.168.60.1:10930"])
            XCTAssertEqual(rig.world.notes.notes(about: "cast.start").map { $0["by"] }, ["auto"])
            await rig.controller.stopCasting()
        }
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        await rig.controller.cast(toCar: rig.second)
        await rig.controller.bluetoothConnection(.working(.asking))
        await rig.controller.bluetoothConnection(.failed(.carNotReached))
        await rig.controller.bluetoothListening(.partBegan)
        await rig.controller.bluetoothListening(
            .heard(BluetoothCarHeard(device: "sha256:aaaa0000", name: "甲")))
        try await waitUntil("乙的请求已结束，听到甲可以自动去要") { rig.asks.all == ["asked", "automatic"] }
        await rig.controller.stopCasting()
    }

    func testAlreadyUpWaitsForTheSingleLateAnnouncementOnTheNewLAN() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        let task = try await rig.handingOff()
        defer { task.cancel() }
        rig.world.clock.advance(by: .milliseconds(500))
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        rig.world.clock.advance(by: .milliseconds(2500))
        let answer = await task.value
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.60.1:10930"])
        XCTAssertTrue(rig.notTaken.isEmpty)
        XCTAssertFalse(rig.asks.all.contains("asked"), "拿到公告不再走一轮蓝牙")
        await rig.controller.stopCasting()
    }

    func testAlreadyUpChecksTheCurrentNetworkBeforeUsingAListingFromBeforeTheSwitch() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        rig.list("原网里的车", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        // 网卡的地址已经变了，尚未有发现事件通知控制器；旧 PTR 还没撤回。
        rig.addresses?.set([LocalAddress(interfaceName: "en0", address: "192.168.77.3", prefixLength: 24)])
        let task = try await rig.handingOff()
        defer { task.cancel() }
        XCTAssertEqual(rig.starts, 0)
        rig.list("当前网里的车", at: "192.168.77.1", huid: "HU-4")
        try await waitUntil("真正要连的车才报上来") {
            await rig.controller.snapshot.receivers.rows.contains { $0.peer.identity == "HU-4" }
        }
        // 只走完交接的 3 秒。这个地址没人监听，第一次连接即告失败；一口气走 8 秒的话，
        // 在第 3 秒就排上的 5 秒重试有时也会被触发，混在同一次断言里。
        let mark = rig.world.clock.scheduledCount
        rig.world.clock.advance(by: .seconds(3))
        let answer = await task.value
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.77.1:10930"])
        let retry = CastController.autoRetryDelays[0]
        let armed = await rig.world.clock.newTimer(since: mark, lasting: retry)
        XCTAssertTrue(armed)
        rig.world.clock.advance(by: retry)
        try await waitUntil("自动再试的是同一台车") { rig.starts >= 2 }
        XCTAssertEqual(rig.startedAt, ["192.168.77.1:10930", "192.168.77.1:10930"])
        XCTAssertEqual(rig.world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "auto"])
        await rig.controller.stopCasting()
    }

    /// 联网交接只在现在这张网上选。搜满 8 秒只能决定还等不等，不能使旧网 PTR 重新有效。
    func testAlreadyUpStillExcludesTheOldLANAfterTheSearchWindowHasElapsed() async throws {
        for age: Int64 in [7, 8, 20] {
            for hasCurrent in [false, true] {
                let rig = try Rig(onLAN: true)
                await rig.controller.startDiscovery()
                rig.list("旧车", at: "192.168.60.1", huid: "HU-3")
                try await rig.listed(1)
                rig.addresses?.set([
                    LocalAddress(interfaceName: "en0", address: "192.168.77.3", prefixLength: 24)
                ])
                await rig.controller.refreshLocalAddresses()
                if hasCurrent {
                    rig.list("新网的车", at: "192.168.77.1", huid: "HU-4")
                    try await rig.listed(2)
                }
                rig.world.clock.advance(by: .seconds(age))
                if age >= 8 {
                    try await waitUntil("新网已经搜满一轮") {
                        await rig.controller.snapshot.carSearch.network.hasCompletedAWindow
                    }
                }
                let task = try await rig.handingOff()
                defer { task.cancel() }
                let waited = rig.world.notes.notes(about: "ble.cast.stage").contains {
                    $0["stage"] == "waiting_for_listing"
                }
                XCTAssertEqual(waited, age < 8 && !hasCurrent, "稳定目标不加等，搜满也不另开窗口")
                if waited { rig.world.clock.advance(by: .seconds(3)) }
                let answer = await task.value
                XCTAssertEqual(answer, hasCurrent ? .taken : .notTaken, "换网 \(age) 秒，新车=\(hasCurrent)")
                XCTAssertEqual(rig.startedAt, hasCurrent ? ["192.168.77.1:10930"] : [])
                await rig.controller.stopCasting()
            }
        }
    }

    /// 换网还没拿到地址（地址读得到，可一块局域网的都没有）：清单里留着的只能是旧网的公告，不拿它开投。
    /// 短等地址来；来了照这张新网选，旧网的那一行不算。出过的事：这时算成「没在找」，网段那一道反而关了，
    /// 不等就向旧地址开投。
    func testAlreadyUpDoesNotCastToAListingFromBeforeTheSwitchWhileThePhoneHasNoLANAddress() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        rig.list("原网里的车", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        // 手机已经离开原来的网，新网的地址还没到；旧 PTR 还没撤回。
        rig.addresses?.set([])
        let task = try await rig.handingOff()
        defer { task.cancel() }
        guard rig.startedAt.isEmpty else {
            XCTFail("手机不在任何局域网上，却向旧网的地址开投了：\(rig.startedAt)")
            await rig.controller.stopCasting()
            return
        }
        XCTAssertTrue(rig.stages.contains("waiting_for_network"))
        // 新网的地址到了：旧网的那一行不在这张网上，接着等这张网上的公告。
        rig.addresses?.set([LocalAddress(interfaceName: "en0", address: "192.168.77.3", prefixLength: 24)])
        await rig.controller.refreshLocalAddresses()
        try await waitUntil("开始等新网上的公告") { rig.stages.contains("waiting_for_listing") }
        XCTAssertEqual(rig.starts, 0)
        rig.list("当前网里的车", at: "192.168.77.1", huid: "HU-4")
        try await waitUntil("新网的车报上来") {
            await rig.controller.snapshot.receivers.rows.contains { $0.peer.identity == "HU-4" }
        }
        rig.world.clock.advance(by: .seconds(3))
        let answer = await task.value
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.77.1:10930"])
        await rig.controller.stopCasting()
    }

    /// 地址一直没来（手机上只有蜂窝的）：到点不接，旧网的那一行不投。
    func testAlreadyUpIsNotTakenWhenNoLANAddressArrives() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        rig.list("原网里的车", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        rig.addresses?.set([LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 8)])
        let task = try await rig.handingOff()
        defer { task.cancel() }
        guard rig.startedAt.isEmpty else {
            XCTFail("手机不在任何局域网上，却向旧网的地址开投了：\(rig.startedAt)")
            await rig.controller.stopCasting()
            return
        }
        rig.world.clock.advance(by: .seconds(3))
        let answer = await task.value
        XCTAssertEqual(answer, .notTaken)
        XCTAssertEqual(rig.startedAt, [])
        XCTAssertEqual(rig.notTaken, ["no_local_network"])
    }

    /// 还是原来那张网，只是地址晚到：地址回来，清单里那一行就在这张网上，照常投它。
    func testAlreadyUpCastsToTheListedCarOnceTheSameNetworksAddressArrives() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        rig.list("车", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        rig.addresses?.set([])
        let task = try await rig.handingOff()
        defer { task.cancel() }
        guard rig.startedAt.isEmpty else {
            XCTFail("手机不在任何局域网上，却不等地址就开投了：\(rig.startedAt)")
            await rig.controller.stopCasting()
            return
        }
        rig.addresses?.set([LocalAddress(interfaceName: "en0", address: "192.168.60.33", prefixLength: 24)])
        await rig.controller.refreshLocalAddresses()
        // 没点名的那一回让这一轮别的公告也有机会到：走完那一段。
        try await waitUntil("等这一轮的公告") { rig.stages.contains("waiting_for_listing") }
        rig.world.clock.advance(by: .seconds(3))
        let answer = await task.value
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.60.1:10930"])
        await rig.controller.stopCasting()
    }

    func testAlreadyUpWaitsForTheNamedCarWhenAnotherAnnouncesFirst() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        rig.list("丙", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        let task = try await rig.handingOff(named: rig.second)
        defer { task.cancel() }
        XCTAssertEqual(rig.asks.all, ["asked"])
        rig.list("乙", at: "192.168.60.2", huid: "HU-2")
        try await rig.listed(2)
        try await waitUntil("点名的出现就投，不等到点") { rig.starts > 0 || !rig.notTaken.isEmpty }
        let answer = await task.value
        XCTAssertEqual(answer, .taken)
        XCTAssertEqual(rig.startedAt, ["192.168.60.2:10930"])
        await rig.controller.stopCasting()
    }

    func testAlreadyUpDoesNotChooseTheFirstOfTwoCarsWithoutATarget() async throws {
        for late in [false, true] {
            let rig = try Rig(onLAN: true)
            await rig.controller.startDiscovery()
            let task = late ? try await rig.handingOff() : nil
            defer { task?.cancel() }
            rig.list("丙", at: "192.168.60.1", huid: "HU-3")
            rig.list("丁", at: "192.168.60.2", huid: "HU-4")
            try await rig.listed(2)
            let answer: BluetoothCarCastAnswer
            if let task {
                rig.world.clock.advance(by: .seconds(3))
                answer = await task.value
            } else {
                answer = await rig.theCarSaysTheNetworkIsUp()
            }
            XCTAssertEqual(answer, .notTaken)
            XCTAssertEqual(rig.notTaken, ["ambiguous"], "公告晚到：\(late)")
            XCTAssertEqual(rig.starts, 0)
            await rig.controller.stopCasting()
        }
    }

    /// 车机公告和蓝牙交接分属不同的任务。不是「交接时有一行」就能认定只有一台。
    func testAlreadyUpDoesNotPickTheSoleEarlyRowWhenAnotherAnnouncesJustAfterHandoff() async throws {
        for searched in [false, true] {
            for first in [1, 2] {
                let rig = try Rig(onLAN: true)
                await rig.controller.startDiscovery()
                if searched {
                    rig.world.clock.advance(by: CastController.networkSearchWindow)
                    try await waitUntil("已搜满一轮，第一台现在才出现") {
                        await rig.controller.snapshot.carSearch.network.hasCompletedAWindow
                    }
                }
                func announce(_ index: Int) {
                    rig.list("候选\(index)", at: "192.168.60.\(index)", huid: "other-\(index)")
                }
                announce(first)
                try await rig.listed(1)
                let task = try await rig.handingOff()
                defer { task.cancel() }
                XCTAssertEqual(rig.starts, 0, "不抢第一行；早先搜满一轮=\(searched)，先来=\(first)")
                rig.world.clock.advance(by: .milliseconds(100))
                announce(3 - first)
                try await rig.listed(2)
                rig.world.clock.advance(by: .milliseconds(2900))
                let answer = await task.value
                XCTAssertEqual(answer, .notTaken)
                XCTAssertEqual(rig.notTaken, ["ambiguous"])
                XCTAssertEqual(rig.startedAt, [])
                await rig.controller.stopCasting()
            }
        }
    }

    func testAlreadyUpKeepsAnUnambiguousEarlyCandidateAndDoesNotDelayAnEstablishedOne() async throws {
        for stable in [false, true] {
            let rig = try Rig(onLAN: true)
            await rig.controller.startDiscovery()
            rig.list("丙", at: "192.168.60.1", huid: "HU-3")
            try await rig.listed(1)
            if stable {
                rig.world.clock.advance(by: CastController.networkSearchWindow)
                try await waitUntil("这一行已经稳定") {
                    await rig.controller.snapshot.carSearch.network.hasCompletedAWindow
                }
            }
            let task = try await rig.handingOff()
            defer { task.cancel() }
            XCTAssertEqual(rig.starts, stable ? 1 : 0)
            rig.world.clock.advance(by: .milliseconds(2999))
            XCTAssertEqual(rig.starts, stable ? 1 : 0)
            rig.world.clock.advance(by: .milliseconds(1))
            let answer = await task.value
            XCTAssertEqual(answer, .taken)
            XCTAssertEqual(rig.startedAt, ["192.168.60.1:10930"])
            await rig.controller.stopCasting()
        }
    }

    func testAlreadyUpDoesNotUseAnEarlyAnnouncementThatWasWithdrawnDuringTheWait() async throws {
        let rig = try Rig(onLAN: true)
        await rig.controller.startDiscovery()
        rig.list("临时", at: "192.168.60.1", huid: "HU-3")
        try await rig.listed(1)
        let task = try await rig.handingOff()
        defer { task.cancel() }
        rig.world.directory.withdraw(ServiceInstanceID(name: "临时", type: Self.easyConn))
        try await rig.listed(0)
        rig.world.clock.advance(by: .seconds(3))
        let answer = await task.value
        XCTAssertEqual(answer, .notTaken)
        XCTAssertEqual(rig.starts, 0)
        await rig.controller.stopCasting()
    }

    func testAlreadyUpWaitEndsOnStopNewRoundProtocolChangeCancellationOrDeadline() async throws {
        enum End: CaseIterable { case stop, anotherAsk, changeProtocol, cancelled, timeout }
        for end in End.allCases {
            let rig = try Rig(onLAN: true)
            await rig.controller.startDiscovery()
            let task = try await rig.handingOff()
            defer { task.cancel() }
            XCTAssertTrue(rig.notTaken.isEmpty, "窗口里本应等着：\(end)")
            switch end {
            case .stop: await rig.controller.stopCasting()
            case .anotherAsk: await rig.controller.theUserAsksTheCarHeardOverBluetooth()
            case .changeProtocol: await rig.controller.selectReceiverProtocol(SelfSizedSink.sinkID)
            case .cancelled: task.cancel()
            case .timeout: rig.world.clock.advance(by: .seconds(3))
            }
            try await waitUntil("交接结束，不再等公告：\(end)") { rig.notTaken.count == 1 }
            let answer = await task.value
            XCTAssertEqual(answer, .notTaken)
            if end != .changeProtocol {
                rig.list("丙", at: "192.168.60.1", huid: "HU-3")
                try await rig.listed(1)
            }
            XCTAssertEqual(rig.starts, 0)
            await rig.controller.stopCasting()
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

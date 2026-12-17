import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 记下每次造内容源时控制器说的是投给谁。
private final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [SourceRequest] = []

    func add(_ request: SourceRequest) { lock.withLock { seen.append(request) } }
    var all: [SourceRequest] { lock.withLock { seen } }
}

/// 手机这一刻的声音出口里蓝牙音频设备那几个端口的标识，由用例摆；另数被读了几回。
private final class AudioPorts: @unchecked Sendable {
    private let lock = NSLock()
    private var uids: [String] = []
    private var reads = 0

    func set(_ uids: [String]) { lock.withLock { self.uids = uids } }
    func read() -> [String] {
        lock.withLock {
            reads += 1
            return uids
        }
    }
    var timesRead: Int { lock.withLock { reads } }
}

/// 造内容源的那一刻控制器告诉它这一次是投给谁的（`SourceRequest.receiverKey`）：按接收端分开记的东西照它查
/// ——车载界面请手机来连时带的 Wi‑Fi 是每台各记各的，这一台没记过就不带。
final class CastControllerSourceRequestTests: XCTestCase {
    func testEachSourceIsMadeForTheReceiverBeingCastTo() async throws {
        let world = World()
        let sink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))

        // 发现到的、有稳定身份的接收端：键是协议加身份，和画面尺寸、帧率那两样同一个。
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { captures.latestSource?.isStarted == true }
        XCTAssertEqual(
            requests.all, [SourceRequest(receiverKey: "held|HELD-0001", receiverEndpoint: "held-1")])
        XCTAssertEqual(requests.all.first?.receiverKey, ReceiverInterfaceSize.key(for: HeldSink.peer))
        await controller.stopCasting()

        // 手填的地址没有稳定身份：同一种协议共用一个键，同时带着网络端点给路由探针用。
        try await controller.cast(toHost: "10.0.0.9", port: 7000, via: sink.id)
        try await waitUntil("第二个内容源起来了") { captures.count == 2 && captures.latestSource?.isStarted == true }
        XCTAssertEqual(requests.all.map(\.receiverKey), ["held|HELD-0001", "held|"])
        XCTAssertEqual(requests.all.map(\.receiverEndpoint), ["held-1", "10.0.0.9:7000"])
        await controller.stopCasting()
    }

    /// 接收端有没有麦克风要连上了才知道（亿连车机握手时报）：这一次连上时按接收端记下，**下一次**给这一台
    /// 造内容源时带上（没有麦克风的车机上语音助手要换一条路）。它没说的那一次不动
    /// 已经记着的；记着的和别的接收端各管各的。
    func testWhatTheReceiverSaidAboutItsMicrophoneIsCarriedIntoTheNextSource() async throws {
        let world = World()
        let sink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let notes = world.notes
        let said = { notes.notes(about: "cast.receiver.microphone").map { [$0["n"], $0["has"]] } }

        /// 投一次、等连上、停掉；返回这一次造内容源时带的是什么。
        func castOnce(_ count: Int) async throws -> Bool? {
            await controller.cast(to: row)
            try await waitUntil("第 \(count) 次连上了，内容源起来了") {
                sink.connects == count && captures.count == count && captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("第 \(count) 次出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
            return requests.all.last?.receiverHasMicrophone
        }

        // 头一次：还不知道。连上之后车机说没有麦克风。
        sink.sayMicrophone(false)
        let first = try await castOnce(1)
        XCTAssertNil(first, "还没连上过：不知道")
        XCTAssertEqual(said(), [["1", "0"]])

        // 第二次：造内容源时就带着「没有」。这一次车机没说（握手里没带那一项）：记着的不动、不重记。
        sink.sayMicrophone(nil)
        let second = try await castOnce(2)
        XCTAssertEqual(second, false)
        XCTAssertEqual(said(), [["1", "0"]])

        // 第三次：还是「没有」。这一次车机改口说有（换了车机软件）：记下，再下一次才用得上。
        sink.sayMicrophone(true)
        let third = try await castOnce(3)
        XCTAssertEqual(third, false, "这一次连上才知道的，这一次用不上")
        XCTAssertEqual(said(), [["1", "0"], ["3", "1"]])
        let fourth = try await castOnce(4)
        XCTAssertEqual(fourth, true)
        XCTAssertEqual(said(), [["1", "0"], ["3", "1"]], "和记着的一样：不重记")
        XCTAssertEqual(requests.all.map(\.receiverKey), Array(repeating: "held|HELD-0001", count: 4))

        // 别的接收端（手填的地址，没有稳定身份）是另一份：还不知道。（这一台连上时不说，名下什么都不记。）
        sink.sayMicrophone(nil)
        try await controller.cast(toHost: "10.0.0.9", port: 7000, via: sink.id)
        try await waitUntil("第五个内容源起来了") { captures.count == 5 && captures.latestSource?.isStarted == true }
        XCTAssertEqual(
            requests.all.last,
            SourceRequest(
                receiverKey: "held|", receiverHasMicrophone: nil, receiverEndpoint: "10.0.0.9:7000"))
        await controller.stopCasting()

        // 存下来的只有键和一个真假（键的先后编码器不保证，拆开了比）。
        let stored = try XCTUnwrap(world.store.data(forKey: "castlink.receiverMicrophones"))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(rows.map { $0.keys.sorted() }, [["hasMicrophone", "receiver"]])
        XCTAssertEqual(rows.first?["receiver"] as? String, "held|HELD-0001")
        XCTAssertEqual(rows.first?["hasMicrophone"] as? Bool, true)
    }

    /// 设置里的「恢复后重新连接」：控制器在开投那一刻读它、造内容源时带上（`SourceRequest.reconnectsAfterResume`），
    /// 车载界面的源照它配「被冻过、醒来就请手机重新连一次」。默认开。投着的时候拨，这一遍不变，下一遍才照新值。
    /// 「投屏时传输声音」关着的那一遍不带：重新连是为了治醒来之后投屏声音断续，声音不经投屏走的就没有这回事，
    /// 白断几秒画面。
    func testASourceIsToldWhetherToReconnectAfterAFreezeAsSetWhenTheCastStarted() async throws {
        let world = World()
        let sink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)

        func castOnce(_ count: Int, whileCasting change: ((inout CastSettings) -> Void)? = nil) async throws
            -> SourceRequest?
        {
            await controller.cast(to: row)
            try await waitUntil("第 \(count) 个内容源起来了") {
                captures.count == count && captures.latestSource?.isStarted == true
            }
            if let change {
                var settings = await controller.snapshot.settings
                change(&settings)
                await controller.updateSettings(settings)
            }
            XCTAssertEqual(requests.all.count, count, "投着的时候拨开关不另造内容源")
            await controller.stopCasting()
            return requests.all.last
        }

        // 默认开；投着的时候拨关，这一遍带的还是开。
        let first = try await castOnce(1) { $0.reconnectsAfterResume = false }
        XCTAssertEqual(first?.reconnectsAfterResume, true)
        // 下一遍照新值：不带。这一遍里拨回开、把声音关了。
        let second = try await castOnce(2) {
            $0.reconnectsAfterResume = true
            $0.sendsAudio = false
        }
        XCTAssertEqual(second?.reconnectsAfterResume, false)
        // 开着，可声音不经投屏走：不带。
        let third = try await castOnce(3) { $0.sendsAudio = true }
        XCTAssertEqual(third?.carriesAudio, false)
        XCTAssertEqual(third?.reconnectsAfterResume, false, "声音留给手机的那一遍不重新连")
        // 都开着：带。
        let fourth = try await castOnce(4)
        XCTAssertEqual(fourth?.carriesAudio, true)
        XCTAssertEqual(fourth?.reconnectsAfterResume, true)
    }

    /// 设置里的「通话和 Siri 使用车机」：控制器在开投那一刻读它、造内容源时带上（`SourceRequest.carriesVoice`），
    /// 车载界面的源照它把通话和 Siri 的声音转给接收端、用接收端的麦克风。默认开。投着的时候拨，这一遍不变，
    /// 下一遍才照新值。「投屏时传输声音」关着的那一遍不带：声音不经投屏走。
    func testASourceIsToldWhetherVoiceGoesThroughTheCarAsSetWhenTheCastStarted() async throws {
        let world = World()
        let sink = HeldSink(recordsMicrophone: true)
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)

        func castOnce(_ count: Int, whileCasting change: ((inout CastSettings) -> Void)? = nil) async throws
            -> SourceRequest?
        {
            await controller.cast(to: row)
            try await waitUntil("第 \(count) 个内容源起来了") {
                captures.count == count && captures.latestSource?.isStarted == true
            }
            if let change {
                var settings = await controller.snapshot.settings
                change(&settings)
                await controller.updateSettings(settings)
            }
            XCTAssertEqual(requests.all.count, count, "投着的时候拨开关不另造内容源")
            await controller.stopCasting()
            return requests.all.last
        }

        // 默认开；投着的时候拨关，这一遍带的还是开。
        let first = try await castOnce(1) { $0.voiceThroughCar = false }
        XCTAssertEqual(first?.carriesVoice, true)
        // 下一遍照新值：不带。这一遍里拨回开、把声音关了。
        let second = try await castOnce(2) {
            $0.voiceThroughCar = true
            $0.sendsAudio = false
        }
        XCTAssertEqual(second?.carriesVoice, false)
        // 开着，可声音不经投屏走：不带。
        let third = try await castOnce(3) { $0.sendsAudio = true }
        XCTAssertEqual(third?.carriesAudio, false)
        XCTAssertEqual(third?.carriesVoice, false, "声音留给手机的那一遍，通话和 Siri 不经车机")
        // 都开着：带。
        let fourth = try await castOnce(4)
        XCTAssertEqual(fourth?.carriesAudio, true)
        XCTAssertEqual(fourth?.carriesVoice, true)
    }

    /// 录不了麦克风的接收端（车机浏览器、CarLife——`ProjectionSink.recordsMicrophone` 为 false）：设置里那一项开着
    /// 也不带。带了的话车载界面的源会答应手机「有麦克风」，可没有人录得出声音——Siri 听不到、通话对方听不到；
    /// 不带，手机照原来的办（不向车要麦克风）。录得了的（亿连）才带。
    func testASourceIsNotToldToCarryVoiceWhenTheReceiverCannotRecordAMicrophone() async throws {
        for records in [false, true] {
            let world = World()
            let sink = HeldSink(recordsMicrophone: records)
            let requests = Requests()
            let captures = world.captures
            let option = SourceOption(
                id: TestScreenSource.sourceID,
                makeFor: { request in
                    requests.add(request)
                    return captures.makeSource()
                })
            let controller = CastController(
                CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
            await controller.startDiscovery()
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            let settings = await controller.snapshot.settings
            XCTAssertTrue(settings.voiceThroughCar, "前提：那一项开着（默认）")
            XCTAssertTrue(settings.sendsAudio)
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { captures.count == 1 && captures.latestSource?.isStarted == true }
            XCTAssertEqual(requests.all.last?.carriesVoice, records, "录不录得了麦克风：\(records)")
            XCTAssertEqual(requests.all.last?.carriesAudio, true)
            await controller.stopCasting()
        }
    }

    /// 接收端在握手里报的蓝牙地址：连上时按接收端记下（只存在本机，记录里不带地址）。实验功能「向手机报告车机
    /// 蓝牙地址」开着、通话和 Siri 的声音又经这台接收端走的那一遍，**下一次**给这一台造内容源时带上；那一项
    /// 关着的、声音留给手机的、「通话和 Siri 使用车机」关着的、这台接收端没报过地址的都不带。投着的时候拨开关，
    /// 这一遍不变。
    ///
    /// 为什么要通话和 Siri 的声音经接收端走才带：报了地址，手机就不再用这台车机的蓝牙通话，电话交给车载会话；
    /// 这一头要是不转通话的声音，那通电话就没有声音了。
    func testTheReceiversBluetoothAddressIsCarriedIntoTheNextSourceOnlyWithTheExperimentOn() async throws {
        let world = World()
        let sink = HeldSink(recordsMicrophone: true)
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let notes = world.notes
        let noted = {
            notes.notes(about: "cast.receiver.bluetooth").map {
                [$0["n"], $0["known"], $0["changed"], $0["reported"]]
            }
        }

        /// 投一次、等连上出画面、停掉；返回这一次造内容源时带的地址。
        func castOnce(_ count: Int, whileCasting change: ((inout CastSettings) -> Void)? = nil) async throws
            -> String?
        {
            await controller.cast(to: row)
            try await waitUntil("第 \(count) 次连上了，内容源起来了") {
                sink.connects == count && captures.count == count && captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("第 \(count) 次出画面了") { isStreaming(await controller.snapshot) }
            if let change {
                var settings = await controller.snapshot.settings
                change(&settings)
                await controller.updateSettings(settings)
            }
            await controller.stopCasting()
            return requests.all.last?.receiverBluetoothAddress
        }

        // 那一项默认关。头一次连上，车机报了地址：记下，这一次不带。投着的时候把那一项拨开——这一遍不变。
        XCTAssertFalse(CastSettings().experiments.isOn(Experiments.carBluetoothAddress), "默认关")
        sink.sayBluetoothAddress("AA:BB:CC:DD:EE:01")
        let first = try await castOnce(1) { $0.experiments.set(Experiments.carBluetoothAddress, on: true) }
        XCTAssertNil(first, "那一项关着开的投：不带")
        XCTAssertEqual(noted(), [["1", "1", "1", "0"]])

        // 第二次：那一项开着、地址记着 → 带上。车机这一次换了地址：记下新的，下一次才用得上。
        sink.sayBluetoothAddress("AA:BB:CC:DD:EE:02")
        let second = try await castOnce(2)
        XCTAssertEqual(second, "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(noted().last, ["2", "1", "1", "1"])

        // 第三次：带的是新的。这一次车机没报：记着的不动、不记那一笔。投着的时候把声音关了。
        sink.sayBluetoothAddress(nil)
        let third = try await castOnce(3) { $0.sendsAudio = false }
        XCTAssertEqual(third, "AA:BB:CC:DD:EE:02")
        XCTAssertEqual(noted().count, 2)

        // 第四次：声音留给手机的那一遍不带——那时声音靠车机蓝牙。投着的时候把声音开回来、把那一项拨关。
        let fourth = try await castOnce(4) {
            $0.sendsAudio = true
            $0.experiments.set(Experiments.carBluetoothAddress, on: false)
        }
        XCTAssertNil(fourth)

        // 第五次：那一项关着 → 不带。投着的时候把它拨开、把「通话和 Siri 使用车机」拨关。
        let fifth = try await castOnce(5) {
            $0.experiments.set(Experiments.carBluetoothAddress, on: true)
            $0.voiceThroughCar = false
        }
        XCTAssertNil(fifth)

        // 第六次：那一项开着，可通话和 Siri 的声音不经车机走 → 不带（带了的话电话交到车载会话里没有声音）。
        // 投着的时候把「通话和 Siri 使用车机」开回来。
        let sixth = try await castOnce(6) { $0.voiceThroughCar = true }
        XCTAssertNil(sixth, "通话和 Siri 不经车机走的那一遍不报车机的蓝牙地址")
        XCTAssertEqual(requests.all.last?.carriesVoice, false)

        // 第七次：都开着 → 带。
        let seventh = try await castOnce(7)
        XCTAssertEqual(seventh, "AA:BB:CC:DD:EE:02")

        // 地址只存在按接收端记的那一份里；记录里哪儿都没有它。
        let stored = try XCTUnwrap(world.store.data(forKey: "castlink.receiverBluetooth"))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(rows.map { $0.keys.sorted() }, [["address", "receiver"]])
        XCTAssertEqual(rows.first?["receiver"] as? String, "held|HELD-0001")
        XCTAssertEqual(rows.first?["address"] as? String, "AA:BB:CC:DD:EE:02")
        let everything = notes.notes.map { note in
            note.topic + " " + note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertFalse(everything.contains { $0.contains("AA:BB:CC:DD:EE") }, "地址不进诊断记录")
    }

    /// 车机在握手里不给蓝牙地址的（真机上那台就不给）：实验功能「向手机报告车机蓝牙地址」开着、通话和 Siri 的
    /// 声音又经这台接收端走的那一遍，开投那一刻手机正用着的蓝牙音频设备的地址（系统给的端口标识里带着）**当场**
    /// 带给内容源，不用等下一次；同时记到这台接收端名下，之后哪一次开投时手机的声音不在蓝牙上，带记着的那个。
    /// 接收端自己报的不盖它。那一项关着的、通话和 Siri 不经接收端走的那一遍连读都不读。
    func testTheBluetoothAudioDeviceThePhoneIsUsingIsCarriedIntoThatVeryCast() async throws {
        let world = World()
        let sink = HeldSink(recordsMicrophone: true)
        let requests = Requests()
        let ports = AudioPorts()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: [option], store: world.store)
        environment.bluetoothAudioPortUIDs = { ports.read() }
        let controller = CastController(environment)
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let notes = world.notes
        let noted = {
            notes.notes(about: "cast.phone.bluetooth").map {
                [$0["n"], $0["ports"], $0["usable"], $0["changed"], $0["reported"]]
            }
        }

        /// 投一次、等连上出画面、停掉；返回这一次造内容源时带的地址。
        func castOnce(
            _ count: Int, to target: ReceiverRow? = nil,
            whileCasting change: ((inout CastSettings) -> Void)? = nil
        ) async throws -> String? {
            await controller.cast(to: target ?? row)
            try await waitUntil("第 \(count) 次连上了，内容源起来了") {
                sink.connects == count && captures.count == count && captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("第 \(count) 次出画面了") { isStreaming(await controller.snapshot) }
            if let change {
                var settings = await controller.snapshot.settings
                change(&settings)
                await controller.updateSettings(settings)
            }
            await controller.stopCasting()
            return requests.all.last?.receiverBluetoothAddress
        }

        // 第一次：那一项关着——不读手机的声音出口，不带。投着的时候把那一项拨开。
        ports.set(["AA:BB:CC:DD:EE:09-tacl"])
        let first = try await castOnce(1) { $0.experiments.set(Experiments.carBluetoothAddress, on: true) }
        XCTAssertNil(first)
        XCTAssertEqual(ports.timesRead, 0, "那一项关着的那一遍连读都不读")
        XCTAssertEqual(noted(), [])

        // 第二次：那一项开着，手机的声音正在一台蓝牙音频设备上——当场带上，记到这台接收端名下。
        let second = try await castOnce(2)
        XCTAssertEqual(second, "AA:BB:CC:DD:EE:09", "这一次就带，不等下一次")
        XCTAssertEqual(ports.timesRead, 1, "开投那一刻读一次")
        XCTAssertEqual(noted(), [["2", "1", "1", "1", "1"]])

        // 第三次：手机的声音不在蓝牙上（出口里没有蓝牙端口）——带记着的那个。这一次接收端在握手里报了另一个。
        ports.set([])
        sink.sayBluetoothAddress("AA:BB:CC:DD:EE:01")
        let third = try await castOnce(3)
        XCTAssertEqual(third, "AA:BB:CC:DD:EE:09", "带这台接收端名下记着的")
        XCTAssertEqual(noted().last, ["3", "0", "0", "0", "1"])

        // 第四次：接收端报的不盖手机看到的。
        let fourth = try await castOnce(4)
        XCTAssertEqual(fourth, "AA:BB:CC:DD:EE:09", "接收端自己报的不盖手机真在用的那一台")

        // 第五次：出口里两个端口，头一个认不出地址——用认得出的那一个；和记着的不一样，记下新的。
        ports.set(["0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9", "aa:bb:cc:dd:ee:0a-tsco"])
        let fifth = try await castOnce(5) { $0.voiceThroughCar = false }
        XCTAssertEqual(fifth, "AA:BB:CC:DD:EE:0A")
        XCTAssertEqual(noted().last, ["5", "2", "1", "1", "1"])

        // 第六次：通话和 Siri 不经接收端走——不读、不带。
        let readsBefore = ports.timesRead
        let sixth = try await castOnce(6) { $0.voiceThroughCar = true }
        XCTAssertNil(sixth)
        XCTAssertEqual(ports.timesRead, readsBefore, "不报的那一遍不读")

        // 第七次：出口里的端口都认不出地址——带记着的。
        ports.set(["Speaker"])
        let seventh = try await castOnce(7)
        XCTAssertEqual(seventh, "AA:BB:CC:DD:EE:0A")
        XCTAssertEqual(noted().last, ["7", "1", "0", "0", "1"])

        // 第八次：投的是「扫描整个网段」找到的那一行——它名下什么都不记，手机正用着的照样当场带上，只是不记。
        ports.set(["AA:BB:CC:DD:EE:0B-tacl"])
        let scanned = ReceiverRow(
            peer: DiscoveredPeer(id: "held-1", name: "车机（held-1）", sinkID: HeldSink.sinkID, origin: .probed),
            isLastUsed: false)
        let eighth = try await castOnce(8, to: scanned)
        XCTAssertEqual(eighth, "AA:BB:CC:DD:EE:0B", "地址是手机这一头看到的，不靠记着的")
        XCTAssertEqual(noted().last, ["8", "1", "1", "0", "1"], "没记：不算变了")

        // 第九次：回到原来那一台，手机的声音不在蓝牙上——带的还是它名下记着的，没被上一次那一台盖掉。
        ports.set([])
        let ninth = try await castOnce(9)
        XCTAssertEqual(ninth, "AA:BB:CC:DD:EE:0A")

        // 地址只存在按接收端记的那一份里；记录里哪儿都没有它，端口标识也没有。
        let stored = try XCTUnwrap(world.store.data(forKey: "castlink.receiverBluetooth"))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["receiver"] as? String }, ["held|HELD-0001"])
        XCTAssertEqual(rows.first?["address"] as? String, "AA:BB:CC:DD:EE:0A")
        XCTAssertEqual(rows.first?["source"] as? String, "phone")
        let everything = notes.notes.map { note in
            note.topic + " " + note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertFalse(
            everything.contains { $0.uppercased().contains("AA:BB:CC:DD:EE") || $0.contains("0A1B2C3D") },
            "地址和端口标识不进诊断记录")
    }

    /// 没人给「手机的声音出口」这个口子的（用例、裁掉了的包）：照旧只用接收端在握手里报的，那一笔也不记。
    func testWithoutTheAudioPortsOnlyWhatTheReceiverReportedIsUsed() async throws {
        let world = World()
        let sink = HeldSink(recordsMicrophone: true)
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        var settings = await controller.snapshot.settings
        settings.experiments.set(Experiments.carBluetoothAddress, on: true)
        await controller.updateSettings(settings)
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        sink.sayBluetoothAddress("AA:BB:CC:DD:EE:01")
        for count in 1...2 {
            await controller.cast(to: row)
            try await waitUntil("第 \(count) 次连上了，内容源起来了") {
                sink.connects == count && captures.count == count && captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(0)
            try await waitUntil("第 \(count) 次出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
        }
        XCTAssertEqual(requests.all.map(\.receiverBluetoothAddress), [nil, "AA:BB:CC:DD:EE:01"])
        XCTAssertTrue(world.notes.notes(about: "cast.phone.bluetooth").isEmpty)
    }

    /// 车机换了一档布局、内容源换不了尺寸，控制器自己把这一次停了重来：用户看来还是同一遍投屏，重来的那一趟造
    /// 内容源时带的还是开投时的那一句，这当中拨过开关不看。
    func testARestartForANewLayoutCarriesTheReconnectChoiceTheCastStartedWith() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: [option], store: world.store))
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        var settings = await controller.snapshot.settings
        settings.reconnectsAfterResume = false
        await controller.updateSettings(settings)

        car.setRequestedSize(width: 2348, height: 816)
        let dropped = world.dropTheSession()
        let reconnecting = await world.clock.pass(
            ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        await world.passTheInviteCooldown(since: reconnecting)
        try await waitUntil("重新开始的这一次出画面") {
            let snapshot = await controller.snapshot
            return captures.count == 2 && isStreaming(snapshot)
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        XCTAssertEqual(requests.all.map(\.reconnectsAfterResume), [true, true])
        await controller.stopCasting()
    }

    /// 不带参数的造法照旧能用（不关心投给谁的内容源）。
    func testASourceOptionThatDoesNotCareWhoItIsForStillWorks() {
        let option = SourceOption(id: SourceID("plain")) { RecordingSource(frameCount: 1, keepOpen: true) }
        XCTAssertEqual(option.make(for: HeldSink.peer).id, SourceID("recording"))
    }

    /// 蓝牙暂定接收端还没有网络端点：`SourceRequest.receiverEndpoint` 应为 nil。
    func testBluetoothPeerCarriesNilReceiverEndpoint() {
        let requests = Requests()
        let option = SourceOption(id: SourceID("spy")) { request in
            requests.add(request)
            return RecordingSource(frameCount: 1, keepOpen: true)
        }
        let bluetooth = DiscoveredPeer(
            id: "bluetooth", name: "我的车", sinkID: HeldSink.sinkID, origin: .bluetooth)
        _ = option.make(for: bluetooth)
        XCTAssertNil(requests.all.first?.receiverEndpoint)
    }

    /// 浏览器模式用户手动开投时 `allowsWiFiSwitch == true`（且绝不走车机蓝牙 `hotspotFlow`），
    /// 换格式重来透传 `true`；车机模式与自动连接保持 `allowsWiFiSwitch == false`；组合根接线由源码锚点守着。
    func testBrowserManualCastAllowsWiFiSwitchWithoutTriggeringCarHotspotFlowWhileAutoAndCarDoNot()
        async throws
    {
        final class BrowserPeerSink: ProjectionSink, @unchecked Sendable {
            let id = SinkID("browser.receiver")
            let peer: DiscoveredPeer
            let inner: HeldSink

            init(peer: DiscoveredPeer, inner: HeldSink) {
                self.peer = peer
                self.inner = inner
            }

            var capabilities: SinkCapabilities { inner.capabilities }
            var wantsGoodbyeBeforeLinkLoss: Bool { false }
            func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
                AsyncStream { continuation in
                    continuation.yield(peer)
                    continuation.finish()
                }
            }
            func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield(.appeared(peer))
                }
            }
            func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
                try await inner.connect(to: peer, env: env)
            }
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }

        let world = World(reformats: false)
        let browserPeer = DiscoveredPeer(
            id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"))
        let heldBrowser = HeldSink()
        let browserSink = BrowserPeerSink(peer: browserPeer, inner: heldBrowser)
        let carSink = HeldSink()
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let askCarCalls = Counter()
        var env = CastEnvironment(
            runtime: world.runtime, sinks: [browserSink, carSink], sources: [option], store: world.store)
        env.hotspotFlow = HotspotFlow(
            applies: { _ in true },
            hasSavedHotspot: { _ in false },
            askCar: { askCarCalls.inc() })
        let controller = CastController(env)

        // 1. 浏览器模式手动开投：不走蓝牙 hotspotFlow（askCar=0, probes=false），allowsWiFiSwitch=true。
        await controller.selectReceiverProtocol(browserSink.id)
        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现") { await controller.snapshot.receivers.rows.count == 1 }
        let browserRow = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: browserRow)
        try await waitUntil("浏览器首次连上且内容源起来") {
            heldBrowser.connects == 1 && captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(askCarCalls.value, 0, "浏览器模式绝不走车机蓝牙 askCar")
        XCTAssertEqual(requests.all.last?.probesWithoutCredentials, false)
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, true, "浏览器手动开投须允许换网")

        // 2. 换格式重来透传 allowsWiFiSwitch == true。
        try await world.emitFrame(0)
        try await waitUntil("浏览器出画面") { isStreaming(await controller.snapshot) }
        heldBrowser.setFormat(
            NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false))
        let dropped = world.clock.scheduledCount
        heldBrowser.dropSession()
        await world.clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "换格式重来前退避")
        try await waitUntil("换格式重来起第二遍") {
            world.notes.notes(about: "cast.start").map { $0["by"] } == ["user", "format"]
                && requests.all.count == 2
        }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, true, "换格式重来应保留 allowsWiFiSwitch")
        await controller.stopCasting()

        // 3. 车机模式手动开投（即使已存热点走 .asUsual）：allowsWiFiSwitch == false。
        var carEnv = CastEnvironment(
            runtime: world.runtime, sinks: [carSink], sources: [option], store: world.store)
        carEnv.hotspotFlow = HotspotFlow(applies: { _ in true }, hasSavedHotspot: { _ in true })
        let carController = CastController(carEnv)
        await carController.startDiscovery()
        try await waitUntil("车机出现") { await carController.snapshot.receivers.rows.count == 1 }
        await carController.cast(to: try unwrap(await carController.snapshot.receivers.rows.first))
        try await waitUntil("车机连上") { carSink.connects == 1 }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, false, "车机模式行为不得改变")
        await carController.stopCasting()

        // 4. 组合根接线锚点。
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let regSource = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/ExperimentalCarPlayRegistration.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            regSource.contains("allowsWiFiSwitch: request.allowsWiFiSwitch && !probing"),
            "ExperimentalCarPlayRegistration 须透传 allowsWiFiSwitch")
    }

    /// 浏览器模式自动连接（by=auto）不得替用户换网：SourceRequest.allowsWiFiSwitch 须保持 false。
    func testBrowserAutoConnectDoesNotAllowWiFiSwitch() async throws {
        final class ToggleableBrowserSink: ProjectionSink, @unchecked Sendable {
            let id = SinkID("browser.receiver")
            let peer: DiscoveredPeer
            let inner: HeldSink
            private let lock = NSLock()
            private var listeners: [AsyncThrowingStream<PeerEvent, any Error>.Continuation] = []

            init(peer: DiscoveredPeer, inner: HeldSink) {
                self.peer = peer
                self.inner = inner
            }

            var capabilities: SinkCapabilities { inner.capabilities }
            var wantsGoodbyeBeforeLinkLoss: Bool { false }
            func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }
            func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
                AsyncThrowingStream { continuation in
                    lock.withLock { listeners.append(continuation) }
                    continuation.yield(.appeared(peer))
                }
            }
            func goOffline() {
                for listener in lock.withLock({ listeners }) { listener.yield(.disappeared(id: peer.id)) }
            }
            func comeOnline() {
                for listener in lock.withLock({ listeners }) { listener.yield(.appeared(peer)) }
            }
            func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
                try await inner.connect(to: peer, env: env)
            }
        }

        let world = World()
        let peer = DiscoveredPeer(
            id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"),
            identity: "BROWSER-AUTO-1")
        let held = HeldSink()
        let sink = ToggleableBrowserSink(peer: peer, inner: held)
        let requests = Requests()
        let captures = world.captures
        let option = SourceOption(
            id: TestScreenSource.sourceID,
            makeFor: { request in
                requests.add(request)
                return captures.makeSource()
            })
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.selectReceiverProtocol(sink.id)
        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现") { await controller.snapshot.receivers.rows.count == 1 }

        // 先手动投出画面记住为上次使用的接收端，再停止。
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("首次连接且内容源启动") {
            held.connects == 1 && captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, true)
        await controller.stopCasting()

        // 下一次上车（点过停止，满了十分钟它再出现）触发自动连接（by=auto）：不得允许换网。
        sink.goOffline()
        try await waitUntil("下线") { await controller.snapshot.receivers.rows.isEmpty }
        world.clock.advance(by: CastController.idleLongEnoughToRearm)
        sink.comeOnline()
        try await waitUntil("自动连接起第二遍") {
            held.connects == 2 && world.notes.notes(about: "cast.start").map { $0["by"] } == ["user", "auto"]
        }
        XCTAssertEqual(requests.all.last?.allowsWiFiSwitch, false, "自动连接不得替用户换网")
        await controller.stopCasting()
    }

    /// 浏览器模式无网手动起投时，控制器等网时限（35 s）长于激活器 30 s 换网超时，
    /// 确保满 30 s 由激活器先以 wifiCredentialsFailed 收场而非提前落成 phoneHasNoLocalNetwork。
    func testBrowserOfflineStartWaitsLongEnoughForActivator30sSwitchTimeout() async throws {
        final class SlowFailingWiFiSource: ProjectionSource, @unchecked Sendable {
            let id = SourceID("test.slow.wifi")
            let capabilities = SourceCapabilities(
                codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false,
                firstPictureComesLater: true)
            private let clock: any TimeSource
            private let failAfter: TimeSpan
            private let lock = NSLock()
            private var ended = false
            private var stopped = false
            private var continuation: AsyncStream<MediaFrame>.Continuation?
            private var timer: (any CancelToken)?

            init(clock: any TimeSource, failAfter: TimeSpan) {
                self.clock = clock
                self.failAfter = failAfter
            }

            func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
                AsyncStream { cont in
                    let alreadyStopped = lock.withLock { () -> Bool in
                        if stopped { return true }
                        continuation = cont
                        return false
                    }
                    if alreadyStopped {
                        cont.finish()
                        return
                    }
                    let token = clock.schedule(after: failAfter) { [weak self] in
                        guard let self else { return }
                        let c = self.lock.withLock { () -> AsyncStream<MediaFrame>.Continuation? in
                            self.ended = true
                            self.timer = nil
                            let out = self.continuation
                            self.continuation = nil
                            return out
                        }
                        c?.finish()
                    }
                    let cancelNow = lock.withLock { () -> Bool in
                        if stopped || ended { return true }
                        timer = token
                        return false
                    }
                    if cancelNow { token.cancel() }
                }
            }

            func inject(_ event: InputEvent) async {}

            func endingBeforeFirstPicture() async -> ContentSourceEnding? {
                lock.withLock { ended ? .wifiCredentialsFailed : nil }
            }

            func stop() async {
                let (token, cont) = lock.withLock {
                    () -> ((any CancelToken)?, AsyncStream<MediaFrame>.Continuation?) in
                    stopped = true
                    defer {
                        timer = nil
                        continuation = nil
                    }
                    return (timer, continuation)
                }
                token?.cancel()
                cont?.finish()
            }
        }

        final class StaticBrowserSink: ProjectionSink, @unchecked Sendable {
            let id = SinkID("browser.receiver")
            let peer = DiscoveredPeer(
                id: "browser-receiver", name: "浏览器车机", sinkID: SinkID("browser.receiver"))
            let inner = HeldSink()
            var capabilities: SinkCapabilities { inner.capabilities }
            var wantsGoodbyeBeforeLinkLoss: Bool { false }
            func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }
            func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
                AsyncThrowingStream { $0.yield(.appeared(peer)) }
            }
            func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
                try await inner.connect(to: peer, env: env)
            }
        }

        let link = VirtualConnectivityMonitor(initial: .down)
        let world = World(connectivity: link)
        let sink = StaticBrowserSink()
        let clock = world.clock
        let option = SourceOption(id: SourceID("test.slow.wifi")) { _ in
            SlowFailingWiFiSource(clock: clock, failAfter: .milliseconds(30_100))
        }
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: [option], store: world.store))
        await controller.selectReceiverProtocol(sink.id)
        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现") { await controller.snapshot.receivers.rows.count == 1 }

        let beforeCast = clock.scheduledCount
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        let sourceTimerArmed = await clock.newTimer(since: beforeCast, lasting: .milliseconds(30_100))
        XCTAssertTrue(sourceTimerArmed, "先起内容源应挂上 30.1 s 换网超时")
        let linkLimitArmed = await clock.newTimer(since: beforeCast, lasting: .seconds(35))
        XCTAssertTrue(linkLimitArmed, "浏览器手动换网时编排器等网时限应为 35 s")

        clock.advance(by: .milliseconds(30_100))
        try await waitUntil("激活器先于等网时限以 wifiCredentialsFailed 收场") {
            await controller.snapshot.lastFailure != nil
        }
        let snap = await controller.snapshot
        XCTAssertEqual(
            snap.lastFailure?.reason, .wifiCredentialsFailed,
            "30.1 s 时应落成 wifiCredentialsFailed 而非提前触发 LinkNeverCameUp")
    }
}

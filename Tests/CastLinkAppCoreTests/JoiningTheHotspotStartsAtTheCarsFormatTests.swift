import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 带着热点去连一台用过的车机时（投屏起头在暂定的那一台上：还没在网络上认出车机，没有身份），内容源照
/// **那台车机**记着的画面格式和屏幕 DPI 先起——控制器知道这一次是替哪一台起的。
///
/// 照暂定的那一台去查什么都查不到，只能照猜的格式先起；车机连上之后对不上、拆了重起一遍，手机的车载界面
/// 正连到一半被打断：真机上一回慢了十来秒，一回 20 秒后以「未提供车载界面」收场，再点一次（点的是清单里带着
/// 身份的那一行，查得到记着的）才成。
final class JoiningTheHotspotStartsAtTheCarsFormatTests: XCTestCase {
    private static let car = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "车机", sinkID: HeldSink.sinkID, identity: "HU-CAR")
    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    private static let hotspot = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")
    /// 没连上接收端之前估出来的格式：`HeldSink` 的能力和测试内容源的能力取交集。车机实际要的不是它。
    private static let likely = NegotiatedFormat(
        width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [SourceRequest] = []
        func append(_ request: SourceRequest) { lock.withLock { requests.append(request) } }
        var all: [SourceRequest] { lock.withLock { requests } }
    }

    private struct Rig {
        let link = VirtualConnectivityMonitor(initial: .up)
        let world: World
        let requests = Requests()
        let sink: HeldSink
        let addresses = VirtualLocalAddresses([JoiningTheHotspotStartsAtTheCarsFormatTests.onTheCarsNetwork])
        let controller: CastController

        /// - Parameter recordsMicrophone: 这台车机录不录得了麦克风（亿连那样的录得了）。
        init(recordsMicrophone: Bool = false) {
            sink = HeldSink(
                recordsMicrophone: recordsMicrophone,
                announcing: JoiningTheHotspotStartsAtTheCarsFormatTests.car)
            world = World(picturesLater: true, connectivity: link)
            let captures = world.captures
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink],
                sources: [
                    SourceOption(
                        id: TestScreenSource.sourceID,
                        makeFor: { [requests] request in
                            requests.append(request)
                            return captures.makeSource()
                        })
                ],
                store: world.store, localAddresses: addresses)
            environment.carListProtocols = [HeldSink.sinkID]
            environment.allowsBluetoothCast = true
            let hotspot = JoiningTheHotspotStartsAtTheCarsFormatTests.hotspot
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in true }, askCar: {},
                savedHotspot: { _ in hotspot })
            controller = CastController(environment)
        }

        func notes(_ topic: String) -> [DiagnosticNote] { world.notes.notes(about: topic) }

        /// 这台车投成过一次（谈成的是 `HeldSink.standard`，记在它名下），用户停了；之后它不在网络上了，手机
        /// 回到家里的网上、此刻够不着车机那张网。
        func usedTheCarThenLeftIt() async throws {
            let (controller, world) = (self.controller, self.world)
            await controller.startDiscovery()
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
            sink.goOffline()
            try await waitUntil("车机不在列表里了") { await controller.snapshot.receivers.rows.isEmpty }
            addresses.set([JoiningTheHotspotStartsAtTheCarsFormatTests.atHome])
            await controller.refreshLocalAddresses()
            link.set(.down)
        }
    }

    /// 点它那一组的「开始投屏」（带着存着的热点去连）：先起的内容源照这台车记着的格式起，不是照猜的。手机
    /// 连上车机的网、车机露面、连上之后要的正是这个格式：接上，不重起——出画面的就是先起的那一个。
    func testTheSourceStartsEarlyAtTheFormatRememberedForThatCar() async throws {
        let rig = Rig()
        try await rig.usedTheCarThenLeftIt()
        let world = rig.world
        XCTAssertEqual(world.captures.count, 1, "前提：头一次投屏用了一个内容源")
        XCTAssertTrue(rig.notes("cast.source.early").isEmpty, "前提：头一次没有记着的格式，照平常的次序起")

        await rig.controller.castToLastReceiverJoiningItsHotspot()
        XCTAssertEqual(rig.notes("cast.join").last?["state"], "saved")
        let joining = await rig.controller.snapshot
        XCTAssertNil(joining.session?.peer.identity, "前提：这一次起头在暂定的那一台上")
        try await waitUntil("内容源先起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let early = try XCTUnwrap(rig.notes("cast.source.early").last)
        XCTAssertEqual(
            [early["n"], early["width"], early["height"], early["fps"], early["basis"]],
            ["2", "1280", "720", "30", "remembered"], "照这台车记着的格式先起，不是照猜的 1920x1080")
        XCTAssertEqual(world.captures.latestSource?.startedFormat, HeldSink.standard)
        XCTAssertNotEqual(HeldSink.standard, Self.likely, "前提：猜的和它实际要的不一样")

        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        rig.link.set(.up)
        rig.sink.comeOnline()
        try await waitUntil("车机连上、接上了") { rig.notes("cast.source.attach").count == 1 }
        XCTAssertEqual(rig.notes("cast.source.attach").first?["outcome"], "joined", "对得上：不重起")
        try await world.emitFrame(1)
        try await waitUntil("出画面了") { isStreaming(await rig.controller.snapshot) }
        XCTAssertEqual(world.captures.count, 2, "出画面的就是先起的那一个")
        let casting = await rig.controller.snapshot
        XCTAssertEqual(casting.session?.peer.identity, "HU-CAR")
        await rig.controller.stopCasting()
    }

    /// 这台车配过「屏幕 DPI」：先起的那一个报给手机的界面大小照它配的算（`cast.interface.size` 那一笔带着
    /// 配的数），不是照暂定的那一台查不到、当成「自动」。不然接上之后这一次投屏的界面大小就不是用户配的那个。
    func testTheEarlySourceIsSizedByThatCarsScreenDPI() async throws {
        let rig = Rig()
        try await rig.usedTheCarThenLeftIt()
        await rig.controller.setInterfaceSize(.dotsPerInch(160), for: Self.car)

        await rig.controller.castToLastReceiverJoiningItsHotspot()
        let world = rig.world
        try await waitUntil("内容源先起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let sized = try XCTUnwrap(rig.notes("cast.interface.size").last { $0["n"] == "2" })
        XCTAssertNotEqual(sized["choice"], "default", "照这台车配的屏幕 DPI")
        XCTAssertEqual(sized["pixels"], "1280x720")
        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        rig.link.set(.up)
        rig.sink.comeOnline()
        try await waitUntil("定位到这台车，接上先起的那个") { rig.notes("cast.source.attach").count == 1 }
        XCTAssertTrue(rig.notes("ble.cast.unapplied").isEmpty, "带上了这台车的 DPI，不能说没用")
        await rig.controller.stopCasting()
    }

    /// 这台车在握手里报过蓝牙地址、实验功能「向手机报告车机蓝牙地址」开着：带着热点去连的那一次起头在暂定的
    /// 那一台上（没有身份，照它查什么都查不到），先起的内容源带的照样是这台车名下记着的地址——和屏幕 DPI、
    /// 有没有麦克风一样照「替哪一台起的」查。通话和 Siri 的声音经不经车机走也照常带着。
    func testTheEarlySourceCarriesTheBluetoothAddressRememberedForThatCar() async throws {
        let rig = Rig(recordsMicrophone: true)
        var settings = await rig.controller.snapshot.settings
        settings.experiments.set(Experiments.carBluetoothAddress, on: true)
        await rig.controller.updateSettings(settings)
        rig.sink.sayBluetoothAddress("AA:BB:CC:DD:EE:01")
        try await rig.usedTheCarThenLeftIt()
        XCTAssertNil(rig.requests.all.first?.receiverBluetoothAddress, "头一次：还没记着，带不上")

        await rig.controller.castToLastReceiverJoiningItsHotspot()
        let (world, requests) = (rig.world, rig.requests)
        try await waitUntil("内容源先起来了") {
            requests.all.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let joining = await rig.controller.snapshot
        XCTAssertNil(joining.session?.peer.identity, "前提：这一次起头在暂定的那一台上")
        let early = try XCTUnwrap(rig.requests.all.last)
        XCTAssertEqual(early.receiverBluetoothAddress, "AA:BB:CC:DD:EE:01", "照这台车名下记着的")
        XCTAssertTrue(early.carriesVoice)
        await rig.controller.stopCasting()
    }

    /// 先起的那一个对不上车机实际要的格式、拆了重起：重起的还是这一次投屏，通话和 Siri 的声音经不经车机走、
    /// 报给手机的车机蓝牙地址都照开投那一刻带的，不看连上车机之前拨过的开关。丢了的话这一次投屏通话就不经
    /// 车机走了（或者手机又去用车机的蓝牙通话），而界面上什么都看不出来。
    func testStartingOverAfterLocatingKeepsTheVoiceAndBluetoothChoicesOfTheCast() async throws {
        let rig = Rig(recordsMicrophone: true)
        var settings = await rig.controller.snapshot.settings
        settings.experiments.set(Experiments.carBluetoothAddress, on: true)
        await rig.controller.updateSettings(settings)
        rig.sink.sayBluetoothAddress("AA:BB:CC:DD:EE:01")
        try await rig.usedTheCarThenLeftIt()

        await rig.controller.castToLastReceiverJoiningItsHotspot()
        let (world, requests) = (rig.world, rig.requests)
        try await waitUntil("内容源先起来了") {
            requests.all.count == 2 && world.captures.latestSource?.isStarted == true
        }
        let early = try XCTUnwrap(rig.requests.all.last)
        XCTAssertEqual(early.receiverBluetoothAddress, "AA:BB:CC:DD:EE:01", "前提：先起的带着")
        XCTAssertTrue(early.carriesVoice, "前提：先起的带着")

        settings.experiments.set(Experiments.carBluetoothAddress, on: false)
        settings.voiceThroughCar = false
        await rig.controller.updateSettings(settings)
        rig.sink.setFormat(Self.likely)
        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        rig.link.set(.up)
        rig.sink.comeOnline()
        try await waitUntil("对不上，重起了一个") {
            requests.all.count == 3 && world.captures.latestSource?.isStarted == true
        }
        let restarted = try XCTUnwrap(rig.requests.all.last)
        XCTAssertFalse(restarted.joinsWiFiFirst, "前提：是找到车之后重起的那一个")
        XCTAssertEqual(restarted.receiverBluetoothAddress, "AA:BB:CC:DD:EE:01", "照开投那一刻带的")
        XCTAssertTrue(restarted.carriesVoice, "照开投那一刻带的")
        XCTAssertEqual(rig.notes("cast.start").count, 2, "还是那一次投屏")
        await rig.controller.stopCasting()
    }

    func testRestartAfterLocatingUsesTheEndpointAndKeepsTheCastsChoices() async throws {
        let rig = Rig()
        try await rig.usedTheCarThenLeftIt()
        await rig.controller.setInterfaceSize(.dotsPerInch(160), for: Self.car)
        await rig.controller.castToLastReceiverJoiningItsHotspot()
        try await waitUntil("第二次按这台车上回的格式起来") { rig.notes("cast.source.early").count == 1 }
        let early = try XCTUnwrap(rig.requests.all.last)
        XCTAssertTrue(early.joinsWiFiFirst)
        XCTAssertNil(early.receiverEndpoint)
        let initialSize = try XCTUnwrap(rig.notes("cast.interface.size").last { $0["n"] == "2" })
        var settings = await rig.controller.snapshot.settings
        settings.sendsAudio.toggle()
        await rig.controller.updateSettings(settings)
        await rig.controller.setInterfaceSize(.dotsPerInch(180), for: Self.car)
        rig.sink.setFormat(Self.likely)
        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        rig.link.set(.up)
        rig.sink.comeOnline()
        try await waitUntil("这次换了布局，第二个源也启动了") {
            rig.requests.all.count == 3 && rig.world.captures.latestSource?.isStarted == true
        }
        let restarted = try XCTUnwrap(rig.requests.all.last)
        XCTAssertFalse(restarted.joinsWiFiFirst, "已找到车，不能再要求先入网")
        XCTAssertEqual(restarted.receiverEndpoint, Self.car.id)
        XCTAssertEqual(restarted.receiverKey, ReceiverInterfaceSize.key(for: Self.car))
        XCTAssertTrue(restarted.wifiForThisCast == early.wifiForThisCast)
        XCTAssertEqual(restarted.carriesAudio, early.carriesAudio)
        XCTAssertEqual(restarted.receiverHasMicrophone, early.receiverHasMicrophone)
        XCTAssertEqual(rig.notes("cast.interface.size").last?["choice"], initialSize["choice"])
        XCTAssertTrue(rig.notes("ble.cast.unapplied").isEmpty, "中途改的留给下次，不是投屏用错了车")
        XCTAssertEqual(rig.notes("cast.start").count, 2)
        await rig.controller.stopCasting()
    }

    /// 没用过的车机（「添加车机」手填热点去连的那一种）名下什么都没记：照旧照猜的格式先起。
    func testACarNeverUsedStillStartsOnALikelyFormat() async throws {
        let rig = Rig()
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        rig.link.set(.down)

        _ = await rig.controller.castToANewCar(named: "新车", joining: Self.hotspot)
        let world = rig.world
        try await waitUntil("内容源先起来了") { world.captures.latestSource?.isStarted == true }
        let early = try XCTUnwrap(rig.notes("cast.source.early").last)
        XCTAssertEqual(
            [early["width"], early["height"], early["basis"]], ["1920", "1080", "guess"])
        await rig.controller.stopCasting()
    }
}

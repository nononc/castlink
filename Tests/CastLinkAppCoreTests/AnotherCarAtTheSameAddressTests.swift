import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 这里的几台车。我的车和别人的车在同一个地址上，编号不同。
private enum Cars {
    static let address = "192.168.43.1:10930"
    static let mine = DiscoveredPeer(
        id: address, name: "我的车", sinkID: HeldSink.sinkID, identity: "HU-MINE")
    static let theirs = DiscoveredPeer(
        id: address, name: "别人的车", sinkID: HeldSink.sinkID, identity: "HU-THEIRS")
    /// 我的车换了地址。
    static let mineMoved = DiscoveredPeer(
        id: "192.168.43.91:10930", name: "我的车", sinkID: HeldSink.sinkID, identity: "HU-MINE")
    /// 原来的地址上一台没有编号的（没人宣告、试连到的）。
    static let unnamed = DiscoveredPeer(
        id: address, name: "192.168.43.1", sinkID: HeldSink.sinkID, origin: .probed)
}

/// 要等的、要重连的那一台不在，它原来的地址上换成了另一台车（车机的热点常常是同一个网关地址）：不投别人的车。
///
/// 认「同一台」按编号。几时知道编号分两种：
/// - 车机自己宣告出来的，连之前就知道：编号不同的不连，一次都不连；
/// - 没人宣告、试连到的，没有编号：说不出不是它，照旧去连——连上之后它在握手里报的编号再核一遍。
final class AnotherCarAtTheSameAddressTests: XCTestCase {
    /// 钟上的一个记号（`VirtualClock.scheduledCount`），记下来之后别处来读。
    private final class ClockMark: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private struct Rig: Sendable {
        let world: World
        let sink: HeldSink
        let controller: CastController
        /// 我的车没了的那一刻钟上的记号：这之后挂的闹钟是重连那一圈的。
        private let reconnectBegan = ClockMark()
        /// 重连前的退避有这几种长短（`ReconnectPolicy`：250 毫秒起，连着没连上就翻倍，5 秒封顶）。
        private static let backoffs: [TimeSpan] = [
            .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(5),
        ]

        /// 「这台车机名下没存着热点」的开关（`probes` 的台子用）：拨开之后点它走的是不带凭据的试投。
        let noHotspotSaved = ClockMark()
        /// 造过几个「不带凭据、只请手机来连」的内容源（`probes` 的台子才数）。
        let probed = ClockMark()

        /// - Parameter listsCars: 这一种协议的车机记进「用过的车机」那张表（App 里亿连车机就是）：握手里报的编号
        ///   和它的身份对没对上过，记在表里它那一项上。
        /// - Parameter probes: 接上「带着车机热点去请手机」那一套、手机在车机的网段上：名下没存着热点的车机
        ///   （`noHotspotSaved` 拨开之后）走不带凭据的试投。
        /// - Parameter world: 接着用这一个世界（同一份存储、同一台接收端）——App 重开之后的那一个控制器。
        /// - Parameter reconnects: 重连的额度（不给是平常的 8 次）。
        /// - Parameter lateTimer: 给了它，这么长的定时器挂上了不响（`ClockWithALateTimer`）：App 被挂起过、
        ///   到点的那一下还没轮到。
        /// - Parameter wifi: 删除与重新发现交错时，用它控制热点存储何时返回、是否成功。
        init(
            listsCars: Bool = false, probes: Bool = false, world: World = World(), sink: HeldSink? = nil,
            reconnects: Int? = nil, lateTimer: TimeSpan? = nil, wifi: (any CarWiFiStore)? = nil
        ) {
            self.world = world
            self.sink = sink ?? HeldSink(announcing: Cars.mine)
            let addresses = VirtualLocalAddresses([
                LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24)
            ])
            var sources = world.sources
            if probes {
                let (captures, probed) = (world.captures, probed)
                sources = [
                    SourceOption(
                        id: TestScreenSource.sourceID,
                        makeFor: { request in
                            if request.probesWithoutCredentials { probed.count += 1 }
                            return captures.makeSource()
                        })
                ]
            }
            var runtime = world.runtime
            if let lateTimer {
                runtime = RuntimeEnv(
                    clock: ClockWithALateTimer(inner: world.clock, holdsBack: lateTimer),
                    random: runtime.random,
                    fabric: runtime.fabric, connectivity: runtime.connectivity,
                    serviceBrowser: runtime.serviceBrowser, videoEncoders: runtime.videoEncoders,
                    notes: runtime.notes)
            }
            var environment = CastEnvironment(
                runtime: runtime, sinks: [self.sink], sources: sources, store: world.store,
                reconnect: reconnects.map { ReconnectPolicy(maxReconnects: $0) } ?? ReconnectPolicy(),
                localAddresses: probes ? addresses : nil)
            if listsCars { environment.carListProtocols = [HeldSink.sinkID] }
            if probes {
                let none = noHotspotSaved
                environment.hotspotFlow = HotspotFlow(
                    applies: { _ in true }, hasSavedHotspot: { _ in none.count == 0 })
            }
            environment.carWiFi = wifi
            controller = CastController(environment)
        }

        /// 每一次开投投的是哪个地址。
        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["peer"] } }

        /// 让出去好多轮，再到控制器那儿走几个来回：有不该来的东西的话，这会儿它就来了。
        func settle() async {
            for _ in 0..<200 { await Task.yield() }
            for _ in 0..<20 { _ = await controller.intentsSoFar }
        }

        func waitUntilListed(_ peers: [DiscoveredPeer], _ what: String) async throws {
            let controller = self.controller
            try await waitUntil(what) { await controller.snapshot.receivers.rows.map(\.peer) == peers }
        }

        /// 找到过我的车，之后它从清单里没了，用户改好热点、点了保存接着重试：正等着它出现。
        func waitForMyCarToComeBack() async throws {
            await controller.startDiscovery()
            try await waitUntilListed([Cars.mine], "我的车出现在清单里")
            sink.report(.disappeared(id: Cars.address))
            try await waitUntilListed([], "我的车下线了")
            await controller.castWhenListed(Cars.mine)
            let waiting = await controller.snapshot.awaitedReceiver
            XCTAssertEqual(waiting?.state, .waiting, "前提：正等着它出现")
            XCTAssertEqual(waiting?.peer, Cars.mine)
        }

        /// 投到我的车上，第一帧画面到了它那一头（「等车机回来」的期限只管出过画面的）。
        func castToMyCarUntilPicture() async throws {
            await controller.startDiscovery()
            try await waitUntilListed([Cars.mine], "我的车出现在清单里")
            let (controller, world) = (self.controller, self.world)
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
            try await waitUntil("第一帧画面到了车机那一头") {
                !world.notes.notes(about: "cast.picture.first").isEmpty
            }
        }

        /// 投过我的车一次（出了画面）再停掉，它下线，然后改好热点、点保存接着重试：正等着它出现。
        /// - Parameter saying: 那一次握手里我的车报的编号。报的就是它的身份的，从此它是「对上过」的。
        func waitForMyCarAfterCastingToItOnce(saying identity: String?) async throws {
            sink.sayIdentity(identity)
            try await castToMyCarUntilPicture()
            await controller.stopCasting()
            let (controller, sink) = (self.controller, self.sink)
            try await waitUntil("那一次拆完了") { sink.teardowns == 1 }
            sink.report(.disappeared(id: Cars.address))
            try await waitUntilListed([], "我的车下线了")
            await controller.castWhenListed(Cars.mine)
            let waiting = await controller.snapshot.awaitedReceiver
            XCTAssertEqual(waiting?.state, .waiting, "前提：正等着它出现")
            XCTAssertEqual(waiting?.peer, Cars.mine)
            XCTAssertEqual(sink.connectsBegun, 1, "前提：到这里只连过那一次")
        }

        /// 等着的那一台此刻的样子：正等着、等过了点、没在等。
        var waitingState: AwaitedReceiver.State? {
            get async { await controller.snapshot.awaitedReceiver?.state }
        }

        /// 连着的那条会话断一下（车机还在原地）：等到控制器在重连。之后用 `reconnecting(until:)` 拨这一圈的退避。
        func theSessionDrops() async throws {
            reconnectBegan.count = world.clock.scheduledCount
            sink.dropSession()
            let controller = self.controller
            try await waitUntil("会话掉了，在重连") {
                guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
                return true
            }
        }

        /// 我的车没了：清单里下线、会话断了、原来的地址连不上。等到控制器照原来的地址重连过一次、没连上
        /// ——清单里没有它的时候照旧去试原来的地址（刚掉线的车机多半不在清单里）。
        func myCarGoesAway() async throws {
            let (controller, sink, clock) = (self.controller, self.sink, world.clock)
            let mark = clock.scheduledCount
            reconnectBegan.count = mark
            sink.failEveryConnect(TransportError.refused)
            sink.report(.disappeared(id: Cars.address))
            sink.dropSession()
            try await waitUntil("会话掉了，在重连") {
                guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
                return true
            }
            let backoff = ReconnectPolicy().backoff
            let armed = await clock.newTimer(since: mark, lasting: backoff)
            XCTAssertTrue(armed, "重连前的退避挂上了")
            clock.advance(by: backoff)
            try await waitUntil("照原来的地址重连了一次") { sink.connectsBegun == 2 }
            XCTAssertEqual(sink.connectTargets, [Cars.mine, Cars.mine], "清单里没有它：还是去试原来的地址")
        }

        /// 重连那一圈接着转，转到条件成立：它每挂上一只退避的闹钟就正好拨过那一只（`VirtualClock.passing`），
        /// 最多拨 `limit` 只。不是照秒数蒙着拨——那样机器忙的时候钟走完了，到点的那一次重连还没走到（门禁上
        /// 红过一回：拨了 12 秒，该有的第三次连接还没开始）。
        func reconnecting(
            until what: String, upTo limit: Int = 40, file: StaticString = #filePath, line: UInt = #line,
            _ condition: @escaping @Sendable () async -> Bool
        ) async {
            let outcome = await world.clock.passing(
                Self.backoffs, since: reconnectBegan.count, upTo: limit, until: condition)
            XCTAssertTrue(outcome.reached, "\(what)；拨过的退避：\(outcome.passed)", file: file, line: line)
        }

        /// 同上，等不到不算失败：答等没等到。`withinSeconds` 是真的秒数——等不到的时候白等这么久。
        func reconnectingQuietly(
            upTo limit: Int, withinSeconds seconds: Double,
            _ condition: @escaping @Sendable () async -> Bool
        ) async -> Bool {
            await world.clock.passing(
                Self.backoffs, since: reconnectBegan.count, upTo: limit, withinSeconds: seconds,
                until: condition
            ).reached
        }

        /// 重连那一圈再转这么多秒（照钟上的读数：一只一只退避拨过去，拨够为止）。
        func reconnecting(forSeconds seconds: Int, file: StaticString = #filePath, line: UInt = #line) async {
            let clock = world.clock
            let end = clock.now().nanos + Int64(seconds) * 1_000_000_000
            await reconnecting(until: "重连那一圈又转了 \(seconds) 秒", file: file, line: line) {
                clock.now().nanos >= end
            }
            await settle()
        }

        /// 这一次投屏收场之后钟再走 `seconds` 秒（这时钟上没有重连的闹钟了），每走一秒让该来的都来。
        func idle(seconds: Int) async {
            for _ in 0..<seconds {
                world.clock.advance(by: .seconds(1))
                await settle()
            }
        }

        var isReconnecting: Bool {
            get async {
                guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
                return true
            }
        }
    }

    /// 等着我的车，它原来的地址上出现的是编号不同的另一台：不投它，接着等；我的车在别的地址上露面了才投。
    func testWaitingForACarDoesNotCastToAnotherCarThatTookItsAddress() async throws {
        let rig = Rig()
        try await rig.waitForMyCarToComeBack()

        rig.sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "原来的地址上是别人的车")
        await rig.settle()
        XCTAssertEqual(rig.starts, [], "别人的车：不投")
        XCTAssertEqual(rig.sink.connectsBegun, 0, "编号是它自己宣告的，连之前就知道不是：一次都不连")
        let stillWaiting = await rig.controller.snapshot
        XCTAssertNil(stillWaiting.session)
        XCTAssertEqual(stillWaiting.awaitedReceiver?.state, .waiting, "接着等我的车")
        XCTAssertEqual(stillWaiting.awaitedReceiver?.peer, Cars.mine)

        rig.sink.report(.appeared(Cars.mineMoved))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("我的车换了地址出现：投它") { sink.connectTargets == [Cars.mineMoved] }
        try await waitUntil("投的是我的车") { await controller.snapshot.session?.peer == Cars.mineMoved }
        XCTAssertEqual(rig.starts, [Cars.mineMoved.id])
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver, "等到了")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 原来的地址上出现的那一台没有编号（车机的宣告没到、试连到的）：说不出不是它，照旧投。实车上经蓝牙开投 5 回里
    /// 2 回是这样找到车机的，不认的话那几回都等不到。
    func testACarWithoutANumberAtTheAwaitedAddressIsStillTakenForIt() async throws {
        let rig = Rig()
        try await rig.waitForMyCarToComeBack()

        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("没有编号的那一台：照旧去连") { sink.connectTargets == [Cars.unnamed] }
        XCTAssertEqual(rig.starts, [Cars.address])
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    // MARK: 投着的时候断了，重连

    /// 投着我的车，它没了，原来的地址上换成了编号不同的另一台：重连不去连它，一次都不连，接着等我的车；
    /// 我的车换了地址回来，连回它。
    func testReconnectingDoesNotTryAnotherCarThatTookTheAddress() async throws {
        let rig = Rig()
        try await rig.castToMyCarUntilPicture()
        try await rig.myCarGoesAway()

        // 别人的车连得上：要是去连了，就连上了。
        rig.sink.failEveryConnect(nil)
        rig.sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "原来的地址上是别人的车")
        // 半分钟（退避最长 5 秒，够再来问好几回）。
        await rig.reconnecting(forSeconds: 30)
        XCTAssertEqual(rig.sink.connectsBegun, 2, "别人的车：一次都不连")
        let reconnecting = await rig.isReconnecting
        XCTAssertTrue(reconnecting, "接着等我的车回来")
        let holding = await rig.controller.snapshot
        XCTAssertEqual(holding.session?.peer.identity, Cars.mine.identity)
        XCTAssertNil(holding.lastEnding)

        rig.sink.report(.appeared(Cars.mineMoved))
        try await rig.waitUntilListed([Cars.mineMoved, Cars.theirs], "我的车换了地址回来")
        let (controller, sink) = (rig.controller, rig.sink)
        await rig.reconnecting(until: "连回了我的车") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(sink.connectTargets, [Cars.mine, Cars.mine, Cars.mineMoved])
        let back = await controller.snapshot
        XCTAssertEqual(back.session?.peer, Cars.mineMoved)
        XCTAssertEqual(rig.starts, [Cars.address], "还是那一次投屏")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 原来的地址一直被别人的车占着：等满两分钟照「车机没回来」收场，不算失败；从头到尾没连过别人的车，
    /// 收场之后也不自己去连它。
    func testACastWhoseAddressStaysTakenEndsAsTheCarNotComingBack() async throws {
        let rig = Rig()
        try await rig.castToMyCarUntilPicture()
        try await rig.myCarGoesAway()
        rig.sink.failEveryConnect(nil)
        rig.sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "原来的地址上是别人的车")

        await rig.reconnecting(forSeconds: 100)
        let reconnecting = await rig.isReconnecting
        XCTAssertTrue(reconnecting, "没到两分钟：还在等（问过的回数早过了重连的额度，不因此提前收场）")
        let controller = rig.controller
        await rig.reconnecting(until: "等满两分钟，这一次投屏结束了", upTo: 8) {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(ended.lastEnding?.peer.identity, Cars.mine.identity)
        XCTAssertNil(ended.lastFailure, "不算失败")
        await rig.idle(seconds: 10)
        XCTAssertEqual(rig.sink.connectsBegun, 2, "到收场也没连过别人的车；收场之后也不自己去连它")
        XCTAssertEqual(rig.starts, [Cars.address])
        await controller.stopDiscovery()
    }

    // MARK: 别人的车没宣告，握上手才知道

    /// 投着我的车，它没了，原来的地址上换成了别人的车，而且它没宣告（清单里看不见）：重连照旧去试原来的地址，
    /// 握上手它报的编号和我的车先前报的不一样——当场拆掉，一帧画面都不给它，内容源不动；之后不再去连它
    /// （每连一次它就被邀请一次）。这一次投屏还是我的车的，接着等；我的车宣告出来了，连回它。
    func testAReconnectAnsweredByAnotherCarSendsItNothingAndIsNotRepeated() async throws {
        let rig = Rig()
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        try await rig.myCarGoesAway()

        rig.sink.failEveryConnect(nil)
        rig.sink.sayIdentity(Cars.theirs.identity)
        await rig.reconnecting(forSeconds: 30)
        XCTAssertEqual(rig.sink.connectsBegun, 3, "事先看不出来：握一次手，只这一次")
        XCTAssertEqual(rig.sink.connects, 2)
        XCTAssertEqual(rig.sink.teardowns, 2, "握上手的那一条当场拆了")
        XCTAssertEqual(rig.sink.videoFrames(inSession: 2).count, 0, "一帧画面都不给别人的车")
        XCTAssertEqual(rig.world.captures.count, 1, "内容源还是那一个")
        XCTAssertEqual(rig.world.captures.latestSource?.isStopped, false, "没停过")
        let reconnecting = await rig.isReconnecting
        XCTAssertTrue(reconnecting, "接着等我的车回来")
        let holding = await rig.controller.snapshot
        XCTAssertEqual(holding.session?.peer, Cars.mine, "这一次投屏还是我的车的")
        XCTAssertEqual(holding.lastReceiver?.identity, Cars.mine.identity, "没记成投过别人的车")
        XCTAssertNil(holding.lastEnding)

        rig.sink.sayIdentity(Cars.mine.identity)
        rig.sink.report(.appeared(Cars.mineMoved))
        try await rig.waitUntilListed([Cars.mineMoved], "我的车换了地址回来")
        let (controller, sink) = (rig.controller, rig.sink)
        await rig.reconnecting(until: "连回了我的车") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(sink.connectTargets, [Cars.mine, Cars.mine, Cars.mine, Cars.mineMoved])
        XCTAssertEqual(rig.starts, [Cars.address], "还是那一次投屏")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 我的车回到了原来的地址、又宣告出来了：握到过别人的车的那个地址这时才再去连，连回的是我的车。
    func testTheAddressAnotherCarAnsweredAtIsTriedAgainWhenMyCarIsAnnouncedThere() async throws {
        let rig = Rig()
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        try await rig.myCarGoesAway()
        rig.sink.failEveryConnect(nil)
        rig.sink.sayIdentity(Cars.theirs.identity)
        let (controller, sink) = (rig.controller, rig.sink)
        // 握上手、认出不是我的车、拆掉，这三步都走完了才往下：握到一半就把它报的编号换回我的车，就认不出来了。
        await rig.reconnecting(until: "握到过别人的车一次，那一条拆了") {
            sink.connectsBegun == 3 && sink.teardowns == 2
        }
        await rig.reconnecting(forSeconds: 6)
        XCTAssertEqual(rig.sink.connectsBegun, 3, "前提：握到过别人的车一次，之后不再去连它")

        rig.sink.sayIdentity(Cars.mine.identity)
        rig.sink.report(.appeared(Cars.mine))
        try await rig.waitUntilListed([Cars.mine], "我的车在原来的地址上宣告出来了")
        await rig.reconnecting(until: "连回了我的车") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(sink.connectsBegun, 4)
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 投着我的车，会话断了，它那条宣告还留在清单里（旧的），那个地址上答话的已经是另一台；随后它在另一个
    /// 地址上宣告出来——清单里有两行宣告着它的编号，旧的排在前面。握到过别人的那一行不再认，去连另一行。
    func testReconnectingTriesTheOtherRowAnnouncingMyCarAfterTheFirstAnsweredAsAnother() async throws {
        let rig = Rig()
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink) = (rig.controller, rig.sink)

        sink.sayIdentity(Cars.theirs.identity)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "旧的那一行握到了别人，拆了") {
            sink.connectsBegun == 2 && sink.teardowns == 2
        }
        sink.sayIdentity("HU-MINE", at: Cars.mineMoved.id)
        sink.report(.appeared(Cars.mineMoved))
        try await rig.waitUntilListed([Cars.mine, Cars.mineMoved], "两行都宣告着我的车的编号，旧的排在前面")
        await rig.reconnecting(until: "连回了我的车") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(sink.connectTargets.last, Cars.mineMoved)
        XCTAssertEqual(sink.connectsBegun, 3, "握到过别人的那一行没有再去连")
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0, "一帧画面都不给别人的车")
        XCTAssertEqual(rig.starts, [Cars.address], "还是那一次投屏")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 别人的车一直占着那个地址、一直没宣告：等满两分钟照「车机没回来」收场，不算失败；它只被握过一次手。
    func testACastWhoseAddressIsAnsweredByAnotherCarEndsAsTheCarNotComingBack() async throws {
        let rig = Rig()
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        try await rig.myCarGoesAway()
        rig.sink.failEveryConnect(nil)
        rig.sink.sayIdentity(Cars.theirs.identity)

        await rig.reconnecting(forSeconds: 100)
        let reconnecting = await rig.isReconnecting
        XCTAssertTrue(reconnecting, "没到两分钟：还在等")
        let controller = rig.controller
        await rig.reconnecting(until: "等满两分钟，这一次投屏结束了", upTo: 8) {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(ended.lastEnding?.peer.identity, Cars.mine.identity)
        XCTAssertNil(ended.lastFailure, "不算失败")
        XCTAssertEqual(rig.sink.connectsBegun, 3, "别人的车从头到尾只被握过一次手")
        XCTAssertEqual(rig.sink.videoFrames(inSession: 2).count, 0)
        await controller.stopDiscovery()
    }

    // MARK: 等着的时候，原来的地址上是一台没宣告的，握上手才知道

    /// 等着我的车，它原来的地址上出现一行没有编号的（别人的车，没宣告、试连到的）。我的车握手里报的编号和它的
    /// 身份对上过，所以握上手就知道这一台不是它：当场拆掉，一帧画面都不给它，不算一次失败，接着等我的车；
    /// 这个地址之后不再去连（每连一次它就被邀请一次）。我的车宣告出来了，投它。
    func testAnUnnamedCarAtTheAwaitedAddressThatIsNotItIsDroppedAfterOneHandshake() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手、不是它、拆了") { sink.connects == 2 && sink.teardowns == 2 }
        try await waitUntil("接着等我的车") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.awaitedReceiver?.state == .waiting
        }
        await rig.settle()
        XCTAssertEqual(sink.connectTargets.last, Cars.unnamed, "事先看不出来：去握了一次手")
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0, "一帧画面都不给别人的车")
        XCTAssertNotEqual(rig.world.captures.latestSource?.isStarted, true, "内容源没为它启动")
        let waiting = await controller.snapshot
        XCTAssertEqual(waiting.awaitedReceiver?.peer, Cars.mine, "等的还是我的车")
        XCTAssertNil(waiting.lastFailure, "不算一次失败")
        XCTAssertNil(waiting.lastEnding)
        XCTAssertNil(waiting.autoRetry, "不自动再试")
        XCTAssertEqual(waiting.lastReceiver?.identity, Cars.mine.identity, "没记成投过别人的车")
        let ended = rig.world.notes.notes(about: "cast.end").last
        XCTAssertEqual(ended?["cause"], "withdrawn", "记录里是「撤回」（「投屏记录」里的「开始前已取消」）")
        XCTAssertEqual(ended?["why"], "another_receiver")

        // 那一行下线又出现、清单再报一遍：都不再去连它。
        sink.report(.disappeared(id: Cars.address))
        try await rig.waitUntilListed([], "那一行下线了")
        sink.report(.appeared(Cars.unnamed))
        try await rig.waitUntilListed([Cars.unnamed], "那一行又出现了")
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "别人的车从头到尾只被握过一次手")
        let still = await rig.waitingState
        XCTAssertEqual(still, .waiting)
        // 等着的当中又点了一次保存接着重试（界面这时给的名字不一样了，认的是编号）：那一行不是它，还是不去连，
        // 重新等。
        let renamed = DiscoveredPeer(
            id: Cars.address, name: "我的车（改了名）", sinkID: HeldSink.sinkID, identity: Cars.mine.identity)
        await controller.castWhenListed(renamed)
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "再点一次重试也不再去连那一行")
        let again = await controller.snapshot
        XCTAssertNil(again.session)
        XCTAssertEqual(again.awaitedReceiver?.state, .waiting)
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] },
            ["waiting", "appeared", "waiting", "cancelled", "waiting"])

        sink.sayIdentity(Cars.mine.identity)
        sink.report(.appeared(Cars.mineMoved))
        try await waitUntil("我的车宣告出来了：投它") { sink.connectTargets.last == Cars.mineMoved }
        try await waitUntil("投的是我的车") { await controller.snapshot.session?.peer == Cars.mineMoved }
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver, "等到了")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 那一行没有编号的就是我的车（它的宣告没到、是试连到的，实车上 5 回里有 2 回）：握手里报的正是它的编号，
    /// 照常投，这一次投屏认成我的车。
    func testAnUnnamedCarAtTheAwaitedAddressThatIsItIsCast() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手，是它") {
            await controller.snapshot.session?.peer.identity == Cars.mine.identity
        }
        XCTAssertEqual(sink.connectTargets.last, Cars.unnamed)
        XCTAssertEqual(sink.teardowns, 1, "没拆")
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver, "等到了")
        XCTAssertEqual(found.session?.peer.id, Cars.address)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 我的车握手里从没报过编号（没对上过）：拿握手里的编号认它没有依据，那一行没有编号的照旧投——和原来一样。
    func testACarWhoseHandshakeNeverMatchedIsNotHeldToIt() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: nil)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("照旧投上了") { await controller.snapshot.session != nil && sink.connects == 2 }
        await rig.settle()
        XCTAssertEqual(sink.teardowns, 1, "没拆")
        let cast = await controller.snapshot
        XCTAssertNil(cast.awaitedReceiver)
        XCTAssertNotNil(cast.session)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 拆掉之后接着等，等的还是原来那一分钟：从点保存接着重试的那一下算起到点，照「没等到」留着。
    func testTheWaitThatGoesOnStillEndsAtTheOriginalMinute() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
        rig.world.clock.advance(by: .seconds(40))
        await rig.settle()

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        rig.world.clock.advance(by: .seconds(19))
        await rig.settle()
        let before = await rig.waitingState
        XCTAssertEqual(before, .waiting, "第 59 秒：还在等")
        rig.world.clock.advance(by: .seconds(2))
        try await waitUntil("到点了") { await controller.snapshot.awaitedReceiver?.state == .timedOut }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.awaitedReceiver?.peer, Cars.mine)
        XCTAssertEqual(sink.connectsBegun, 2)
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] },
            ["waiting", "appeared", "waiting", "timed_out"])
        await controller.stopDiscovery()
    }

    /// 正连着那一行没有编号的（握手还没完）用户点了停止：停就是停，不回去接着等。
    func testStoppingWhileTheUnnamedCarIsBeingTriedEndsTheWait() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.holdConnects()
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("正在连那一行") { sink.connectsBegun == 2 }
        await controller.stopCasting()
        sink.releaseConnects()
        await rig.settle()
        let stopped = await controller.snapshot
        XCTAssertNil(stopped.session)
        XCTAssertNil(stopped.awaitedReceiver, "用户点了停止：不等了")
        XCTAssertEqual(sink.connectsBegun, 2)
        XCTAssertEqual(rig.world.notes.notes(about: "cast.end").last?["cause"], "stoppedInApp")
        await controller.stopDiscovery()
    }

    /// 正替我的车在那一行没有编号的上面试着（握手还没完）：这时候是正连着我的车，不给删——和带着它的热点去连、
    /// 还没在网络上认出它的那一种一样。不然删掉之后那一行握上手不是它，控制器回头又等起一台刚删掉的车机。
    func testTheAwaitedCarCannotBeDeletedWhileAnUnnamedOneIsBeingTriedForIt() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.holdConnects()
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("正在连那一行") { sink.connectsBegun == 2 }
        let key = ReceiverInterfaceSize.key(for: Cars.mine)
        let deletedWhileTrying = await controller.deleteCar(receiverKey: key)
        XCTAssertFalse(deletedWhileTrying, "正替它连着：不给删")

        sink.releaseConnects()
        try await waitUntil("那一行拆了，接着等我的车") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        // 等着的时候删它是另一回事：照原来的规矩，删得掉，也就不等了。
        let deletedWhileWaiting = await controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deletedWhileWaiting)
        let after = await controller.snapshot
        XCTAssertNil(after.awaitedReceiver, "删掉了：不等了")
        await controller.stopDiscovery()
    }

    func testDeletingFirstStopsBothUnnamedAndIdentifiedArrivalsUntilTheStoreAnswers() async throws {
        for arrival in [Cars.unnamed, Cars.mineMoved] {
            let wifi = SlowCarWiFiStore()
            let rig = Rig(listsCars: true, wifi: wifi)
            try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
            let key = ReceiverInterfaceSize.key(for: Cars.mine)
            wifi.holdClears()
            defer { wifi.releaseClears() }
            let deleting = Task { await rig.controller.deleteCar(receiverKey: key) }
            try await waitUntil("已经开始删除") { wifi.clearsParked == 1 }
            rig.sink.holdConnects()
            defer { rig.sink.releaseConnects() }
            rig.sink.sayIdentity(Cars.theirs.identity)
            rig.sink.report(.appeared(arrival))
            try await rig.waitUntilListed([arrival], "删除期间旧地址或新地址出现")
            await rig.controller.castWhenListed(Cars.mine)
            XCTAssertEqual(rig.sink.connectsBegun, 1)
            wifi.releaseClears()
            let deleted = await deleting.value
            XCTAssertTrue(deleted)
            rig.sink.releaseConnects()
            await rig.settle()
            let snapshot = await rig.controller.snapshot
            XCTAssertNil(snapshot.awaitedReceiver)
            XCTAssertNil(snapshot.session)
            XCTAssertEqual(rig.sink.connectsBegun, 1)
            XCTAssertFalse(snapshot.cars.contains { $0.settingsKey == key && $0.remembered })
            await rig.controller.stopDiscovery()
        }
    }

    func testFailedDeletionRechecksAnArrivalWithoutAnotherAnnouncement() async throws {
        for arrival in [Cars.unnamed, Cars.mineMoved] {
            let wifi = SlowCarWiFiStore()
            let rig = Rig(listsCars: true, wifi: wifi)
            try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
            let key = ReceiverInterfaceSize.key(for: Cars.mine)
            wifi.holdClears()
            wifi.failNextClear()
            defer { wifi.releaseClears() }
            let deleting = Task { await rig.controller.deleteCar(receiverKey: key) }
            try await waitUntil("正在删除") { wifi.clearsParked == 1 }
            rig.sink.report(.appeared(arrival))
            try await rig.waitUntilListed([arrival], "这次发现发生在删除返回前")
            let during = await rig.controller.snapshot
            XCTAssertEqual(during.awaitedReceiver?.state, .waiting)
            XCTAssertNil(during.session)
            wifi.releaseClears()
            let deleted = await deleting.value
            XCTAssertFalse(deleted)
            try await waitUntil("删除失败后继续原来的等待") { rig.sink.connectsBegun == 2 }
            XCTAssertEqual(rig.sink.connectTargets.last, arrival)
            await rig.controller.stopCasting()
            await rig.controller.stopDiscovery()
        }
    }

    func testAnOldStandInCannotBringBackAWaitAfterTheNewerWaitWasCancelled() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
        rig.sink.holdConnects()
        defer { rig.sink.releaseConnects() }
        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        try await waitUntil("正在试未确认的一行") { rig.sink.connectsBegun == 2 }
        let newer = DiscoveredPeer(
            id: "192.0.2.22:5", name: "下一台", sinkID: HeldSink.sinkID, identity: "NEXT")
        await rig.controller.castWhenListed(newer)
        await rig.controller.stopWaitingForReceiver()
        rig.sink.releaseConnects()
        try await waitUntil("旧的试连结束") { rig.sink.teardowns == 2 }
        await rig.settle()
        let after = await rig.controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertNil(after.awaitedReceiver)
        await rig.controller.stopDiscovery()
    }

    func testAQueuedStandInStillOwnsTheOriginalCarDuringTeardown() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let controller = rig.controller
        rig.sink.holdTeardowns()
        defer { rig.sink.releaseTeardowns() }
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("上一趟正在收尾") { await controller.snapshot.session == nil }
        rig.sink.goOffline()
        try await rig.waitUntilListed([], "原车下线")
        rig.sink.report(.appeared(Cars.unnamed))
        try await rig.waitUntilListed([Cars.unnamed], "原地址上有未经确认的一行")
        let queued = Task { await controller.castWhenListed(Cars.mine) }
        try await waitUntil("在等收尾并未握手") { await controller.snapshot.session?.peer == Cars.unnamed }
        XCTAssertEqual(rig.sink.connectsBegun, 1)
        let deleted = await controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Cars.mine))
        XCTAssertFalse(deleted)
        rig.sink.releaseTeardowns()
        await stopping.value
        await queued.value
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 等到的那一台已经排进队，却还没开投：此刻改等另一台，跟着「出现了」排的队也得撤。
    /// 旧车有没有报编号、后来那次等待又有没有被取消，都不能让旧车抢走这次点按。
    func testANewerWaitWithdrawsAnArrivalQueuedBehindTheOldSession() async throws {
        let next = DiscoveredPeer(
            id: "192.0.2.22:5", name: "下一台", sinkID: HeldSink.sinkID, identity: "NEXT")
        for arrival in [Cars.mineMoved, Cars.unnamed] {
            for cancel in [false, true] {
                let rig = Rig(listsCars: true)
                let (controller, sink) = (rig.controller, rig.sink)
                sink.sayIdentity(Cars.mine.identity)
                try await rig.castToMyCarUntilPicture()
                sink.goOffline()
                try await rig.waitUntilListed([], "原车撤掉广播，会话还在")
                await controller.castWhenListed(Cars.mine)
                sink.holdTeardowns()
                defer { sink.releaseTeardowns() }
                sink.report(.appeared(arrival))
                try await waitUntil("原车回来，等上一趟拆完才会开投") {
                    let state = await controller.snapshot
                    return state.awaitedReceiver == nil && state.session?.peer == arrival
                        && state.session?.phase == .connecting
                }
                await controller.castWhenListed(next)
                let changed = await controller.snapshot
                XCTAssertNil(changed.session, "当场撤下排队的「正在连接」")
                XCTAssertEqual(changed.awaitedReceiver?.peer, next)
                if cancel { await controller.stopWaitingForReceiver() }
                sink.releaseTeardowns()
                try await waitUntil("上一趟拆完了") { sink.teardowns == 1 }
                await rig.settle()
                let after = await controller.snapshot
                XCTAssertNil(after.session)
                XCTAssertEqual(after.awaitedReceiver?.peer, cancel ? nil : next)
                XCTAssertEqual(rig.starts.count, 1, "原车不能再开一次")
                if !cancel {
                    sink.sayIdentity(next.identity)
                    sink.report(.appeared(next))
                    try await waitUntil("此刻能连的是后来那一台") { sink.connectsBegun == 2 }
                    XCTAssertEqual(sink.connectTargets, [Cars.mine, next])
                }
                await controller.stopCasting()
                await controller.stopDiscovery()
            }
        }
    }

    func testFailedDeletionCannotRestartACancelledOrExpiredWait() async throws {
        for cancel in [true, false] {
            let wifi = SlowCarWiFiStore()
            let rig = Rig(listsCars: true, wifi: wifi)
            try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
            wifi.holdClears()
            wifi.failNextClear()
            defer { wifi.releaseClears() }
            let controller = rig.controller
            let deleting = Task {
                await controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Cars.mine))
            }
            try await waitUntil("删除还没有返回") { wifi.clearsParked == 1 }
            rig.sink.report(.appeared(Cars.mineMoved))
            try await rig.waitUntilListed([Cars.mineMoved], "等删除时原车回来了")
            if cancel {
                await controller.stopWaitingForReceiver()
            } else {
                rig.world.clock.advance(by: CastController.receiverReappearLimit)
            }
            wifi.releaseClears()
            let deleted = await deleting.value
            XCTAssertFalse(deleted)
            await rig.settle()
            let after = await controller.snapshot
            XCTAssertNil(after.session)
            XCTAssertNotEqual(after.awaitedReceiver?.state, .waiting)
            XCTAssertEqual(rig.sink.connectsBegun, 1)
            await controller.stopDiscovery()
        }
    }

    /// 正替我的车在那一行上试着，用户又去等另一台了（给另一台存了热点、点了保存接着重试）：那一行握上手不是
    /// 我的车、拆掉之后，等的是他后点的那一台，不回头把它换成我的车。
    func testAWaitTheUserStartedForAnotherCarMeanwhileIsNotReplacedByTheEarlierOne() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.holdConnects()
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("正在连那一行") { sink.connectsBegun == 2 }
        let another = DiscoveredPeer(
            id: "192.168.50.1:10930", name: "另一台", sinkID: HeldSink.sinkID, identity: "HU-ANOTHER")
        await controller.castWhenListed(another)
        let asked = await controller.snapshot.awaitedReceiver
        XCTAssertEqual(asked?.peer, another, "前提：这会儿等的是后点的那一台")

        sink.releaseConnects()
        try await waitUntil("那一行拆了") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
        }
        await rig.settle()
        let waiting = await controller.snapshot.awaitedReceiver
        XCTAssertEqual(waiting?.peer, another, "等的还是后点的那一台")
        XCTAssertEqual(waiting?.state, .waiting)
        XCTAssertEqual(sink.connectsBegun, 2)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    /// 正连着那一行没有编号的那一会儿，我的车在别的地址上宣告出来了：那一行握上手不是它、拆掉，接着就投
    /// 宣告出来的那一台，不用等清单再变一次。
    func testMyCarAnnouncedWhileTheUnnamedOneWasBeingTriedIsCastOnceThatOneIsDropped() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        // 原来那个地址上答话的是别人的车；换了地址宣告出来的那一台是我的车自己。
        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.sayIdentity(try unwrap(Cars.mine.identity), at: Cars.mineMoved.id)
        rig.sink.holdConnects()
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("正在连那一行") { sink.connectsBegun == 2 }
        sink.report(.appeared(Cars.mineMoved))
        try await waitUntil("我的车宣告出来了") {
            await controller.snapshot.receivers.rows.contains { $0.peer == Cars.mineMoved }
        }
        XCTAssertEqual(sink.connectsBegun, 2, "那一行还在试：先不动")

        sink.releaseConnects()
        // 快照里先有这一次投屏、编排器随后才去连：等到它真的去连了再看连过哪几行。
        try await waitUntil("那一行拆了，投的是我的车") {
            await controller.snapshot.session?.peer == Cars.mineMoved && sink.connectsBegun == 3
        }
        XCTAssertEqual(sink.connectTargets, [Cars.mine, Cars.unnamed, Cars.mineMoved])
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0)
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver, "等到了")
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] },
            ["waiting", "appeared", "waiting", "appeared"])
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 「对上过」在握手那一下就记：已经在表里的车机（出画面时进的表，那条会话握手里没报编号），投着的当中断了
    /// 一下、重连的那条会话才报——这时不会再有「出画面记进表」的那一步，当场记到它那一项上。
    func testTheMatchIsKeptFromAReconnectOfACarAlreadyInTheTable() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(nil)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink) = (rig.controller, rig.sink)

        sink.sayIdentity(Cars.mine.identity)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "连回来了，握手里报了编号") { sink.connects == 2 }
        await rig.settle()
        await controller.stopCasting()
        try await waitUntil("拆完了") { sink.teardowns == 2 }

        sink.report(.disappeared(id: Cars.address))
        try await rig.waitUntilListed([], "我的车下线了")
        await controller.castWhenListed(Cars.mine)
        sink.sayIdentity(Cars.theirs.identity)
        sink.report(.appeared(Cars.unnamed))
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 3 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        XCTAssertEqual(sink.videoFrames(inSession: 3).count, 0)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    // MARK: 清单里宣告着它的编号的那一行也不一定是它

    /// 等着我的车，清单里出现一行宣告着我的车的编号的（宣告是它留下的旧的），那个地址上答话的却是另一台：握手里
    /// 报的不是它的编号——同样当场拆掉、一帧不给、接着等，那一行不再去连。我的车在原来的地址上宣告出来了
    /// （另一行），投它。
    func testARowAnnouncingTheAwaitedCarsNumberThatAnswersAsAnotherIsDroppedToo() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.mineMoved))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.connects == 2 && sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        await rig.settle()
        XCTAssertEqual(sink.connectTargets.last, Cars.mineMoved)
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0, "一帧画面都不给它")
        let waiting = await controller.snapshot
        XCTAssertEqual(waiting.awaitedReceiver?.peer, Cars.mine)
        XCTAssertNil(waiting.lastFailure)
        XCTAssertEqual(waiting.lastReceiverEndpoint, Cars.address, "没把那个地址记成我的车的")

        // 那一行再报一遍、再点一次重试：都不再去连。
        sink.report(.appeared(Cars.mineMoved))
        await rig.settle()
        await controller.castWhenListed(Cars.mine)
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "那一行只被握过一次手")
        let still = await rig.waitingState
        XCTAssertEqual(still, .waiting)

        sink.sayIdentity(Cars.mine.identity)
        sink.report(.appeared(Cars.mine))
        // 快照里先有这一次投屏、编排器随后才去连：等到它真的去连了那一行再看。
        try await waitUntil("我的车在原来的地址上宣告出来了：投它") {
            await controller.snapshot.session?.peer == Cars.mine && sink.connectTargets.last == Cars.mine
        }
        XCTAssertEqual(sink.connectsBegun, 3)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 清单里同时有两行宣告着我的车的编号：它原来的地址上那一行是旧的宣告（答话的是另一台），它自己在另一个
    /// 地址上宣告出来的那一行排在后面。握到过别人的那一行不认了，认另一行——不因为旧的那一行排在前面就一直
    /// 等到点。
    func testTheRealCarIsCastWhenAStaleRowAnnouncingItsNumberComesFirst() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.mine))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("旧的那一行握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.connects == 2 && sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }

        sink.sayIdentity("HU-MINE", at: Cars.mineMoved.id)
        sink.report(.appeared(Cars.mineMoved))
        try await rig.waitUntilListed([Cars.mine, Cars.mineMoved], "两行都宣告着我的车的编号，旧的排在前面")
        try await waitUntil("投的是后出现的那一行") {
            await controller.snapshot.session?.peer == Cars.mineMoved
                && sink.connectTargets.last == Cars.mineMoved
        }
        XCTAssertEqual(sink.connectsBegun, 3, "旧的那一行只被握过一次手")
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver, "等到了")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 握到别人的是一行没有编号的；之后我的车带着编号在**同一个地址**上宣告出来了：那是另一行，照常投。
    func testTheAwaitedCarAnnouncedAtTheAddressWhereAnotherAnsweredIsCast() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        sink.sayIdentity(Cars.mine.identity)
        sink.report(.appeared(Cars.mine))
        try await waitUntil("它自己宣告出来了：投它") {
            await controller.snapshot.session?.peer == Cars.mine && sink.connectsBegun == 3
        }
        XCTAssertEqual(sink.connectTargets, [Cars.mine, Cars.unnamed, Cars.mine])
        let found = await controller.snapshot
        XCTAssertNil(found.awaitedReceiver)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 没对上过的车机，宣告着它的编号的那一行照旧当它投（握手里报别的编号只进记录）。
    func testARowAnnouncingACarWhoseHandshakeNeverMatchedIsCastAsBefore() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: nil)

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.mineMoved))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("照旧投上了") { await controller.snapshot.session != nil && sink.connects == 2 }
        await rig.settle()
        XCTAssertEqual(sink.teardowns, 1, "没拆")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    // MARK: 点的那一行宣告着它的编号、握上手的却是别人

    /// 我的车握手里的编号对上过。它走了，原来的地址上换了一台，清单里还是它留下的那一行。点那一行：握上手报的
    /// 是别的编号——当场拆掉，别人的车一帧画面都没收到；不出失败卡，接着等我的车。
    func testTappingMyCarsOldRowWhenAnotherCarAnswersThereSendsItNoPicture() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink) = (rig.controller, rig.sink)
        await controller.stopCasting()
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }

        sink.sayIdentity(Cars.theirs.identity)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("握上手不是它：拆掉了，接着等", timeoutSeconds: 10) {
            let waiting = await controller.snapshot.awaitedReceiver?.state == .waiting
            return sink.teardowns == 2 && waiting
        }
        await rig.settle()
        XCTAssertEqual(sink.connects, 2, "只连过那一次")
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0, "别人的车一帧画面都没收到")
        let after = await controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertNil(after.lastEnding, "不出失败卡")
        XCTAssertEqual(after.awaitedReceiver?.state, .waiting, "接着等我的车")
        XCTAssertEqual(after.awaitedReceiver?.peer, Cars.mine)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    /// App 重开，清单里出现的是我的车留下的那一行——上次用的那一台，一出现就自动连。握上手报的是别人的编号：
    /// 当场拆掉，别人的车一帧画面都没收到。这一次没有人在等：不摆「正等着」，不出失败卡；那一行再闪一下也
    /// 不再去连（不一遍一遍邀请别人的车）。用户自己点它的照点的办。
    func testAutoConnectingToMyCarsOldRowWhenAnotherCarAnswersThereIsNotRepeated() async throws {
        let first = Rig(listsCars: true)
        first.sink.sayIdentity(Cars.mine.identity)
        try await first.castToMyCarUntilPicture()
        await first.controller.stopCasting()
        await first.controller.stopDiscovery()
        let sink = first.sink
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }

        sink.sayIdentity(Cars.theirs.identity)
        let rig = Rig(listsCars: true, world: first.world, sink: sink)
        let controller = rig.controller
        await controller.startDiscovery()
        let notes = rig.world.notes
        // 拆掉在前、控制器收场记那一笔在后：等那一笔记上了再看。
        try await waitUntil("自动连过去、握上手不是它、拆了", timeoutSeconds: 10) {
            sink.teardowns == 2 && notes.notes(about: "cast.end").count == 2
        }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "只连过那一次")
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0, "别人的车一帧画面都没收到")
        let after = await controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertNil(after.awaitedReceiver, "控制器自己起的：没有人在等")
        XCTAssertNil(after.lastEnding, "不出失败卡")
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.end").last.map { [$0["cause"], $0["why"]] },
            ["withdrawn", "another_receiver"])

        sink.goOffline()
        try await rig.waitUntilListed([], "那一行下线了")
        sink.comeOnline()
        try await rig.waitUntilListed([Cars.mine], "那一行又出现了")
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "按着不自动连：那一行再出现也不去")

        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("用户点的：连过去、不是它、拆了，接着等我的车") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 3 && snapshot.awaitedReceiver?.state == .waiting
        }
        XCTAssertEqual(sink.videoFrames(inSession: 3).count, 0)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    /// 用户点了我的车、那一次没连上，过几秒自动再试；再试的那一次握上手报的是别人的编号：当场拆掉，这一轮到此
    /// 为止——不接着试（每试一次就是邀请别人的车一次），不摆「正等着」。
    func testARetryThatReachesAnotherCarEndsTheRetryRound() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink, clock, notes) = (rig.controller, rig.sink, rig.world.clock, rig.world.notes)
        await controller.stopCasting()
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }

        sink.failNextConnect(TransportError.refused)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("没连上：排着再试") { await controller.snapshot.autoRetry != nil }
        let begun = sink.connectsBegun
        let ended = notes.notes(about: "cast.end").count

        sink.sayIdentity(Cars.theirs.identity)
        clock.advance(by: CastController.autoRetryDelays[0])
        try await waitUntil("再试的那一次握上手不是它、拆了", timeoutSeconds: 10) {
            sink.teardowns == 2 && notes.notes(about: "cast.end").count == ended + 1
        }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, begun + 1, "再试了一次")
        XCTAssertEqual(
            notes.notes(about: "cast.end").last.map { [$0["cause"], $0["why"], $0["frames"]] },
            ["withdrawn", "another_receiver", "0"], "别人的车一帧画面都没收到")
        let after = await controller.snapshot
        XCTAssertNil(after.session)
        XCTAssertNil(after.autoRetry, "这一轮到此为止")
        XCTAssertNil(after.awaitedReceiver, "再试是控制器自己起的：不摆「正等着」")
        XCTAssertEqual(
            notes.notes(about: "cast.retry").last.map { [$0["state"], $0["why"]] },
            ["gave_up", "another_receiver"])

        // 后面两次再试的钟点都过了：不再去连。
        clock.advance(by: .seconds(60))
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, begun + 1, "不接着试")
        await controller.stopDiscovery()
    }

    // MARK: 替它试的那一次的别的收场

    /// 那一行握手握得慢，握完已经过了等它的那一分钟：不是它、拆掉之后不再接着等，照「没等到」留着。
    func testAnUnnamedCarDroppedAfterTheMinuteIsOverLeavesTheWaitTimedOut() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
        rig.world.clock.advance(by: .seconds(59))
        await rig.settle()

        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.holdConnects()
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("正在连那一行") { sink.connectsBegun == 2 }
        rig.world.clock.advance(by: .seconds(2))
        await rig.settle()
        let trying = await controller.snapshot
        XCTAssertNil(trying.awaitedReceiver, "正试着的当中：那一分钟的闹钟不在走")
        XCTAssertNotNil(trying.session)

        sink.releaseConnects()
        try await waitUntil("那一行拆了") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil && snapshot.awaitedReceiver != nil
        }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.awaitedReceiver?.state, .timedOut, "过了点：照「没等到」留着")
        XCTAssertEqual(ended.awaitedReceiver?.peer, Cars.mine)
        XCTAssertNil(ended.lastFailure)
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] },
            ["waiting", "appeared", "timed_out"])
        // 之后我的车再出现也不自动投（到点之后的规矩照旧）：只把那一项拿掉。
        sink.sayIdentity(Cars.mine.identity)
        sink.report(.appeared(Cars.mineMoved))
        try await waitUntil("那一项拿掉了") { await controller.snapshot.awaitedReceiver == nil }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "到点之后出现的不自动投")
        await controller.stopDiscovery()
    }

    /// 拆掉之后接着等的当中 App 被挂起过（到点的那一下没轮到），过了点人才回来：回前台的那一刻就按到点算，
    /// 照「没等到」留着；之后那一行再出现也不去连。
    func testTheWaitThatGoesOnIsOverWhenTheAppComesBackPastTheMinute() async throws {
        let rig = Rig(listsCars: true, lateTimer: CastController.receiverReappearLimit)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        // 重新开始找的时候这个地址上没人报到（不然回前台那一下它又出现在清单里）。
        sink.leaveTheNetwork()
        try await rig.waitUntilListed([], "那一行下线了")

        await controller.applicationDidEnterBackground()
        rig.world.clock.advance(by: .seconds(40))
        await controller.applicationWillEnterForeground()
        let early = await rig.waitingState
        XCTAssertEqual(early, .waiting, "才 40 秒：回来照样等")

        await controller.applicationDidEnterBackground()
        rig.world.clock.advance(by: .seconds(21))
        await controller.applicationWillEnterForeground()
        let back = await controller.snapshot
        XCTAssertEqual(back.awaitedReceiver?.state, .timedOut, "回前台的那一刻就是到点")
        XCTAssertEqual(back.awaitedReceiver?.peer, Cars.mine)
        XCTAssertNil(back.lastFailure)
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] },
            ["waiting", "appeared", "waiting", "timed_out"])

        sink.report(.appeared(Cars.unnamed))
        try await waitUntil("那一项拿掉了") { await controller.snapshot.awaitedReceiver == nil }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "到点之后出现的不自动投")
        let ended = await controller.snapshot
        XCTAssertNil(ended.session)
        await controller.stopDiscovery()
    }

    /// 拆掉之后接着等，过了点、到点的那一下还没轮到，我的车先宣告出来了：照到点算，不自动投。
    func testMyCarAnnouncedPastTheMinuteBeforeTheTimerFiresIsNotCast() async throws {
        let rig = Rig(listsCars: true, lateTimer: CastController.receiverReappearLimit)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)
        rig.sink.sayIdentity(Cars.theirs.identity)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        rig.world.clock.advance(by: .seconds(61))
        await rig.settle()
        let overdue = await rig.waitingState
        XCTAssertEqual(overdue, .waiting, "到点的那一下没轮到：还记着在等")

        sink.sayIdentity(Cars.mine.identity)
        sink.report(.appeared(Cars.mineMoved))
        try await waitUntil("那一项拿掉了") { await controller.snapshot.awaitedReceiver == nil }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "已经过了点：不自动投")
        let ended = await controller.snapshot
        XCTAssertNil(ended.session)
        XCTAssertNil(ended.lastFailure)
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] },
            ["waiting", "appeared", "waiting", "timed_out"])
        await controller.stopDiscovery()
    }

    /// 那一行出现的当口上一次投屏的收尾还在途（排着队去投的那一路）：替它试的规矩照带——握上手不是它，拆掉，
    /// 接着等。
    func testTheUnnamedCarFoundWhileAnEarlierCastIsStillWindingDownIsTriedTheSameWay() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink) = (rig.controller, rig.sink)
        sink.holdTeardowns()
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("停了，收尾卡着") { await controller.snapshot.session == nil }
        sink.report(.disappeared(id: Cars.address))
        try await rig.waitUntilListed([], "我的车下线了")
        await controller.castWhenListed(Cars.mine)
        let waiting = await rig.waitingState
        XCTAssertEqual(waiting, .waiting, "前提：收尾还在途，已经在等它")

        sink.sayIdentity(Cars.theirs.identity)
        sink.report(.appeared(Cars.unnamed))
        try await rig.waitUntilListed([Cars.unnamed], "那一行出现了")
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 1, "收尾没完：还没去连")
        sink.releaseTeardowns()
        await stopping.value
        try await waitUntil("收尾完了才去连，握上手不是它，拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.connects == 2 && sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0)
        let resumed = await controller.snapshot
        XCTAssertEqual(resumed.awaitedReceiver?.peer, Cars.mine)
        XCTAssertNil(resumed.lastFailure)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    /// 那一行连不上（拒绝连接）：这是那一次投屏自己没成，照原来的规矩出失败、不回头接着等——握手都没握上，
    /// 说不出它是不是我的车。
    func testAnUnnamedCarThatCannotBeConnectedFailsTheCastAsBefore() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.failEveryConnect(TransportError.refused)
        rig.sink.report(.appeared(Cars.unnamed))
        let controller = rig.controller
        try await waitUntil("那一次没成") { await controller.snapshot.lastFailure != nil }
        let failed = await controller.snapshot
        XCTAssertNil(failed.awaitedReceiver, "没握上手：不是「不是它」，不回头等")
        XCTAssertEqual(failed.lastEnding?.peer, Cars.unnamed)
        XCTAssertEqual(rig.sink.teardowns, 1)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 那一行握手里没报编号：说不出不是它，照旧投；这一次投屏还是那一行的，不记到我的车名下。
    func testAnUnnamedCarThatSaysNothingInTheHandshakeIsCastAsBefore() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.sayIdentity(nil)
        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        try await waitUntil("照旧投上了") {
            sink.connects == 2 && world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        await rig.settle()
        let cast = await controller.snapshot
        XCTAssertEqual(cast.session?.peer, Cars.unnamed, "还是那一行")
        XCTAssertNil(cast.awaitedReceiver)
        XCTAssertEqual(sink.teardowns, 1)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 握上手是它的那一次之后照平常走：出画面、认成我的车、记成上次用的；投着的当中断了，重连握到别的编号照
    /// 重连的规矩拆掉（不是「接着等」那一路）。
    func testTheCastThatTurnedOutToBeItBehavesLikeAnyOther() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        try await waitUntil("握上了手，是它，内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        let streaming = await controller.snapshot
        XCTAssertEqual(streaming.session?.peer.identity, Cars.mine.identity)
        XCTAssertEqual(streaming.lastReceiver?.identity, Cars.mine.identity)

        sink.sayIdentity(Cars.theirs.identity)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "重连握到别的编号，拆了") { sink.connects == 3 && sink.teardowns == 3 }
        await rig.settle()
        let reconnecting = await rig.isReconnecting
        XCTAssertTrue(reconnecting, "这一次投屏还在，等我的车回来")
        let holding = await controller.snapshot
        XCTAssertNil(holding.awaitedReceiver, "不是「接着等」那一路")
        XCTAssertEqual(holding.session?.peer.identity, Cars.mine.identity)
        XCTAssertEqual(sink.videoFrames(inSession: 3).count, 0)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 这一次投屏起头在一行没有编号的上面（试连到的），握手里认成了我的车。它没了、重连的当中：这一次投屏还是
    /// 我的车的（编号不丢）；原来的地址上宣告出来的是编号不同的另一台，一次都不连——和起头在它自己宣告的那一行
    /// 上的一样；等满两分钟收场，记在我的车名下。
    func testACastThatBeganOnAnUnnamedRowIsStillThatCarsThroughReconnects() async throws {
        let rig = Rig(listsCars: true, sink: HeldSink(announcing: Cars.unnamed))
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        sink.sayIdentity(Cars.mine.identity)
        await controller.startDiscovery()
        try await rig.waitUntilListed([Cars.unnamed], "那一行在清单里")
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面，认成了我的车") {
            let snapshot = await controller.snapshot
            return isStreaming(snapshot) && snapshot.session?.peer.identity == Cars.mine.identity
        }

        sink.failEveryConnect(TransportError.refused)
        sink.report(.disappeared(id: Cars.address))
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "照原来的地址重连过一次、没连上") { sink.connectsBegun == 2 }
        await rig.settle()
        let afterOne = await controller.snapshot
        XCTAssertEqual(afterOne.session?.peer.identity, Cars.mine.identity, "重连的当中还是我的车")
        XCTAssertEqual(afterOne.session?.peer.id, Cars.address)

        sink.failEveryConnect(nil)
        sink.sayIdentity(Cars.theirs.identity)
        sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "原来的地址上宣告出来的是别人的车")
        await rig.reconnecting(forSeconds: 30)
        XCTAssertEqual(sink.connectsBegun, 2, "别人的车宣告了编号：一次都不连")
        let holding = await controller.snapshot
        XCTAssertEqual(holding.session?.peer.identity, Cars.mine.identity)

        await rig.reconnecting(until: "等满两分钟，这一次投屏结束了", upTo: 60) {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(ended.lastEnding?.peer.identity, Cars.mine.identity, "收场记在我的车名下")
        XCTAssertEqual(sink.connectsBegun, 2)
        await controller.stopDiscovery()
    }

    /// 试连到的那一行握上手认成了我的车；它换了地址宣告出来，重连连到了新地址；之后再断一次——去连的是它上一次
    /// 连上的那个地址，不退回最开始那一个。新地址上的宣告撤了（实车连上两三秒就撤）也一样。出过：第二次断线
    /// 去连的是最开始的地址，新地址还宣告着也不认。
    func testASecondDropReconnectsWhereTheCarWasLastReached() async throws {
        for stillAnnounced in [true, false] {
            let rig = Rig(listsCars: true, sink: HeldSink(announcing: Cars.unnamed))
            let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
            sink.sayIdentity(Cars.mine.identity)
            await controller.startDiscovery()
            try await rig.waitUntilListed([Cars.unnamed], "那一行在清单里")
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面，认成了我的车") {
                let snapshot = await controller.snapshot
                return isStreaming(snapshot) && snapshot.session?.peer.identity == Cars.mine.identity
            }

            sink.report(.disappeared(id: Cars.address))
            sink.report(.appeared(Cars.mineMoved))
            try await rig.waitUntilListed([Cars.mineMoved], "它换了地址宣告出来")
            try await rig.theSessionDrops()
            await rig.reconnecting(until: "头一次断线：连回了新地址") {
                let snapshot = await controller.snapshot
                return sink.connectsBegun == 2 && isStreaming(snapshot)
            }
            if !stillAnnounced {
                sink.report(.disappeared(id: Cars.mineMoved.id))
                try await rig.waitUntilListed([], "新地址上的宣告撤了")
            }

            try await rig.theSessionDrops()
            await rig.reconnecting(until: "第二次断线：又连回来了") {
                let snapshot = await controller.snapshot
                return sink.connectsBegun == 3 && isStreaming(snapshot)
            }
            XCTAssertEqual(
                sink.connectTargets.map(\.id), [Cars.address, Cars.mineMoved.id, Cars.mineMoved.id],
                "新地址上的宣告\(stillAnnounced ? "还在" : "撤了")：第二次去连的是上一次连上的地址")
            let after = await controller.snapshot
            XCTAssertEqual(after.session?.peer.identity, Cars.mine.identity)
            XCTAssertEqual(after.session?.peer.id, Cars.mineMoved.id)
            await controller.stopCasting()
            await controller.stopDiscovery()
        }
    }

    /// 试连到的那一行握上手认成了我的车；它换了地址宣告出来；断线之后去连新地址，头一回没连上——下一回还是去
    /// 新地址，不退回最开始那个地址（它早不在那儿了；车机的热点常常是同一个网关地址，那儿可能是别人的车）。
    /// 出过：去连新地址的那一下，这一次投屏记着的地址跟着改成了新地址，没连上；下一回编排器拿来问的还是最开始
    /// 那一行（没有编号），控制器认它的编号要「记着的地址就是来问的地址」，对不上，于是照没有编号的原地址去连。
    func testAFailedReconnectAtTheNewAddressIsTriedThereAgainNotAtTheOldOne() async throws {
        let rig = Rig(listsCars: true, sink: HeldSink(announcing: Cars.unnamed))
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        sink.sayIdentity(Cars.mine.identity)
        await controller.startDiscovery()
        try await rig.waitUntilListed([Cars.unnamed], "那一行在清单里")
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面，认成了我的车") {
            let snapshot = await controller.snapshot
            return isStreaming(snapshot) && snapshot.session?.peer.identity == Cars.mine.identity
        }

        sink.report(.disappeared(id: Cars.address))
        sink.report(.appeared(Cars.mineMoved))
        try await rig.waitUntilListed([Cars.mineMoved], "它换了地址宣告出来")
        sink.failNextConnect(TransportError.refused)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "新地址头一回没连上，之后连回来了") {
            let snapshot = await controller.snapshot
            return sink.connectsBegun >= 3 && isStreaming(snapshot)
        }
        XCTAssertEqual(
            sink.connectTargets.map(\.id), [Cars.address, Cars.mineMoved.id, Cars.mineMoved.id],
            "没连上的那一回之后还是去新地址")
        let after = await controller.snapshot
        XCTAssertEqual(after.session?.peer.identity, Cars.mine.identity)
        XCTAssertEqual(after.session?.peer.id, Cars.mineMoved.id)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 同上，老地址上这时已经是别人的车（宣告着别的编号）：去连新地址没连上的那一回之后，不去连别人的车——
    /// 一次都不连。出过：丢了编号照老地址去找，那儿宣告着的那一台「说不出不是它」，就去连了；握上手才拆，
    /// 别人的车白被邀请一次，这一次投屏记着的车机还跟着改成了那一台。
    func testAfterAFailedReconnectAtTheNewAddressAnotherCarAtTheOldOneIsNotInvited() async throws {
        let rig = Rig(listsCars: true, sink: HeldSink(announcing: Cars.unnamed))
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        sink.sayIdentity(Cars.mine.identity)
        await controller.startDiscovery()
        try await rig.waitUntilListed([Cars.unnamed], "那一行在清单里")
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面，认成了我的车") {
            let snapshot = await controller.snapshot
            return isStreaming(snapshot) && snapshot.session?.peer.identity == Cars.mine.identity
        }

        sink.report(.disappeared(id: Cars.address))
        sink.report(.appeared(Cars.mineMoved))
        sink.report(.appeared(Cars.theirs))
        sink.sayIdentity(try unwrap(Cars.theirs.identity), at: Cars.address)
        try await waitUntil("我的车换了地址宣告出来，老地址上是别人的车") {
            await controller.snapshot.receivers.rows.map(\.peer.id).sorted()
                == [Cars.address, Cars.mineMoved.id].sorted()
        }
        sink.failNextConnect(TransportError.refused)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "新地址头一回没连上，之后连回来了") {
            let snapshot = await controller.snapshot
            return sink.connectsBegun >= 3 && isStreaming(snapshot)
        }
        XCTAssertEqual(
            sink.connectTargets.map(\.id), [Cars.address, Cars.mineMoved.id, Cars.mineMoved.id],
            "别人的车一次都没去连")
        let after = await controller.snapshot
        XCTAssertEqual(after.session?.peer.identity, Cars.mine.identity, "这一次投屏还是我的车的")
        XCTAssertEqual(after.session?.peer.id, Cars.mineMoved.id)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 同上，开投时那一行是带着编号的：中间它那个地址上的宣告换成了一行没有编号的，重连连回去了（握手里报的
    /// 还是它）——从这一回起编排器拿来问的是那一行没有编号的。之后它换了地址宣告出来，去连新地址头一回没连上：
    /// 下一回还是去新地址。
    func testAFailedReconnectIsTriedAtTheNewAddressAgainAfterAnUnnamedRowWasUsedOnce() async throws {
        let rig = Rig(listsCars: true)
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        sink.sayIdentity(Cars.mine.identity)
        await controller.startDiscovery()
        try await rig.waitUntilListed([Cars.mine], "我的车在清单里")
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }

        sink.report(.disappeared(id: Cars.address))
        sink.report(.appeared(Cars.unnamed))
        try await rig.waitUntilListed([Cars.unnamed], "那个地址上换成了一行没有编号的")
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "头一次断线：照原地址连回去了") {
            let snapshot = await controller.snapshot
            return sink.connectsBegun == 2 && isStreaming(snapshot)
        }

        sink.report(.disappeared(id: Cars.address))
        sink.report(.appeared(Cars.mineMoved))
        try await rig.waitUntilListed([Cars.mineMoved], "它换了地址宣告出来")
        sink.failNextConnect(TransportError.refused)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "新地址头一回没连上，之后连回来了") {
            let snapshot = await controller.snapshot
            return sink.connectsBegun >= 4 && isStreaming(snapshot)
        }
        XCTAssertEqual(
            sink.connectTargets.map(\.id),
            [Cars.address, Cars.address, Cars.mineMoved.id, Cars.mineMoved.id], "没连上的那一回之后还是去新地址")
        let after = await controller.snapshot
        XCTAssertEqual(after.session?.peer.identity, Cars.mine.identity)
        XCTAssertEqual(after.session?.peer.id, Cars.mineMoved.id)
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 握上手正是它的那一次，后来（还没出过画面）断了，重连握到的是别的编号、重连的额度用完：这是这一次投屏
    /// 自己没成，照平常出失败——不是「替它试的那一行不是它」，不回头接着等。
    func testACastThatWasItButWasLaterLostToAnotherCarFailsLikeAnyOtherCast() async throws {
        let rig = Rig(listsCars: true, reconnects: 1)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.mine.identity)

        rig.sink.report(.appeared(Cars.mine))
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        try await waitUntil("握上了手，是它，内容源起来了（还没出画面）") {
            sink.connects == 2 && world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        sink.sayIdentity(Cars.theirs.identity)
        try await rig.theSessionDrops()
        await rig.reconnecting(until: "重连握到别的编号，额度用完，这一次没成") {
            await controller.snapshot.lastFailure != nil
        }
        let failed = await controller.snapshot
        XCTAssertNil(failed.session)
        XCTAssertNil(failed.awaitedReceiver, "握过手、认过了：之后没成是它自己的事，不回头等")
        XCTAssertEqual(sink.videoFrames(inSession: 3).count, 0)
        XCTAssertEqual(
            rig.world.notes.notes(about: "cast.await").map { $0["status"] }, ["waiting", "appeared"])
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 握手里报的编号和这一次投屏认定的那一台对不上的那一次（没对上过的车机，照旧投了）不算「对上过」：之后
    /// 等它时那一行没有编号的照旧投，不拿握手去拦。
    func testAHandshakeThatDidNotMatchDoesNotCountAsAMatch() async throws {
        let rig = Rig(listsCars: true)
        try await rig.waitForMyCarAfterCastingToItOnce(saying: Cars.theirs.identity)

        rig.sink.report(.appeared(Cars.unnamed))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("照旧投上了") { await controller.snapshot.session != nil && sink.connects == 2 }
        await rig.settle()
        XCTAssertEqual(sink.teardowns, 1, "没对上过：不拆")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    // MARK: 「对上过」记在哪、几时没

    /// 对上过记在存储里：App 重开（另起一个控制器，同一份存储）之后照样认。
    func testTheMatchSurvivesARelaunch() async throws {
        let first = Rig(listsCars: true)
        first.sink.sayIdentity(Cars.mine.identity)
        try await first.castToMyCarUntilPicture()
        await first.controller.stopCasting()
        await first.controller.stopDiscovery()
        // 重开的时候我的车不在网络上（在的话，上次用的那一台一出现就自动连上了，那是另一回事）。
        first.sink.leaveTheNetwork()

        let rig = Rig(listsCars: true, world: first.world, sink: first.sink)
        let (controller, sink) = (rig.controller, rig.sink)
        await controller.castWhenListed(Cars.mine)
        let waiting = await rig.waitingState
        XCTAssertEqual(waiting, .waiting, "前提：重开之后正等着它")
        sink.sayIdentity(Cars.theirs.identity)
        sink.report(.appeared(Cars.unnamed))
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    /// 删掉这台车机，「对上过」跟着没；再投一次（这一次握手里没报编号）它重新进表，是没对上过的——那一行没有
    /// 编号的照旧投。
    func testDeletingTheCarForgetsTheMatch() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        await controller.stopCasting()
        try await waitUntil("头一次拆完了") { sink.teardowns == 1 }
        let deleted = await controller.deleteCar(receiverKey: ReceiverInterfaceSize.key(for: Cars.mine))
        XCTAssertTrue(deleted)

        sink.sayIdentity(nil)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("第二次的内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("第二次出画面了") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
        try await waitUntil("第二次拆完了") { sink.teardowns == 2 }

        sink.report(.disappeared(id: Cars.address))
        try await rig.waitUntilListed([], "我的车下线了")
        await controller.castWhenListed(Cars.mine)
        sink.sayIdentity(Cars.theirs.identity)
        sink.report(.appeared(Cars.unnamed))
        try await waitUntil("照旧投上了") { await controller.snapshot.session != nil && sink.connects == 3 }
        await rig.settle()
        XCTAssertEqual(sink.teardowns, 2, "没对上过：不拆")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    // MARK: 不带凭据的试投那一路

    /// 那一行名下没存着热点、手机在它的网段上：点它走的是不带凭据的试投。替我的车试的规矩照带——握上手不是它，
    /// 拆掉，接着等。
    func testAnUnnamedCarTriedWithoutCredentialsIsDroppedTheSameWay() async throws {
        let rig = Rig(listsCars: true, probes: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        let (controller, sink) = (rig.controller, rig.sink)
        await controller.stopCasting()
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }
        sink.report(.disappeared(id: Cars.address))
        try await rig.waitUntilListed([], "我的车下线了")
        sink.report(.appeared(Cars.unnamed))
        try await rig.waitUntilListed([Cars.unnamed], "原来的地址上是一行没有编号的")
        rig.noHotspotSaved.count = 1

        // 点保存接着重试的那一下那一行已经在清单里：照点它那样走，名下没存着热点、手机在它的网段上——试投。
        sink.sayIdentity(Cars.theirs.identity)
        await controller.castWhenListed(Cars.mine)
        try await waitUntil("握上了手、不是它、拆了，接着等") {
            let snapshot = await controller.snapshot
            return sink.connects == 2 && sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        XCTAssertEqual(rig.probed.count, 1, "前提：走的是试投那一路")
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0)
        let waiting = await controller.snapshot
        XCTAssertNil(waiting.lastFailure)
        XCTAssertNil(waiting.autoRetry)
        XCTAssertEqual(waiting.awaitedReceiver?.peer, Cars.mine)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    // MARK: 保存之后接着重试

    /// 改好热点、点保存接着重试的那一下，清单里它原来的地址上是一行没有编号的（别人的车，没宣告）：去握一次手，
    /// 不是它——拆掉，照「不在」等着我的车。
    func testRetryingAfterSavingDropsAnUnnamedCarAtTheAddressThatIsNotItAndWaits() async throws {
        let rig = Rig(listsCars: true)
        rig.sink.sayIdentity(Cars.mine.identity)
        try await rig.castToMyCarUntilPicture()
        await rig.controller.stopCasting()
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("那一次拆完了") { sink.teardowns == 1 }
        sink.report(.disappeared(id: Cars.address))
        try await rig.waitUntilListed([], "我的车下线了")
        sink.report(.appeared(Cars.unnamed))
        try await rig.waitUntilListed([Cars.unnamed], "原来的地址上是一行没有编号的")
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 1, "前提：没人去连它")

        sink.sayIdentity(Cars.theirs.identity)
        await controller.castWhenListed(Cars.mine)
        try await waitUntil("握上了手、不是它、拆了，照不在等着我的车") {
            let snapshot = await controller.snapshot
            return sink.teardowns == 2 && snapshot.session == nil
                && snapshot.awaitedReceiver?.state == .waiting
        }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "只握这一次手")
        XCTAssertEqual(sink.videoFrames(inSession: 2).count, 0)
        let waiting = await controller.snapshot
        XCTAssertEqual(waiting.awaitedReceiver?.peer, Cars.mine)
        XCTAssertNil(waiting.lastFailure)
        await controller.stopWaitingForReceiver()
        await controller.stopDiscovery()
    }

    /// 改好热点、点保存接着重试的那一下，清单里它原来的地址上已经是编号不同的另一台：不当场投它，照「不在」
    /// 等着我的车。
    func testRetryingAfterSavingDoesNotCastToAnotherCarAlreadyListedAtTheAddress() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        try await rig.waitUntilListed([Cars.mine], "我的车出现在清单里")
        rig.sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "原来的地址上换成了别人的车")

        await rig.controller.castWhenListed(Cars.mine)
        await rig.settle()
        XCTAssertEqual(rig.sink.connectsBegun, 0, "别人的车：一次都不连")
        XCTAssertEqual(rig.starts, [])
        let waiting = await rig.controller.snapshot
        XCTAssertNil(waiting.session)
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting, "照不在等着我的车")
        XCTAssertEqual(waiting.awaitedReceiver?.peer, Cars.mine)
        await rig.controller.stopWaitingForReceiver()
        await rig.controller.stopDiscovery()
    }

    // MARK: 界面交来的那一行是早先看到的（填热点表单的那十几秒）

    /// 界面手里那一行是我的车在原来地址上的样子。交来开投的那一下（「保存并投屏」），我的车已经换了地址、原来的
    /// 地址上是别人的车：连的是我的车现在的地址，原来的地址一次都不连。
    func testARowSeenEarlierIsCastWhereTheCarIsNow() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        try await rig.waitUntilListed([Cars.mine], "我的车出现在清单里")
        let seenEarlier = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        rig.sink.report(.appeared(Cars.theirs))
        rig.sink.report(.appeared(Cars.mineMoved))
        let (controller, sink) = (rig.controller, rig.sink)
        try await rig.waitUntilListed([Cars.theirs, Cars.mineMoved], "我的车换了地址，原来的地址上是别人的车")

        await controller.cast(to: seenEarlier)
        try await waitUntil("去连了") { sink.connectsBegun == 1 }
        XCTAssertEqual(sink.connectTargets, [Cars.mineMoved], "连的是我的车现在的地址；原来的地址上是别人的车")
        XCTAssertEqual(rig.starts, [Cars.mineMoved.id])
        try await waitUntil("投的是我的车") { await controller.snapshot.session?.peer == Cars.mineMoved }
        XCTAssertEqual(sink.connectTargets, [Cars.mineMoved], "原来的地址一次都不连")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 同上，我的车这时不在清单里（下线了）、原来的地址上是别人的车：不连那个地址，照「不在」等着我的车；它在
    /// 别的地址上露面了才投。
    func testARowSeenEarlierWhoseAddressAnotherCarTookWaitsForTheCar() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        try await rig.waitUntilListed([Cars.mine], "我的车出现在清单里")
        let seenEarlier = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        rig.sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "原来的地址上换成了别人的车")

        await rig.controller.cast(to: seenEarlier)
        await rig.settle()
        XCTAssertEqual(rig.sink.connectsBegun, 0, "别人的车：一次都不连")
        XCTAssertEqual(rig.starts, [])
        let waiting = await rig.controller.snapshot
        XCTAssertNil(waiting.session)
        XCTAssertEqual(waiting.awaitedReceiver?.state, .waiting, "照不在等着我的车")
        XCTAssertEqual(waiting.awaitedReceiver?.peer, Cars.mine)

        rig.sink.report(.appeared(Cars.mineMoved))
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("我的车换了地址出现：投它") { sink.connectTargets == [Cars.mineMoved] }
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 那一行还在清单里原样摆着的（平常点一行就是这样）、它刚从清单里没了而地址上没有别人的：照旧连它那个地址。
    func testARowStillListedOrJustGoneIsCastAtItsAddressAsBefore() async throws {
        let listed = Rig()
        await listed.controller.startDiscovery()
        try await listed.waitUntilListed([Cars.mine], "我的车出现在清单里")
        await listed.controller.cast(to: try unwrap(await listed.controller.snapshot.receivers.rows.first))
        let listedSink = listed.sink
        try await waitUntil("连的是它那一行") { listedSink.connectTargets == [Cars.mine] }
        let casting = await listed.controller.snapshot
        XCTAssertNil(casting.awaitedReceiver)
        await listed.controller.stopCasting()
        await listed.controller.stopDiscovery()

        let gone = Rig()
        await gone.controller.startDiscovery()
        try await gone.waitUntilListed([Cars.mine], "我的车出现在清单里")
        let seenEarlier = try unwrap(await gone.controller.snapshot.receivers.rows.first)
        gone.sink.report(.disappeared(id: Cars.address))
        try await gone.waitUntilListed([], "它的宣告没了，地址上没有别人")
        await gone.controller.cast(to: seenEarlier)
        let goneSink = gone.sink
        try await waitUntil("照旧连它原来的地址") { goneSink.connectTargets == [Cars.mine] }
        let trying = await gone.controller.snapshot
        XCTAssertNil(trying.awaitedReceiver, "不改成等它")
        await gone.controller.stopCasting()
        await gone.controller.stopDiscovery()
    }

    /// 那一行没有编号（试连到的），交来的时候那个地址上的车机宣告出了编号：说不出不是它，照旧连那个地址。
    func testARowWithoutANumberSeenEarlierIsStillCastAtItsAddress() async throws {
        let rig = Rig(sink: HeldSink(announcing: Cars.unnamed))
        await rig.controller.startDiscovery()
        try await rig.waitUntilListed([Cars.unnamed], "一行没有编号的出现在清单里")
        let seenEarlier = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        rig.sink.report(.appeared(Cars.theirs))
        try await rig.waitUntilListed([Cars.theirs], "那个地址上的车机宣告出了编号")

        await rig.controller.cast(to: seenEarlier)
        let sink = rig.sink
        try await waitUntil("连的是那个地址") { sink.connectTargets.map(\.id) == [Cars.address] }
        let casting = await rig.controller.snapshot
        XCTAssertNil(casting.awaitedReceiver)
        await rig.controller.stopCasting()
        await rig.controller.stopDiscovery()
    }

    // MARK: 重连那一圈照种子随便排

    /// 清单里一台车机摆成什么样。
    private enum Listing: CaseIterable {
        /// 宣告着它自己的编号。
        case announced
        /// 那个地址上有一行，没有编号（没人宣告、试连到的）。
        case unnamed
        /// 清单里没有它。
        case absent
    }

    /// 固定种子的随机数（SplitMix64）：同一个种子每一遍给同一串。
    private struct Dice {
        var state: UInt64
        mutating func roll(_ sides: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(sides))
        }
    }

    private static let places = [Cars.address, Cars.mineMoved.id]
    private static let theirIdentity = "HU-THEIRS"

    private static func row(at place: String, _ listing: Listing, mine: Bool) -> DiscoveredPeer? {
        switch listing {
        case .absent: return nil
        case .unnamed:
            return DiscoveredPeer(
                id: place, name: String(place.prefix { $0 != ":" }), sinkID: HeldSink.sinkID, origin: .probed)
        case .announced:
            return DiscoveredPeer(
                id: place, name: mine ? "我的车" : "别人的车", sinkID: HeldSink.sinkID,
                identity: mine ? Cars.mine.identity : theirIdentity)
        }
    }

    /// 投着我的车，一轮一轮地折腾：它在两个地址之间挪、它的宣告在「带编号 / 没编号的一行 / 没有」之间换、它不在的
    /// 那个地址上来了别人的车（宣告着、不宣告、清单里没有）又走、去连的头一回连不上；每一轮断一次线，让重连那
    /// 一圈转。不管怎么排：
    /// - 宣告着别的编号的那一行一次都不去连；
    /// - 握手里报别的编号的会话一帧画面都收不到；
    /// - 这一次投屏一直在，一直记在我的车名下；
    /// - 我的车宣告着编号的时候，转不了几轮就连回它那儿，出画面。
    /// 出过（这一条照种子排出来的那一种，见上面三条）：去连新地址没连上的那一回之后丢了编号，照老地址去连
    /// 别人的车。
    ///
    /// 没摆的一种：别人的车顶着**我的车留下的旧宣告**答话（同一个编号两条宣告，另有专门的用例）。那一种里
    /// 「宣告着就连得回去」不成立——握到过别人的那个地址，上层的说法没变之前编排器不再去连，哪怕后来我的车真的
    /// 回到了那个地址上（是有意的取舍：不一遍一遍去邀请别人的车）。
    func testHoweverTheReconnectsGoTheCastNeverTurnsToAnotherCarAndComesBackWhenItCan() async throws {
        for seed in 1...16 {
            try await reconnectWalk(seed: seedBase &+ UInt64(seed), episodes: 10)
        }
    }

    private func reconnectWalk(seed: UInt64, episodes: Int) async throws {
        var dice = Dice(state: seed)
        // 开投时那一行带不带编号两种都走。
        let startsUnnamed = dice.roll(2) == 0
        let rig = Rig(
            listsCars: true, sink: HeldSink(announcing: startsUnnamed ? Cars.unnamed : Cars.mine),
            reconnects: 1000)
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        sink.sayIdentity(nil)
        sink.sayIdentity(try unwrap(Cars.mine.identity), at: Cars.address)
        sink.nobodyIs(at: [Cars.mineMoved.id])
        await controller.startDiscovery()
        try await rig.waitUntilListed([startsUnnamed ? Cars.unnamed : Cars.mine], "种子 \(seed)：那一行在清单里")
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("种子 \(seed)：内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("种子 \(seed)：正在出画面，是我的车") {
            let snapshot = await controller.snapshot
            return isStreaming(snapshot) && snapshot.session?.peer.identity == Cars.mine.identity
        }

        var story: [String] = []
        var frame = 1
        // 上一轮转完还没连回去：这一轮让我的车宣告着编号。连不回去的那一段不连着拖好几轮——断着满两分钟（钟上的）
        // 控制器照「车机没回来」收场，那是另一回事。
        var stillAway = false
        for episode in 1...episodes {
            // 这一轮世界是什么样：我的车在哪、清单里怎么摆；另一个地址上有没有别人的车、怎么摆。最后一轮我的车
            // 宣告着编号（收尾时得连得回去）。
            let mineAt = Self.places[dice.roll(2)]
            let otherPlace = Self.places.first { $0 != mineAt } ?? mineAt
            let drawn = [Listing.announced, .unnamed, .absent][dice.roll(3)]
            let mineListed = episode == episodes || stillAway ? Listing.announced : drawn
            let strangerIsThere = dice.roll(3) != 0
            let strangerListed = Listing.allCases[dice.roll(3)]
            let failsOnce = dice.roll(3) == 0
            let what =
                "种子 \(seed) 第 \(episode) 轮：我的车在 \(mineAt)（\(mineListed)），另一个地址上"
                + (strangerIsThere ? "是别人的车（\(strangerListed)）" : "没有人")
                + (failsOnce ? "，头一回连不上" : "")
            story.append(what)

            sink.sayIdentity(try unwrap(Cars.mine.identity), at: mineAt)
            sink.sayIdentity(Self.theirIdentity, at: otherPlace)
            sink.nobodyIs(at: strangerIsThere ? [] : [otherPlace])
            let rows = [
                Self.row(at: mineAt, mineListed, mine: true),
                strangerIsThere ? Self.row(at: otherPlace, strangerListed, mine: false) : nil,
            ].compactMap { $0 }
            for place in Self.places { sink.report(.disappeared(id: place)) }
            for row in rows { sink.report(.appeared(row)) }
            let expected = rows.map { "\($0.id)|\($0.identity ?? "-")" }.sorted()
            try await waitUntil("\(what)：清单摆好了") {
                await controller.snapshot.receivers.rows.map { "\($0.peer.id)|\($0.peer.identity ?? "-")" }
                    .sorted() == expected
            }
            if failsOnce { sink.failNextConnect(TransportError.refused) }
            if isStreaming(await controller.snapshot) { try await rig.theSessionDrops() }

            let backAtMyCar: @Sendable () async -> Bool = {
                let snapshot = await controller.snapshot
                return isStreaming(snapshot) && snapshot.session?.peer.id == mineAt
                    && snapshot.session?.peer.identity == Cars.mine.identity
            }
            if mineListed == .announced {
                let back = await rig.reconnectingQuietly(upTo: 16, withinSeconds: 30, backAtMyCar)
                XCTAssertTrue(
                    back,
                    "\(what)：它宣告着编号，该连回它那儿。经过：\(story)；连过：\(sink.connectTargets.map(\.id))")
            } else {
                // 没宣告着编号的时候连不连得回去不一定（它挪了地方、没人说得出那一行是它）：转几轮就算，只核下面
                // 那几条。
                _ = await rig.reconnectingQuietly(upTo: 5, withinSeconds: 0.25, backAtMyCar)
            }
            await rig.settle()

            let snapshot = await controller.snapshot
            XCTAssertNotNil(snapshot.session, "\(what)：这一次投屏还在。经过：\(story)")
            XCTAssertEqual(
                snapshot.session?.peer.identity, Cars.mine.identity,
                "\(what)：这一次投屏还记在我的车名下。经过：\(story)")
            XCTAssertEqual(
                sink.connectTargets.filter { $0.identity == Self.theirIdentity }.map(\.id), [],
                "\(what)：宣告着别的编号的那一行一次都不去连。经过：\(story)")
            guard snapshot.session != nil else { break }
            stillAway = !isStreaming(snapshot)
            if !stillAway {
                try await world.emitFrame(frame)
                frame += 1
            }
        }
        await rig.settle()
        for number in 1...max(1, sink.connects) {
            guard let made = sink.made(session: number), made.identity == Self.theirIdentity else { continue }
            XCTAssertEqual(
                sink.videoFrames(inSession: number).count, 0,
                "种子 \(seed)：握手里报别的编号的那条会话（第 \(number) 条）一帧都不该收到。经过：\(story)")
        }
        await controller.stopCasting()
        await controller.stopDiscovery()
    }
}

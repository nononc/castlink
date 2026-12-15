import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import EasyConnSink

/// 两条连接上同一时刻在途的 `send` 一共几个、最多到过几个。
private final class WritesInFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 0
    private var most = 0

    var peak: Int { lock.withLock { most } }

    func began() {
        lock.withLock {
            now += 1
            most = max(most, now)
        }
    }

    func ended() { lock.withLock { now -= 1 } }
}

/// 发送可以卡在半路的连接：卡着的那几次到 `finishSends` 才返回——照常返回，或者以「连接没了」失败。
private final class StallingTransport: Transport, @unchecked Sendable {
    let incoming = AsyncStream<Data> { _ in }
    private let lock = NSLock()
    private var gate: OneShotSignal?
    private var failing = false
    private var started: [Data] = []
    private var inFlight = 0
    private var peak = 0
    private let all: WritesInFlight

    init(stalls: Bool, counting all: WritesInFlight) {
        gate = stalls ? OneShotSignal() : nil
        self.all = all
    }

    /// 已经开始发送的数据，按开始的先后。
    var startedSends: [Data] { lock.withLock { started } }
    /// 这条连接上同一时刻在途的 `send` 最多到过几个。
    var peakConcurrentSends: Int { lock.withLock { peak } }
    /// 这条连接上此刻在途的 `send` 有几个。
    var sendsInFlight: Int { lock.withLock { inFlight } }

    /// 卡着的那几次发送返回；此后的发送不再卡。`failing`：卡着的那几次以「连接没了」失败。
    func finishSends(failing: Bool) {
        let held = lock.withLock { () -> OneShotSignal? in
            self.failing = failing
            defer { gate = nil }
            return gate
        }
        held?.fire()
    }

    func send(_ data: Data) async throws {
        let held = lock.withLock { () -> OneShotSignal? in
            started.append(data)
            inFlight += 1
            peak = max(peak, inFlight)
            return gate
        }
        all.began()
        defer {
            all.ended()
            lock.withLock { inFlight -= 1 }
        }
        guard let held else { return }
        _ = await held.wait()
        if lock.withLock({ failing }) { throw TransportError.closed }
    }

    func close() async {}
}

private func picture(_ index: Int) -> Data { Data([0xF0, UInt8(index)]) }

/// 数被叫了几回。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

/// 车机换了一条视频连接（它的应用从后台回来）而旧连接上有一次发送还卡着：新连接上的头一幅不能漏。
///
/// 出过的事：旧连接上那次发送很晚才以失败返回。这之前新连接已经接上、关键帧已经排进来、车机也来拉过了——可
/// 这几下都碰上「有一轮正在发」就各自返回了；那一轮等到失败回来，看是失败就直接收工，没有回头再看一眼队列。
/// 队里一幅、车机欠着一次应答、线上什么都没写，要等内容源的下一帧来才动——画面不动的时候下一帧可能很久不来。
final class MediaChannelSwapTests: XCTestCase {
    private func order(_ transport: StallingTransport) -> [Int] {
        // 线上的一幅是 4 字节长度加帧体，帧体最后一个字节是序号。
        transport.startedSends.compactMap { $0.last.map(Int.init) }
    }

    private enum Order: String, CaseIterable {
        /// 新连接接上、关键帧排进来、车机来拉，然后旧的那次发送以失败返回。
        case oldWriteFailsLate = "旧连接上的发送晚了才失败"
        /// 同上，旧的那次发送是照常返回的（连接关之前字节已经交给了系统）。
        case oldWriteSucceedsLate = "旧连接上的发送晚了才成"
        /// 新连接接上之后车机先来拉，关键帧后到，然后旧的那次发送以失败返回。
        case pullComesBeforeTheKeyframe = "新连接上车机先来拉、关键帧后到"
    }

    /// 三种先后都一样：旧的那次发送返回之后，不用内容源再给一帧，新连接上的头一幅（关键帧）就发出去；同一条
    /// 连接上任何时刻最多一次发送在途。
    func testTheFirstPictureOnANewVideoLinkGoesOutOnceTheOldWriteReturns() async throws {
        for swap in Order.allCases {
            let what = swap.rawValue
            let writes = WritesInFlight()
            let channel = MediaChannel(maxDepth: 64, prefetch: 1, holdNanos: 0)
            let old = StallingTransport(stalls: true, counting: writes)
            let new = StallingTransport(stalls: false, counting: writes)
            await channel.attach(old, link: 1, keyframeSink: {})
            let first = Task { await channel.enqueue(picture(0), keyframe: true) }
            try await waitUntil("\(what)：旧连接上那一幅开始发、卡住了") { old.startedSends.count == 1 }

            // 车机换了一条视频连接（照会话换连接的先后：放下旧的、接上新的）。
            await channel.detach()
            await channel.attach(new, link: 2, keyframeSink: {})
            switch swap {
            case .oldWriteFailsLate, .oldWriteSucceedsLate:
                await channel.enqueue(picture(9), keyframe: true)
                await channel.grantCredit()
            case .pullComesBeforeTheKeyframe:
                await channel.grantCredit()
                await channel.enqueue(picture(9), keyframe: true)
            }

            old.finishSends(failing: swap != .oldWriteSucceedsLate)
            try await waitUntil("\(what)：新连接上的头一幅发出去了") { new.startedSends.count == 1 }
            XCTAssertEqual(order(new), [9], what)
            let depth = await channel.depth
            XCTAssertEqual(depth, 0, "\(what)：队里不留着它")
            XCTAssertEqual(old.peakConcurrentSends, 1, what)
            XCTAssertEqual(new.peakConcurrentSends, 1, what)

            // 之后照常：再来一幅、车机再拉一次，接着发。
            await channel.grantCredit()
            await channel.enqueue(picture(10), keyframe: false)
            try await waitUntil("\(what)：下一幅接着发") { new.startedSends.count == 2 }
            XCTAssertEqual(order(new), [9, 10], what)
            XCTAssertEqual(order(old), [0], "\(what)：旧连接上不再写")
            XCTAssertEqual(new.peakConcurrentSends, 1, what)
            let accepted = await first.value
            XCTAssertTrue(accepted, "旧连接的迟到写结果不改变之前的入队结果")
        }
    }

    /// 入队不等这一帧上线：发送卡着的时候，入队、车机来拉都当场返回（编排器的发帧循环不跟着卡，排在后面的声音
    /// 才过得去）；卡着的那一下回来之后，这期间排进来的按序接着发。
    func testEnqueueingDoesNotWaitForAStuckWrite() async throws {
        let writes = WritesInFlight()
        let channel = MediaChannel(maxDepth: 64, prefetch: 1, holdNanos: 0)
        let link = StallingTransport(stalls: true, counting: writes)
        await channel.attach(link, link: 1, keyframeSink: {})
        // 这几下要是等发送，用例就停在这里了。
        await channel.enqueue(picture(0), keyframe: true)
        try await waitUntil("头一幅开始发、卡住了") { link.startedSends.count == 1 }
        for index in 1...3 { await channel.enqueue(picture(index), keyframe: false) }
        for _ in 0..<3 { await channel.grantCredit() }
        XCTAssertEqual(order(link), [0], "上一幅没发完，不发下一幅")

        link.finishSends(failing: false)
        try await waitUntil("排着的按序发完") { link.startedSends.count == 4 }
        XCTAssertEqual(order(link), [0, 1, 2, 3])
        XCTAssertEqual(writes.peak, 1, "任一时刻至多一次发送在途")
    }

    /// 一次发送失败了（连接不可用了）、这条连接还没被放下的那一会儿：后面来的帧不排——排了也没人发，只会排满、
    /// 清队、白向内容源要关键帧（它每要一次，手机就把编码从头来一遍）。换上新的连接之后照常。
    func testFramesThatArriveOnALinkThatCanNoLongerBeWrittenDoNotPileUp() async throws {
        let writes = WritesInFlight()
        let asked = Counter()
        let channel = MediaChannel(maxDepth: 3, prefetch: 1, holdNanos: 0)
        let dead = StallingTransport(stalls: true, counting: writes)
        await channel.attach(dead, link: 1, keyframeSink: { asked.add() })
        await channel.enqueue(picture(0), keyframe: true)
        try await waitUntil("头一幅开始发、卡住了") { dead.startedSends.count == 1 }
        dead.finishSends(failing: true)
        try await waitUntil("那一下以失败返回，写任务收工") { await channel.writerIsIdle && dead.sendsInFlight == 0 }

        for index in 1...20 { await channel.enqueue(picture(index), keyframe: false) }
        let depth = await channel.depth
        XCTAssertEqual(depth, 0, "写不动的连接上不排帧")
        XCTAssertEqual(asked.count, 0, "不为它向内容源要关键帧")
        XCTAssertEqual(order(dead), [0], "也不再往上写")

        let next = StallingTransport(stalls: false, counting: writes)
        await channel.detach()
        await channel.attach(next, link: 2, keyframeSink: { asked.add() })
        await channel.enqueue(picture(30), keyframe: true)
        try await waitUntil("新连接上照常发") { next.startedSends.count == 1 }
        XCTAssertEqual(order(next), [30])
    }

    /// 收尾、放下连接之后，原来那个写任务不再往线上写：卡着的那次发送随着它被取消而放手；之后就算队里有帧、
    /// 车机欠着应答，旧连接上也不再有新的发送。
    func testNothingMoreIsWrittenOnALinkAfterItIsClosedOrDetached() async throws {
        for ending in ["收尾", "放下连接"] {
            let writes = WritesInFlight()
            let channel = MediaChannel(maxDepth: 64, prefetch: 1, holdNanos: 0)
            let link = StallingTransport(stalls: true, counting: writes)
            await channel.attach(link, link: 1, keyframeSink: {})
            await channel.enqueue(picture(0), keyframe: true)
            try await waitUntil("\(ending)：头一幅开始发、卡住了") { link.startedSends.count == 1 }
            await channel.enqueue(picture(1), keyframe: false)
            await channel.grantCredit()

            if ending == "收尾" { await channel.close() } else { await channel.detach() }
            try await waitUntil("\(ending)：卡着的那次发送放手了") { link.sendsInFlight == 0 }
            await channel.enqueue(picture(2), keyframe: true)
            await channel.grantCredit()
            link.finishSends(failing: false)
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(order(link), [0], "\(ending)：之后这条连接上不再写")
        }
    }
}

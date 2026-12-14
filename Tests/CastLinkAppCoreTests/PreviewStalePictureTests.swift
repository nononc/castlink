import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 预览的画面不新鲜了，取帧口要说得出来（`PreviewEvent.stale`）：界面拿「屏上是实时画面」决定许不许照着它操作，
/// 旧的一幅留作封面可以，照着它点不行。
///
/// 出过的事：取帧口只给两种——一帧画面、清屏。两种时候排着的是旧画面，照样当平常的一帧给出去，界面每画上
/// 一帧就认「有实时画面」：
/// - 这一位跟不上、排满被丢过帧：排着的那 30 帧是丢之前的（至少半秒以前），给完之后到下一个关键帧之间画面
///   停着不动。
/// - 内容源换了一条码流（为换画面尺寸重新开始的那一趟）：排着的、屏上的是上一条码流的，新码流的关键帧还没来。
///
/// 现在：这两种时候排着的那几帧带着「不新鲜」给（照常画，留作封面）；换码流的那一刻它那头没有排着的、屏上
/// 停着一幅的，单独说一声。之后头一个平常的一帧一定是起得了解码的关键帧——从它起又是实时的。
final class PreviewStalePictureTests: XCTestCase {
    private static let code = Data([0, 0, 0, 1])
    private static let sps = Data([0x67, 0x64, 0x00, 0x2A])
    private static let pps = Data([0x68, 0xEE, 0x3C])

    private static func unit(_ nals: Data...) -> Data {
        nals.reduce(into: Data()) { out, nal in
            out.append(code)
            out.append(nal)
        }
    }

    /// 自己带齐参数集的关键帧。
    private static func key(_ mark: UInt8) -> VideoFrame {
        VideoFrame(
            codec: .h264, annexB: unit(sps, pps, Data([0x65, 0x88, mark])), ptsNanos: Int64(mark),
            keyframe: true)
    }

    private static func delta(_ mark: UInt8) -> VideoFrame {
        VideoFrame(
            codec: .h264, annexB: unit(Data([0x41, 0x9A, mark])), ptsNanos: Int64(mark), keyframe: false)
    }

    /// 像界面那样一直取着的一位：取到的按先后记下。
    private final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [PreviewEvent] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<PreviewEvent>) {
            task = Task { [weak self] in
                for await event in stream { self?.lock.withLock { self?.seen.append(event) } }
            }
        }

        var events: [PreviewEvent] { lock.withLock { seen } }
        func cancel() { task?.cancel() }
    }

    /// 没人取、排满了又来一帧（被丢了）：排着的那 30 帧从这一下起不新鲜——之后来取，拿到的每一帧都带着
    /// 「不新鲜」；到下一个排得进的关键帧才是平常的一帧。
    func testFramesQueuedBeforeADropAreHandedOverAsStale() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        let room = PreviewTap.backlog
        var iterator = tap.subscribe().makeAsyncIterator()
        feed.offer(Self.key(1))
        for mark in 2...room { feed.offer(Self.delta(UInt8(mark))) }
        feed.offer(Self.delta(UInt8(room + 1)))  // 排不进：从这一下起它后面接不上了
        feed.offer(Self.delta(UInt8(room + 2)))

        var got: [PreviewEvent] = []
        for _ in 0..<room {
            let event = await iterator.next()
            got.append(try XCTUnwrap(event))
        }
        let expected =
            [PreviewEvent.stale(Self.key(1))] + (2...room).map { .stale(Self.delta(UInt8($0))) }
        XCTAssertEqual(got, expected, "排着的照常给（还是连着的），可都不算实时画面")

        feed.offer(Self.delta(100))
        feed.offer(Self.key(101))
        feed.offer(Self.delta(102))
        let resumed = await iterator.next()
        XCTAssertEqual(resumed, .frame(Self.key(101)), "下一个排得进的关键帧：从它起又是实时的")
        let after = await iterator.next()
        XCTAssertEqual(after, .frame(Self.delta(102)))
    }

    /// 一直取得上的那一位：从头到尾都是平常的一帧，没有「不新鲜」。
    func testAViewerThatKeepsUpNeverSeesStale() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.key(1))
        for mark in 2...60 {
            feed.offer(Self.delta(UInt8(mark)))
            try await waitUntil("第 \(mark) 帧取走了") { watcher.events.count == mark }
        }
        XCTAssertEqual(
            watcher.events, [.frame(Self.key(1))] + (2...60).map { .frame(Self.delta(UInt8($0))) })
        watcher.cancel()
    }

    /// 换了一条码流，上一条码流排着没取走的：照常给，带着「不新鲜」；新码流从它的关键帧起是平常的一帧。
    func testFramesOfTheStreamBeforeAreHandedOverAsStaleOnceANewStreamBegan() async throws {
        let tap = PreviewTap()
        let old = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        old.offer(Self.key(1))
        old.offer(Self.delta(2))
        let new = tap.beginStream()
        old.offer(Self.delta(3))  // 旧口子：不收
        new.offer(Self.delta(99))  // 新码流在它的关键帧之前的：不给
        new.offer(Self.key(100))
        var got: [PreviewEvent] = []
        for _ in 0..<3 {
            let event = await iterator.next()
            got.append(try XCTUnwrap(event))
        }
        XCTAssertEqual(got, [.stale(Self.key(1)), .stale(Self.delta(2)), .frame(Self.key(100))])
    }

    /// 换码流的那一刻这一位正等着下一帧（排着的取完了）、屏上停着上一条码流的一幅：当场说一声「不新鲜」，
    /// 不等新码流的关键帧来。连着换两回只说一次。
    func testAViewerShowingTheOldStreamIsToldAtOnceWhenANewStreamBegins() async throws {
        let tap = PreviewTap()
        let old = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        old.offer(Self.key(1))
        try await waitUntil("一帧到了") { watcher.events.count == 1 }

        _ = tap.beginStream()
        try await waitUntil("换码流的那一下说了一声") { watcher.events.count == 2 }
        XCTAssertEqual(watcher.events, [.frame(Self.key(1)), .stale(nil)])
        let new = tap.beginStream()
        new.offer(Self.key(2))
        try await waitUntil("新码流的关键帧到了") { watcher.events.count == 3 }
        XCTAssertEqual(
            watcher.events, [.frame(Self.key(1)), .stale(nil), .frame(Self.key(2))], "连着换两回只说一次")
        watcher.cancel()
    }

    /// 说过一次「不新鲜」、关键帧来了又是实时画面之后，内容源再换一条码流：还得再说一声——「说过了」只管到
    /// 下一个平常的一帧为止。这一位每一帧都取走了（换码流时它那头没有排着的）：两回换码流各说一声。
    func testAViewerThatKeepsUpIsToldAtEachNewStream() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.key(1))
        try await waitUntil("一帧到了") { watcher.events.count == 1 }
        feed = tap.beginStream()
        try await waitUntil("头一回换码流说了一声") { watcher.events.count == 2 }
        feed.offer(Self.key(2))
        try await waitUntil("新码流的关键帧到了") { watcher.events.count == 3 }
        feed = tap.beginStream()
        feed.offer(Self.key(3))
        try await waitUntil("第二回换码流之后的关键帧到了") { watcher.events.last == .frame(Self.key(3)) }
        XCTAssertEqual(
            watcher.events,
            [.frame(Self.key(1)), .stale(nil), .frame(Self.key(2)), .stale(nil), .frame(Self.key(3))],
            "第二回也说了一声")
        watcher.cancel()
    }

    /// 还什么都没给过它的那一位（屏上是空的）：换码流不用说「不新鲜」。清过屏之后也一样。
    func testAViewerWithNothingOnScreenIsNotToldAnythingWhenANewStreamBegins() async throws {
        let tap = PreviewTap()
        let old = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        _ = tap.beginStream()
        let again = tap.beginStream()
        again.offer(Self.key(1))
        try await waitUntil("一帧到了") { watcher.events.count == 1 }
        XCTAssertEqual(watcher.events, [.frame(Self.key(1))], "屏上是空的：没有可说不新鲜的")

        tap.clear()
        try await waitUntil("清屏到了") { watcher.events.count == 2 }
        let next = tap.beginStream()
        next.offer(Self.key(2))
        try await waitUntil("下一次的关键帧到了") { watcher.events.count == 3 }
        XCTAssertEqual(watcher.events, [.frame(Self.key(1)), .cleared, .frame(Self.key(2))])
        watcher.cancel()
        _ = old
    }

    /// 排着不新鲜的那几帧时一次投屏结束了：排着的扔掉，只收到一次清屏。
    func testClearingDropsTheStaleFramesAndSaysClearedOnce() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        feed.offer(Self.key(1))
        for mark in 2...(PreviewTap.backlog + 1) { feed.offer(Self.delta(UInt8(mark))) }
        tap.clear()
        let first = await iterator.next()
        XCTAssertEqual(first, .cleared)
        let next = tap.beginStream()
        next.offer(Self.key(50))
        let second = await iterator.next()
        XCTAssertEqual(second, .frame(Self.key(50)))
    }

    // MARK: 照种子随便排

    /// 每帧一个编号（放在时间戳里）：照它认是哪一帧。
    private static func numbered(_ serial: Int, key: Bool) -> VideoFrame {
        let picture = key ? unit(sps, pps, Data([0x65, 0x88, 0x01])) : unit(Data([0x41, 0x9A, 0x01]))
        return VideoFrame(codec: .h264, annexB: picture, ptsNanos: Int64(serial), keyframe: key)
    }

    /// 内容源出帧（关键帧、增量帧）、换一条码流、一次投屏结束清屏、往已经作废的旧口子里塞帧，照种子随便排
    /// 400 步；两位订的人——一位一直取着，一位一直不取（排满被丢帧），最后才取。不管怎么排，各自取到的那一串：
    /// - 头一个平常的一帧、「不新鲜」或者清屏之后的头一个平常的一帧，一定是关键帧；
    /// - 平常的增量帧前面紧挨着的一定是它在同一条码流里的上一帧（中间没有缺）；
    /// - 带着画面的都照出帧的先后来，不重不乱；
    /// - 单独的一声「不新鲜」不连着说两遍、屏上是空的时候不说。
    func testWhateverTheOrderWhatAViewerGetsIsDecodableAndSaysStaleWhenItShould() async throws {
        for seed in (1...60).map({ seedBase &+ UInt64($0) }) {
            var state = seed
            func below(_ bound: Int) -> Int {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return Int((z ^ (z >> 31)) % UInt64(bound))
            }
            let tap = PreviewTap()
            var feed = tap.beginStream()
            var old: PreviewTap.Inlet?
            let keepsUp = Watcher(tap.subscribe())
            let lateStream = tap.subscribe()
            try await waitUntil("种子 \(seed)：两位都订上了") { tap.viewerCount == 2 }
            // 每一帧：是哪一条码流的第几帧（从 0 数）。
            var made: [Int: (stream: Int, index: Int)] = [:]
            var (serial, stream, index) = (0, 0, 0)
            for _ in 0..<400 {
                switch below(40) {
                case 0:
                    old = feed
                    feed = tap.beginStream()
                    (stream, index) = (stream + 1, 0)
                case 1:
                    tap.clear()
                    old = feed
                    feed = tap.beginStream()
                    (stream, index) = (stream + 1, 0)
                case 2:
                    // 旧口子：不收。
                    serial += 1
                    old?.offer(Self.numbered(serial, key: below(2) == 0))
                default:
                    serial += 1
                    made[serial] = (stream, index)
                    feed.offer(Self.numbered(serial, key: index == 0 || below(25) == 0))
                    index += 1
                }
            }
            // 一直不取的那一位现在来取。排着的都是现成的：取到一会儿没有新的为止（取少了只是少核一截）。
            let late = Watcher(lateStream)
            for watcher in [keepsUp, late] {
                var seen = -1
                var quiet = 0
                while quiet < 20 {
                    try await Task.sleep(nanoseconds: 1_000_000)
                    let count = watcher.events.count
                    quiet = count == seen ? quiet + 1 : 0
                    seen = count
                }
            }

            for (who, events) in [("一直取着的", keepsUp.events), ("最后才取的", late.events)] {
                let context = "种子 \(seed)，\(who)那一位"
                var needsKey = true
                var shown = false
                var lastPicture: Int?
                var previous: PreviewEvent?
                for event in events {
                    switch event {
                    case .frame(let frame):
                        let number = Int(frame.ptsNanos)
                        let place = try XCTUnwrap(made[number], "\(context)：取到了一帧没出过的（或者旧口子里的）")
                        if needsKey {
                            XCTAssertTrue(frame.keyframe, "\(context)：第 \(number) 帧该是关键帧")
                        } else if !frame.keyframe {
                            let before = lastPicture.flatMap { made[$0] }
                            XCTAssertEqual(before?.stream, place.stream, "\(context)：第 \(number) 帧前面缺了帧")
                            XCTAssertEqual(before?.index, place.index - 1, "\(context)：第 \(number) 帧前面缺了帧")
                        }
                        XCTAssertGreaterThan(number, lastPicture ?? 0, "\(context)：先后乱了")
                        (needsKey, shown, lastPicture) = (false, true, number)
                    case .stale(let frame?):
                        let number = Int(frame.ptsNanos)
                        XCTAssertNotNil(made[number], "\(context)：不新鲜的那一帧没出过")
                        XCTAssertGreaterThan(number, lastPicture ?? 0, "\(context)：先后乱了")
                        (needsKey, shown, lastPicture) = (true, true, number)
                    case .stale(nil):
                        XCTAssertTrue(shown, "\(context)：屏上是空的，不该说不新鲜")
                        XCTAssertNotEqual(previous, .stale(nil), "\(context)：不新鲜连着说了两遍")
                        needsKey = true
                    case .cleared:
                        // 清屏可能连着来两次：两次之间排进去过画面、它还没取走就被后一次清屏扔了。再清一遍不碍事。
                        (needsKey, shown) = (true, false)
                    }
                    previous = event
                }
            }
            keepsUp.cancel()
            late.cancel()
        }
    }
}

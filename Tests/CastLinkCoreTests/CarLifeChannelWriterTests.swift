import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CarLifeSink

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// CarLife 单通道串行发送器：同一通道任一时刻只有一个 `send` 在途、严格按入队顺序上线、
/// 写失败立即上报（不再像旧实现 `try?` 那样静默吞掉）。起因见 `CarLifeChannelWriter` 的说明
/// （与亿连那一头同类：两个并发写同一通道会让增量帧乱序 → 车机花屏）。
final class CarLifeChannelWriterTests: XCTestCase {
    /// 发送会「停在手里」的传输：记录每次发送的开始顺序与同时在途的 send 数。
    private final class HeldTransport: Transport, @unchecked Sendable {
        let incoming: AsyncStream<Data>
        private let lock = NSLock()
        private var holding: Bool
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var started: [Data] = []
        private var inFlight = 0
        private var peak = 0
        private var broken = false
        private let failing: Bool

        init(holding: Bool = false, failing: Bool = false) {
            self.holding = holding
            self.failing = failing
            self.incoming = AsyncStream { _ in }
        }

        var startedSends: [Data] { lock.withLock { started } }
        var peakConcurrentSends: Int { lock.withLock { peak } }
        /// 停在手里的 `send` 有几个。
        var parked: Int { lock.withLock { waiters.count } }
        /// 从现在起发送停在手里。
        func hold() { lock.withLock { holding = true } }

        /// 连接没了：停着的那一下、之后的每一下都报错。
        func breakNow() {
            lock.withLock { broken = true }
            release()
        }

        func release() {
            let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                holding = false
                defer { waiters = [] }
                return waiters
            }
            parked.forEach { $0.resume() }
        }

        func send(_ data: Data) async throws {
            if failing { throw TransportError.closed }
            lock.withLock {
                started.append(data)
                inFlight += 1
                peak = max(peak, inFlight)
            }
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if !holding { return true }
                    waiters.append(waiter)
                    return false
                }
                if resumeNow { waiter.resume() }
            }
            let lost = lock.withLock { () -> Bool in
                inFlight -= 1
                return broken
            }
            if lost { throw TransportError.closed }
        }

        func close() async { release() }
    }

    private final class FailureFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var onFailure: @Sendable () -> Void { { self.lock.withLock { self.n += 1 } } }
        var count: Int { lock.withLock { n } }
    }

    private func frame(_ index: Int) -> Data { Data([0xC0, UInt8(index)]) }

    /// 前一条没发完时，后入队的不得并发发出；放行后严格按入队顺序上线。
    func testSerializesAndPreservesOrder() async throws {
        let transport = HeldTransport(holding: true)
        let flag = FailureFlag()
        let writer = CarLifeChannelWriter(transport: transport, onFailure: flag.onFailure)

        // 第 0 条开始发并停在传输手里。
        let head = frame(0)
        let first = Task { await writer.enqueue(head) }
        let parked = await eventually { transport.startedSends.count == 1 }
        XCTAssertTrue(parked, "第 0 条应开始发送并卡住")

        // 它还没发完，另外 5 条在一个并发任务里依次入队（与停住的第 0 条并发，但彼此按序）。
        let followers = (1...5).map { frame($0) }
        let rest = Task {
            for data in followers { await writer.enqueue(data) }
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(transport.peakConcurrentSends, 1, "同一通道不得有两个 send 同时在途")
        XCTAssertEqual(transport.startedSends.map { Int($0.last!) }, [0])

        transport.release()
        await first.value
        await rest.value
        let done = await eventually { transport.startedSends.count == 6 }
        XCTAssertTrue(done)
        XCTAssertEqual(
            transport.startedSends.map { Int($0.last!) }, [0, 1, 2, 3, 4, 5], "严格按入队顺序")
        XCTAssertEqual(transport.peakConcurrentSends, 1)
        XCTAssertEqual(flag.count, 0, "正常路径不应上报失败")
    }

    /// 写失败立即上报，且此后不再尝试（不把帧默默丢给死链路）。
    func testWriteFailureReportsAndStops() async throws {
        let transport = HeldTransport(failing: true)
        let flag = FailureFlag()
        let writer = CarLifeChannelWriter(transport: transport, onFailure: flag.onFailure)

        await writer.enqueue(frame(0))
        XCTAssertEqual(flag.count, 1, "写失败应上报一次")
        await writer.enqueue(frame(1))
        XCTAssertEqual(flag.count, 1, "broken 之后不再尝试、不再上报")
        XCTAssertEqual(transport.startedSends.count, 0, "失败的传输没有任何 send 真正上线")
    }

    // MARK: 画面的账：交来的、写成的、没写成的、在途的

    private typealias Pictures = CarLifeChannelWriter.Pictures

    /// 都写成了：交来几帧、写成几帧；心跳这样不是画面的不算。
    func testPicturesThatWereWrittenAreCountedAndOtherMessagesAreNot() async throws {
        let transport = HeldTransport()
        let writer = CarLifeChannelWriter(transport: transport, onFailure: FailureFlag().onFailure)
        for index in 0..<3 { await writer.enqueue(frame(index), picture: true) }
        await writer.enqueue(frame(9))
        let pictures = await writer.pictures
        XCTAssertEqual(pictures, Pictures(handed: 3, written: 3, notWritten: 0))
        XCTAssertEqual(pictures.inFlight, 0)
        XCTAssertEqual(transport.startedSends.count, 4, "那一条不是画面的也发了，只是不算画面")
    }

    /// 头一下就写失败：交来的算上，写成的是 0；通道坏了之后才交来的也算没写成。
    func testPicturesOnAChannelThatFailsAtOnceAreNotCountedAsWritten() async throws {
        let transport = HeldTransport(failing: true)
        let writer = CarLifeChannelWriter(transport: transport, onFailure: FailureFlag().onFailure)
        await writer.enqueue(frame(0), picture: true)
        await writer.enqueue(frame(1), picture: true)
        await writer.enqueue(frame(2))
        let pictures = await writer.pictures
        XCTAssertEqual(pictures, Pictures(handed: 2, written: 0, notWritten: 2), "失败不加成功")
    }

    /// 正写着一帧、后面还排着两帧的时候：在途的是三帧，写成的还是 0。连接这时没了：正写着的那一帧和排着的
    /// 都算没写成。
    func testPicturesInFlightWhenTheChannelBreaksAreNotWritten() async throws {
        let transport = HeldTransport()
        let flag = FailureFlag()
        let reported = Reported()
        let writer = CarLifeChannelWriter(
            transport: transport, onFailure: flag.onFailure, onPicture: reported.note)
        await writer.enqueue(frame(0), picture: true)
        transport.hold()
        let head = frame(1)
        let stuck = Task { await writer.enqueue(head, picture: true) }
        let parked = await eventually { transport.parked == 1 }
        XCTAssertTrue(parked, "第二帧卡在发送里")
        await writer.enqueue(frame(2), picture: true)
        await writer.enqueue(frame(3))
        await writer.enqueue(frame(4), picture: true)
        let during = await writer.pictures
        XCTAssertEqual(during, Pictures(handed: 4, written: 1, notWritten: 0))
        XCTAssertEqual(during.inFlight, 3, "正写着的一帧，排着的两帧")

        transport.breakNow()
        await stuck.value
        let after = await writer.pictures
        XCTAssertEqual(after, Pictures(handed: 4, written: 1, notWritten: 3), "在途的都没写成")
        XCTAssertEqual(after.inFlight, 0)
        XCTAssertEqual(flag.count, 1)
        XCTAssertEqual([reported.written, reported.notWritten], [1, 3], "报给会话的和这里的账一样")
        XCTAssertEqual(transport.startedSends.count, 2, "排着的没有再发")
    }

    /// 卡着的那一帧后来写成了：算写成，排着的接着写。
    func testAPictureStuckInTheWriteCountsOnceItIsWritten() async throws {
        let transport = HeldTransport()
        let writer = CarLifeChannelWriter(transport: transport, onFailure: FailureFlag().onFailure)
        transport.hold()
        let head = frame(0)
        let stuck = Task { await writer.enqueue(head, picture: true) }
        let parked = await eventually { transport.parked == 1 }
        XCTAssertTrue(parked)
        await writer.enqueue(frame(1), picture: true)
        let during = await writer.pictures
        XCTAssertEqual(during, Pictures(handed: 2, written: 0, notWritten: 0))
        transport.release()
        await stuck.value
        let after = await writer.pictures
        XCTAssertEqual(after, Pictures(handed: 2, written: 2, notWritten: 0))
    }

    /// 照种子随便排：先顺顺当当写几条，然后发送卡住、又排进来几条，最后要么放行、要么连接没了，没了之后还
    /// 交来几条。画面和别的消息混着。不管怎么排，账都对得上：交来的 = 写成的 + 没写成的；写成的就是连接没了
    /// 之前发送返回了的那几帧；连接没了之后一条都不再发；报给会话的和账一样；发出去的先后就是交来的先后。
    func testWhateverTheOrderThePictureLedgerAddsUp() async throws {
        for seed in (1...120).map({ seedBase &+ UInt64($0) }) {
            var state = seed
            func below(_ bound: Int) -> Int {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return Int((z ^ (z >> 31)) % UInt64(bound))
            }
            let transport = HeldTransport()
            let flag = FailureFlag()
            let reported = Reported()
            let writer = CarLifeChannelWriter(
                transport: transport, onFailure: flag.onFailure, onPicture: reported.note)
            var serial = 0
            var sentInOrder: [Int] = []
            var expected = Pictures()
            func next() -> (data: Data, picture: Bool) {
                serial += 1
                return (Data([UInt8(serial >> 8), UInt8(serial & 0xFF)]), below(3) != 0)
            }

            // 顺顺当当写几条。
            for _ in 0..<below(5) {
                let item = next()
                await writer.enqueue(item.data, picture: item.picture)
                sentInOrder.append(serial)
                if item.picture {
                    expected.handed += 1
                    expected.written += 1
                }
            }
            // 发送卡住：一条卡在发送里，后面又排进来几条。
            transport.hold()
            let head = next()
            let stuck = Task { await writer.enqueue(head.data, picture: head.picture) }
            let parked = await eventually { transport.parked == 1 }
            XCTAssertTrue(parked, "种子 \(seed)：一条卡在发送里")
            sentInOrder.append(serial)
            var waiting = [head]
            var waitingSerials = [serial]
            for _ in 0..<below(5) {
                let item = next()
                await writer.enqueue(item.data, picture: item.picture)
                waiting.append(item)
                waitingSerials.append(serial)
            }
            let waitingPictures = waiting.filter(\.picture).count
            expected.handed += waitingPictures
            let during = await writer.pictures
            XCTAssertEqual(during, expected, "种子 \(seed)：卡着的时候")
            XCTAssertEqual(during.inFlight, waitingPictures, "种子 \(seed)：在途的")

            let breaks = below(2) == 0
            if breaks {
                transport.breakNow()
                expected.notWritten += waitingPictures
            } else {
                transport.release()
                expected.written += waitingPictures
                sentInOrder.append(contentsOf: waitingSerials.dropFirst())
            }
            await stuck.value
            // 之后又交来几条：连接没了的都算没写成、一条都不发；没事的照写。
            for _ in 0..<below(4) {
                let item = next()
                await writer.enqueue(item.data, picture: item.picture)
                if item.picture { expected.handed += 1 }
                if breaks {
                    if item.picture { expected.notWritten += 1 }
                } else {
                    if item.picture { expected.written += 1 }
                    sentInOrder.append(serial)
                }
            }

            let after = await writer.pictures
            XCTAssertEqual(after, expected, "种子 \(seed)：收尾的账")
            XCTAssertEqual(after.inFlight, 0, "种子 \(seed)")
            XCTAssertEqual(
                [reported.written, reported.notWritten], [expected.written, expected.notWritten],
                "种子 \(seed)：报给会话的和账一样")
            XCTAssertEqual(flag.count, breaks ? 1 : 0, "种子 \(seed)：连接没了只报一次")
            XCTAssertEqual(
                transport.startedSends.map { Int($0[0]) << 8 | Int($0[1]) }, sentInOrder,
                "种子 \(seed)：发出去的先后就是交来的先后，连接没了之后不再发")
            XCTAssertEqual(transport.peakConcurrentSends, 1, "种子 \(seed)")
        }
    }

    private final class Reported: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = (written: 0, notWritten: 0)
        var note: @Sendable (Bool) -> Void {
            { written in
                self.lock.withLock {
                    if written { self.counts.written += 1 } else { self.counts.notWritten += 1 }
                }
            }
        }
        var written: Int { lock.withLock { counts.written } }
        var notWritten: Int { lock.withLock { counts.notWritten } }
    }

    private func eventually(
        timeoutSeconds: Double = 5, _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }
}

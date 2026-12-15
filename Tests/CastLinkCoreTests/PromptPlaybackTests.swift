import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 只用合成常量块。把收到停止、旧队列放空、异步释放焦点分成三步，不能把线上回包当作已经放完。
/// 模型来自 Ford 7.0.1 的播放器顺序；具体哪一次先执行是用例给的条件，不是实车观测。
final class PromptPlaybackTests: XCTestCase {
    private struct Format: Equatable {
        let rate: Int
        let channels: Int
        static let stereo = Format(rate: 48000, channels: 2)
        static let mono = Format(rate: 24000, channels: 1)
    }

    private enum Item: Equatable {
        case start(Format), pcm(Int, UInt8), stop
    }

    private final class Wire: Transport, @unchecked Sendable {
        let incoming = AsyncStream<Data> { _ in }
        private let lock = NSLock()
        private var recorded = [Item]()
        var items: [Item] { lock.withLock { recorded } }

        func send(_ data: Data) async throws {
            var buffer = data
            let packet = try XCTUnwrap(EasyConnFraming.next(&buffer, business: true))
            let item: Item
            switch packet.command {
            case 0x20090, 0x200D0:
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: packet.body) as? [String: Int])
                XCTAssertEqual(fields["type"], 1)
                if packet.command == 0x20090 {
                    XCTAssertEqual(fields["format"], 3)
                    item = .start(
                        Format(
                            rate: try XCTUnwrap(fields["sampleRate"]),
                            channels: try XCTUnwrap(fields["channel"])))
                } else {
                    item = .stop
                }
            case 0x6000_0000:
                item = .pcm(packet.body.count, try XCTUnwrap(packet.body.first))
            default:
                return XCTFail("没有请求主音源，不该出现别的命令")
            }
            lock.withLock { recorded.append(item) }
        }

        func close() async {}
    }

    private struct Player {
        private var current: Format?
        private var queue: [(declared: Format, bytes: Int, mark: UInt8)] = []
        private var stopping = false
        private var focused = false
        private(set) var releaseDue = false
        private(set) var played = [UInt8]()
        private(set) var unowned = [UInt8]()
        private(set) var misread = 0
        private(set) var realMillis = 0

        mutating func receive(_ items: ArraySlice<Item>) throws {
            for item in items {
                switch item {
                case .start(let format):
                    current = format
                    stopping = false
                    if !focused { focused = true }
                case .pcm(let bytes, let mark):
                    queue.append((try XCTUnwrap(current), bytes, mark))
                case .stop:
                    stopping = true
                    if queue.isEmpty { releaseDue = true }
                }
            }
        }

        mutating func drain(leaving count: Int = 0) throws {
            while queue.count > count {
                let block = queue.removeFirst()
                let track = try XCTUnwrap(current)
                if track != block.declared { misread += 1 }
                guard block.mark != 0 else { continue }
                guard focused else { unowned.append(block.mark); continue }
                played.append(block.mark)
                realMillis += block.bytes * 1000 / (track.rate * track.channels * 2)
            }
            if stopping, queue.isEmpty { releaseDue = true }
        }

        mutating func deliverRelease() {
            guard releaseDue else { return }
            releaseDue = false
            focused = false
        }
    }

    private struct Rig {
        let wire = Wire()
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let sender: AudioSender

        init(padded: Bool = false) async {
            let clock = self.clock
            sender = AudioSender(
                notes: notes, cushion: padded ? .standard : nil, now: { clock.now().nanos }, clock: clock)
            await sender.attach(wire)
        }

        func send(_ n: Int, _ format: Format, mark: UInt8) async {
            let firstTimer = clock.scheduledCount
            let frame = AudioFrame(
                encoding: .pcm, payload: Data(repeating: mark, count: format.rate / 50 * format.channels * 2),
                ptsNanos: 0, sampleRate: format.rate, channels: format.channels, lane: .alternate)
            for _ in 0..<n { await sender.enqueue(frame) }
            let written = await clock.newTimer(since: firstTimer + n - 1, lasting: .seconds(1))
            XCTAssertTrue(written, "最后一块写完并重新挂上停止计时")
        }

        func advance(_ millis: Int64) async throws {
            if millis >= 1000 {
                clock.advance(by: .seconds(1))
                try await waitUntil("发送器已发送旧句停止") { notes.notes(about: "easyconn.audio.ended").count == 1 }
                clock.advance(by: .milliseconds(millis - 1000))
            } else {
                clock.advance(by: .milliseconds(millis))
            }
        }
    }

    func testTheSameStopAndStartCanPlayOrLoseTheSecondSentenceDependingOnDelayedFocusRelease() async throws {
        for gap: Int64 in [999, 1001, 1600] {
            let rig = await Rig()
            await rig.send(1, .stereo, mark: 1)
            try await rig.advance(gap)
            let boundary = rig.wire.items.count
            await rig.send(1, .stereo, mark: 2)
            let items = rig.wire.items
            XCTAssertEqual(items.filter { $0 == .stop }.count, gap < 1000 ? 0 : 1)
            for releaseFirst in [true, false] {
                var car = Player()
                try car.receive(items[..<boundary])
                try car.drain()
                XCTAssertEqual(car.releaseDue, gap >= 1000)
                if releaseFirst { car.deliverRelease() }
                try car.receive(items[boundary...])
                if !releaseFirst { car.deliverRelease() }
                try car.drain()
                let lost = gap >= 1000 && !releaseFirst
                XCTAssertEqual(car.played, lost ? [1] : [1, 2])
                XCTAssertEqual(car.unowned, lost ? [2] : [])
            }
            await rig.sender.close()
        }
    }

    func testTheLivePromptTrackKeepsTheRightDurationWithAnEmptyOrBackloggedPlayer() async throws {
        for left in [0, 1, 5] {
            let rig = await Rig()
            await rig.send(5, .stereo, mark: 1)
            let boundary = rig.wire.items.count
            try await rig.advance(200)
            await rig.send(5, .mono, mark: 2)
            var car = Player()
            let items = rig.wire.items
            try car.receive(items[..<boundary])
            try car.drain(leaving: left)
            try car.receive(items[boundary...])
            try car.drain()
            XCTAssertEqual(car.misread, 0)
            XCTAssertEqual(car.realMillis, 200)
            XCTAssertEqual(car.played, [1, 1, 1, 1, 1, 2, 2, 2, 2, 2])
            await rig.sender.close()
        }
    }

    func testAStopDoesNotMakeItSafeToChangeFormatWhileSentPromptAudioStillCoversTheNextStart() async throws {
        // 实际发了 80 ms 起步静音，再连续发 47/50 块各 20 ms。即便从首包起实时播放，1 s 时仍有 1/4 块。
        for (blocks, gap, left): (Int, Int64, Int) in [(47, 1001, 1), (50, 1001, 4), (50, 1600, 0)] {
            let rig = await Rig(padded: true)
            await rig.send(blocks, .stereo, mark: 1)
            try await rig.advance(gap)
            let boundary = rig.wire.items.count
            XCTAssertEqual(rig.wire.items.last, .stop, "正常到点发停止，不延长占用焦点")
            await rig.send(1, .mono, mark: 2)
            let items = rig.wire.items
            var car = Player()
            try car.receive(items[..<boundary])
            try car.drain(leaving: left)
            car.deliverRelease()
            try car.receive(items[boundary...])
            try car.drain()
            XCTAssertEqual(items[boundary], .start(left == 0 ? .mono : .stereo))
            XCTAssertEqual(car.misread, 0, "还有 \(left) 个旧块，不能照新格式读")
            XCTAssertEqual(car.realMillis, (blocks + 1) * 20)
            XCTAssertEqual(car.played.last, 2)
            await rig.sender.close()
        }
    }

    func testEstimatedRemainderWithoutPaddingDoesNotOutliveAPauseOrConnectionChange() async throws {
        enum Next: CaseIterable { case immediate, drained, afterPause, newConnection }
        for next in Next.allCases {
            let rig = await Rig()
            await rig.send(30, .stereo, mark: 1)
            await rig.send(30, .stereo, mark: 1)
            try await rig.advance(next == .drained ? 1200 : 1001)
            if next == .afterPause {
                await rig.sender.pause()
                await rig.sender.resume()
            } else if next == .newConnection {
                await rig.sender.attach(rig.wire)
            }
            let boundary = rig.wire.items.count
            await rig.send(1, .mono, mark: 2)
            let format: Format = next == .immediate ? .stereo : .mono
            XCTAssertEqual(
                Array(rig.wire.items.dropFirst(boundary)),
                [
                    .start(format), .pcm(format.rate / 50 * format.channels * 2, 2),
                ], "\(next)：没开垫音，不能凭空多写一段")
            await rig.sender.close()
        }
    }

    func testEndTimerAndPlayoutEstimateUseTheSameClockWhenOnlyAClockIsInjected() async throws {
        let wire = Wire()
        let clock = VirtualClock()
        let sender = AudioSender(clock: clock)
        await sender.attach(wire)
        await sender.enqueue(
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: 1, count: 3840),
                ptsNanos: 0, sampleRate: 48000, channels: 2, lane: .alternate))
        let watching = await clock.newTimer(since: 0, lasting: .seconds(1))
        XCTAssertTrue(watching)
        clock.advance(by: .seconds(1))
        try await waitUntil("20 ms 早已放完，停止正常发出") { wire.items.last == .stop }
        await sender.enqueue(
            AudioFrame(
                encoding: .pcm, payload: Data(repeating: 2, count: 960),
                ptsNanos: 0, sampleRate: 24000, channels: 1, lane: .alternate))
        try await waitUntil("下一句重新开轨") { wire.items.count >= 5 }
        XCTAssertEqual(wire.items.suffix(2), [.start(.mono), .pcm(960, 2)])
        await sender.close()
    }
}

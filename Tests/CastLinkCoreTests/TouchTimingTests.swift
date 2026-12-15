import BinaryPlist
import CarPlayReceiverControl
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback
@testable import CastLinkCore
@testable import EasyConnSink

/// 真亿连控制口、回注队列、事件通道和视频口，共用虚拟钟。分别挡住上一次回注、事件发送，
/// 独立推进两段时间。只验手机侧边界，不把写完说成系统处理、下一幅说成操作结果。
final class TouchTimingTests: XCTestCase {
    private final class GatedInput: ProjectionSource, @unchecked Sendable {
        let id = SourceID("touch.gate")
        let capabilities: SourceCapabilities
        let box = EventBox()
        let entered = OneShotSignal()
        let resume = OneShotSignal()
        private let lock = NSLock()
        private var delivered = 0
        var accepted: Int { lock.withLock { delivered } }

        init(stamped: Bool) {
            capabilities = SourceCapabilities(
                codecs: [.h264], maxWidth: 1904, maxHeight: 672, maxFPS: 60,
                providesAudio: false, videoStampedOnArrival: stamped)
        }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { $0.finish() }
        }

        func inject(_ event: InputEvent) async {
            if case .keyframeRequest = event {
                entered.fire()
                _ = await resume.wait()
            } else if case .touch(let touch) = event {
                await box.sendTouch(touch, uuid: CarPlayHID.touchUUID, width: 1904, height: 672)
                lock.withLock { delivered += 1 }
            }
        }

        func stop() async { resume.fire(); await box.close() }
    }

    private struct Rig: Sendable {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let session: EasyConnReverseSession
        let ctrl: any Transport
        let video: any Transport
        let source: GatedInput
        let link: EventLink
        let injector: InputInjector

        init(stall: Bool = false, stamped: Bool = true) async throws {
            let fabric = InMemoryFabric()
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let (ports, ready) = AsyncStream<(any Transport, any Transport)>.makeStream()
            fabric.serve(TransportEndpoint("car:10930")) { invite in
                Task {
                    defer { ready.finish() }
                    guard let car = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                    ready.yield((car.ctrl, car.media))
                    let config = EasyConnCapture.encode(.init(width: 1908, height: 672))
                    try? await car.ctrl.send(EasyConnFraming.control(0x10, config))
                }
            }
            let sink = EasyConnReverseSink(prefetch: 1, pullHoldNanos: 0, inviteCooldown: nil)
            let peer = DiscoveredPeer(id: "car:10930", name: "车机", sinkID: sink.id)
            let made = try await withTimeout("车机握手", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            session = try XCTUnwrap(made as? EasyConnReverseSession)
            var iterator = ports.makeAsyncIterator()
            let channels = await iterator.next()
            (ctrl, video) = try XCTUnwrap(channels)
            source = GatedInput(stamped: stamped)
            link = EventLink(stallsAfterOpening: stall)
            injector = InputInjector(source)
            injector.pictureIs((1904, 672))
            await source.box.setClock(clock)
            await source.box.attach(transport: link, cipher: EventBoxWire.cipher)
            try await waitUntil("事件通道开场写出") { [link] in link.sent.count == 1 }
        }

        func send(_ type: UInt32, x: UInt32, beforeEnqueue: Int64 = 0, timestamp: Bool = true) async throws {
            var body = Data()
            for value: UInt32 in [type, x, 214, 0, 0] { body += EasyConnFraming.le(value, 2) }
            if timestamp { body += Data(repeating: 0xFF, count: 8) }  // 车机钟和手机钟无从相减。
            try await ctrl.send(EasyConnFraming.control(0x20, body))
            let event = try await withTimeout("手机收到触控", seconds: 10) {
                var iterator = session.inputEvents.makeAsyncIterator()
                return await iterator.next()
            }
            if beforeEnqueue > 0 { clock.advance(by: .milliseconds(beforeEnqueue)) }
            injector.send(try XCTUnwrap(event))
        }

        func blockInput() async throws {
            injector.send(.keyframeRequest)
            try await waitUntil("回注被上一条挡住") { source.entered.isFired }
        }

        func delivered(_ count: Int) async throws {
            try await waitUntil("事件通道已收到第 \(count) 份") { source.accepted == count }
        }

        func written(_ count: Int) async throws {
            try await waitUntil("事件通道已写完") {
                guard link.sent.count == 1 + count else { return false }
                return await source.box.touchWritesAreSettled
            }
        }

        func picture(pts: Int64) async throws {
            let key = SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672)
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: key, ptsNanos: pts, keyframe: true)))
            try await waitUntil("视频口已写出首幅") {
                guard await session.framesAheadOfTheCarsPulls == 1 else { return false }
                return await session.videoWritesAreSettled
            }
        }

        func pull() async throws {
            let before = session.pullStats?.pulls ?? 0
            try await video.send(EasyConnFraming.control(0x72))
            try await waitUntil("车机的下一次取帧到达") { session.pullStats?.pulls == before + 1 }
        }

        func finish() async {
            injector.finish()
            await source.stop()
            await session.teardown()
        }
    }

    func testTheTwoWaitsAreMeasuredSeparatelyFromReceiptToSuccessfulHIDWrite() async throws {
        for (queue, writer): (Int64, Int64) in [(40, 0), (0, 73), (40, 17)] {
            let rig = try await Rig(stall: true)
            try await rig.blockInput()
            let before = min(7, queue)
            try await rig.send(2, x: 1573, beforeEnqueue: before, timestamp: writer != 0)
            rig.clock.advance(by: .milliseconds(queue - before))
            rig.source.resume.fire()
            try await rig.delivered(1)
            try await waitUntil("HID 卡在写任务手中") { await rig.source.box.pendingCount == 0 }
            rig.clock.advance(by: .milliseconds(writer))
            rig.link.release()
            try await rig.written(1)
            await rig.finish()
            let samples = rig.notes.notes(about: "easyconn.touch.timing")
            XCTAssertEqual(samples.count, 1)
            guard let note = samples.first else { continue }
            XCTAssertEqual(note["samples"], "1")
            for suffix in ["P50Ms", "P95Ms", "MaxMs"] {
                XCTAssertEqual(note["input" + suffix], "\(queue)")
                XCTAssertEqual(note["hid" + suffix], "\(writer)")
                XCTAssertEqual(note["sample" + suffix], "\(queue + writer)")
                XCTAssertEqual(note["oldest" + suffix], "\(queue + writer)")
            }
            XCTAssertFalse(note.fields.contains { $0.value == "1573" || $0.value == "214" })
            XCTAssertTrue(note.fields.allSatisfy { Int($0.value) != nil }, "只有聚合数字")
        }
    }

    func testReplacingMovesKeepsBothTheFirstWaitAndTheFinalSampleTime() async throws {
        let rig = try await Rig()
        try await rig.send(2, x: 100)
        try await rig.written(1)
        rig.link.stall()
        await rig.source.box.setNightMode(true)
        try await waitUntil("非触控命令占住事件口") { await rig.source.box.pendingCount == 0 }
        try await rig.blockInput()
        for x: UInt32 in [150, 200, 250] {
            rig.clock.advance(by: .milliseconds(10))
            try await rig.send(3, x: x)
        }
        rig.source.resume.fire()
        try await rig.delivered(2)
        for i in 1...2 {
            rig.clock.advance(by: .milliseconds(10))
            try await rig.send(3, x: UInt32(250 + 50 * i))
            try await rig.delivered(2 + i)
        }
        rig.clock.advance(by: .milliseconds(15))
        rig.link.release()
        try await rig.written(3)  // 按下、昼夜、最后一份移动。
        await rig.finish()
        let note = try XCTUnwrap(rig.notes.notes(about: "easyconn.touch.timing").first)
        XCTAssertEqual(note["samples"], "2")
        XCTAssertEqual(note["inputMerged"], "2")
        XCTAssertEqual(note["hidMerged"], "2")
        XCTAssertEqual(note["oldestMaxMs"], "55", "第一下移动 t=10，写完 t=65")
        XCTAssertEqual(note["sampleMaxMs"], "15", "最后一下移动 t=50")
        XCTAssertEqual(note["sampleP50Ms"], "0")
        XCTAssertEqual(note["sampleP95Ms"], "15")
    }

    func testPictureTimingsOnlyUseFollowingLocallyStampedPicturesAndTheNextPull() async throws {
        for stamped in [false, true] {
            let rig = try await Rig(stamped: stamped)
            rig.clock.advance(by: .milliseconds(20))
            try await rig.send(2, x: 300)
            try await rig.written(1)
            let hid = rig.clock.now().nanos
            try await rig.picture(pts: hid - 1)
            try await rig.pull()  // 写完才到队列里的旧画面。
            rig.clock.advance(by: .milliseconds(23))
            try await rig.picture(pts: hid + 19_000_000)
            rig.clock.advance(by: .milliseconds(13))
            try await rig.pull()
            await rig.finish()
            let notes = rig.notes.notes(about: "easyconn.touch.follow")
            if !stamped {
                XCTAssertTrue(notes.isEmpty, "源自己的 PTS 不是手机单调时间")
                continue
            }
            let note = try XCTUnwrap(notes.first)
            XCTAssertEqual(note["pictures"], "1")
            XCTAssertEqual(note["writes"], "1")
            XCTAssertEqual(note["pulls"], "1")
            XCTAssertEqual(note["nextPictureMaxMs"], "19")
            XCTAssertEqual(note["pictureWriteMaxMs"], "4")
            XCTAssertEqual(note["nextPullMaxMs"], "13")
        }
    }

    func testFailedOrReplacedHIDWritesAndSyntheticAllUpAreNotLatencySamples() async throws {
        let rig = try await Rig(stall: true)
        try await rig.send(2, x: 600)
        try await rig.delivered(1)
        try await waitUntil("旧触控写在途") { await rig.source.box.pendingCount == 0 }
        let replacement = EventLink()
        await rig.source.box.attach(transport: replacement, cipher: EventBoxWire.cipher)
        try await waitUntil("新口写成了开场和补放手") { replacement.sent.count == 2 }
        await rig.finish()
        XCTAssertTrue(rig.notes.notes(about: "easyconn.touch.timing").isEmpty)
        XCTAssertTrue(rig.notes.notes(about: "easyconn.touch.follow").isEmpty)
    }

    func testASuccessfulReportBeforeChangingChannelsDoesNotTimeTheNewCallsPicture() async throws {
        let rig = try await Rig()
        try await rig.send(2, x: 300)
        try await rig.written(1)
        await rig.source.box.attach(transport: EventLink(), cipher: EventBoxWire.cipher)
        rig.clock.advance(by: .milliseconds(31))
        try await rig.picture(pts: rig.clock.now().nanos)
        try await rig.pull()
        await rig.finish()
        XCTAssertEqual(rig.notes.notes(about: "easyconn.touch.timing").first?["samples"], "1")
        XCTAssertTrue(rig.notes.notes(about: "easyconn.touch.follow").isEmpty)
    }

    func testTheCurrentSessionDoesNotBorrowAnOldSamplesAgeAndFinishesOnce() throws {
        let clock = VirtualClock()
        let previous = TouchTiming(clock: clock)
        let current = TouchTiming(clock: clock)
        let notes = RecordingNotes()
        var old = previous.received()
        old.leavingInputQueue(localVideoTime: true)
        previous.interrupt()
        clock.advance(by: .seconds(2))
        old.written(at: clock.now())
        previous.finish(to: notes, topic: "test")
        var sample = current.received()
        sample.replaces(old, in: .input)
        sample.leavingInputQueue(localVideoTime: true)
        clock.advance(by: .milliseconds(5))
        sample.written(at: clock.now())
        let pending = try XCTUnwrap(current.picture(arrivedAt: clock.now().nanos))
        current.interrupt()
        current.wrote(pending, at: clock.now().nanos)
        current.pulled(at: clock.now().nanos)
        current.finish(to: notes, topic: "test")
        sample.written(at: clock.now())
        current.finish(to: notes, topic: "test")
        let timing = notes.notes(about: "test.timing")
        XCTAssertEqual(timing.count, 1)
        XCTAssertEqual(timing.first?["oldestMaxMs"], "5")
        XCTAssertEqual(timing.first?["inputMerged"], "0")
        XCTAssertEqual(notes.notes(about: "test.follow").first?["writes"], "0")
        XCTAssertEqual(notes.notes(about: "test.follow").first?["pulls"], "0")
    }
}

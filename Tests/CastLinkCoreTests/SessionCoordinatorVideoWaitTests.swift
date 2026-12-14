import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore
@testable import Simulation

// MARK: 测试替身

/// 用例一帧一帧喂的内容源；每一帧的时间戳是交出来那一刻的钟点。
private final class StampingSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("manual.stamping")
    let capabilities: SourceCapabilities
    private let clock: VirtualClock
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?
    private var emitted = 0

    init(clock: VirtualClock, declaresTheStamp: Bool) {
        self.clock = clock
        capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false,
            videoStampedOnArrival: declaresTheStamp)
    }

    var isStarted: Bool { lock.withLock { continuation != nil } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { made in lock.withLock { continuation = made } }
    }

    /// 交出一帧，`bytes` 字节。
    func emit(bytes: Int) {
        let (index, continuation) = lock.withLock { () -> (Int, AsyncStream<MediaFrame>.Continuation?) in
            emitted += 1
            return (emitted - 1, self.continuation)
        }
        let frame = VideoFrame(
            codec: .h264, annexB: Data(repeating: 0x41, count: bytes), ptsNanos: clock.now().nanos,
            keyframe: index == 0)
        continuation?.yield(.video(frame))
    }

    func finish() { lock.withLock { continuation }?.finish() }
    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// `send` 可以让用例卡住、放开的会话。
private final class HeldSession: SinkSession, @unchecked Sendable {
    let negotiated = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)
    let inputEvents = AsyncStream<InputEvent> { _ in }
    private let lock = NSLock()
    private var sent = 0
    private var limit = Int.max
    private var gate: OneShotSignal?
    private var stuck = 0
    private let closedSignal = OneShotSignal()

    struct Refused: Error {}

    var sentCount: Int { lock.withLock { sent } }
    var stuckSends: Int { lock.withLock { stuck } }

    /// 从下一次 `send` 起卡住。
    func hold() { lock.withLock { gate = OneShotSignal() } }
    /// 一共送成 `count` 帧之后，再送的报错（这条会话到此为止）。
    func failOnceSent(_ count: Int) { lock.withLock { limit = count } }
    /// 放开：卡着的这一次返回，之后的不卡。
    func release() {
        let held = lock.withLock { () -> OneShotSignal? in
            defer { gate = nil }
            return gate
        }
        held?.fire()
    }

    func closed() async { _ = await closedSignal.wait() }

    func send(_ frame: MediaFrame) async throws {
        if let gate = lock.withLock({ gate }) {
            lock.withLock { stuck += 1 }
            _ = await gate.wait()
            lock.withLock { stuck -= 1 }
        }
        try lock.withLock {
            if sent >= limit { throw Refused() }
            sent += 1
        }
    }

    func teardown() async { release() }
}

private final class HeldSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("scripted.held")
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1280, maxHeight: 720, maxFPS: 60, wantsAudio: false, sendsInput: false)
    static let peer = DiscoveredPeer(id: "car:10930", name: "车机", sinkID: SinkID("scripted.held"))

    private let lock = NSLock()
    private var made: [HeldSession] = []
    var sessions: [HeldSession] { lock.withLock { made } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { continuation in
            continuation.yield(Self.peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = HeldSession()
        lock.withLock { made.append(session) }
        return session
    }
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var streamings = 0
    private var interruptions = 0
    private var done = false

    func note(_ event: SessionEvent) {
        lock.withLock {
            switch event {
            case .streaming: streamings += 1
            case .interrupted: interruptions += 1
            default: break
            }
        }
    }

    func finished() { lock.withLock { done = true } }

    var streaming: Int { lock.withLock { streamings } }
    var interrupted: Int { lock.withLock { interruptions } }
    var isFinished: Bool { lock.withLock { done } }
}

// MARK: 用例

/// 接收端的 `send` 卡着的时候，内容源交出来的帧在编排器前面排着（那一段没有上限）；放开之后排着的照发。
/// 编排器这一层只量：取出来要交给接收端的那一刻，这一帧等了多久（`VideoWaitWatch`），等过的那一段记一笔
/// `session.video.waited`。只对声明了「时间戳就是到手那一刻」的内容源量。
final class SessionCoordinatorVideoWaitTests: XCTestCase {
    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let sink = HeldSink()
        let progress = Progress()
        let source: StampingSource
        private var task: Task<Void, Never>?

        init(declaresTheStamp: Bool = true) {
            source = StampingSource(clock: clock, declaresTheStamp: declaresTheStamp)
        }

        deinit { task?.cancel() }

        var waited: [[String]] {
            notes.notes(about: "session.video.waited").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }
            }
        }

        /// 开投，等第一条会话出画面、头一帧（关键帧）送到。
        func start() async throws -> HeldSession {
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                notes: notes)
            let (source, sink, progress) = (self.source, self.sink, self.progress)
            task = Task {
                try? await SessionCoordinator().run(
                    source: source, sink: sink, peer: HeldSink.peer, env: env, backoff: .milliseconds(200),
                    onEvent: { progress.note($0) })
                progress.finished()
            }
            try await waitUntil("源已启动") { source.isStarted }
            try await waitUntil("出画面") { sink.sessions.count == 1 && progress.streaming == 1 }
            let session = sink.sessions[0]
            source.emit(bytes: 5_000)
            try await waitUntil("头一帧送达") { session.sentCount == 1 }
            return session
        }

        /// 这一帧的 `send` 卡住；之后每隔半秒到一帧，共 `frames` 帧，都排在它后面。
        func stick(_ session: HeldSession, thenQueue frames: Int) async throws {
            session.hold()
            source.emit(bytes: 1_000)
            try await waitUntil("发送卡住了") { session.stuckSends == 1 }
            for _ in 0..<frames {
                clock.advance(by: .milliseconds(500))
                source.emit(bytes: 2_000)
            }
        }
    }

    /// 发送卡了两秒：这当中到了四帧（各隔半秒）。放开之后它们一口气交出去——等了 1.5 秒、1 秒、半秒的三帧是
    /// 等过的，刚到的那一帧不算，这一段到它为止：记一笔。
    func testFramesThatWaitedBehindAStuckSendAreNotedOnceTheSessionCatchesUp() async throws {
        let rig = Rig()
        let session = try await rig.start()
        try await rig.stick(session, thenQueue: 4)
        XCTAssertEqual(rig.waited, [], "卡着的当口还没有帧被取出来")

        session.release()
        try await waitUntil("排着的都送达") { session.sentCount == 6 }
        try await waitUntil("记了一笔") { rig.waited.count == 1 }
        XCTAssertEqual(rig.waited, [["spell=1", "maxMs=1500", "frames=3", "bytes=6000", "forMs=0"]])

        // 之后照常：到一帧送一帧，不再记。
        rig.clock.advance(by: .milliseconds(16))
        rig.source.emit(bytes: 2_000)
        try await waitUntil("下一帧送达") { session.sentCount == 7 }
        rig.source.finish()
        try await waitUntil("收场") { rig.progress.isFinished }
        XCTAssertEqual(rig.waited.count, 1, "记过的收场不再记")
    }

    /// 卡着的那一帧放开时就写不进去，会话断了：它自己是按时取出来的，排着的一帧都没交出去（两条会话之间的
    /// 帧不留给下一条）——没有帧是等过才交给接收端的，不记。
    func testFramesThatWereNeverHandedOverAreNotCounted() async throws {
        let rig = Rig()
        let session = try await rig.start()
        try await rig.stick(session, thenQueue: 3)

        session.failOnceSent(1)
        session.release()
        try await waitUntil("这条会话断了") { rig.progress.interrupted == 1 }
        XCTAssertEqual(rig.waited, [])
    }

    /// 等过的帧交出去了一帧，下一帧写不进去、会话断了：那一段还开着，收场时记，标上没缓过来。
    func testASpellStillOpenWhenTheSessionBreaksIsNotedAtItsEnd() async throws {
        let rig = Rig()
        let session = try await rig.start()
        try await rig.stick(session, thenQueue: 3)

        // 头一帧、卡着的那一帧、排着的头一帧（等了 1 秒）送成；排着的第二帧（等了半秒）取出来了、写不进去。
        session.failOnceSent(3)
        session.release()
        try await waitUntil("这条会话断了") { rig.progress.interrupted == 1 }
        XCTAssertEqual(
            rig.waited, [["spell=1", "maxMs=1000", "frames=2", "bytes=4000", "forMs=0", "open=1"]])
    }

    /// 没声明的内容源（时间戳是它自己的钟、从 0 数起的都有）：不量，一笔都不记。
    func testASourceThatDoesNotDeclareTheStampIsNotMeasured() async throws {
        let rig = Rig(declaresTheStamp: false)
        let session = try await rig.start()
        try await rig.stick(session, thenQueue: 4)
        session.release()
        try await waitUntil("排着的都送达") { session.sentCount == 6 }
        rig.clock.advance(by: .milliseconds(16))
        rig.source.emit(bytes: 2_000)
        try await waitUntil("下一帧送达") { session.sentCount == 7 }
        XCTAssertEqual(rig.waited, [])
    }

    /// 车载界面那一路的两种内容源都声明了；声明经「画面晚来」那一步带着走。
    func testTheCarInterfaceSourcesDeclareTheStamp() {
        let plain = SourceCapabilities(
            codecs: [.h264], maxWidth: 1, maxHeight: 1, maxFPS: 1, providesAudio: false)
        XCTAssertFalse(plain.videoStampedOnArrival)
        XCTAssertFalse(plain.whoseFirstPictureComesLater().videoStampedOnArrival)
        XCTAssertTrue(plain.stampingVideoOnArrival().videoStampedOnArrival)
        XCTAssertTrue(plain.stampingVideoOnArrival().whoseFirstPictureComesLater().videoStampedOnArrival)
        XCTAssertTrue(plain.whoseFirstPictureComesLater().stampingVideoOnArrival().firstPictureComesLater)
    }
}

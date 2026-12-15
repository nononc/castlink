import BinaryPlist
import CarPlayCrypto
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import XCTest

@testable import CarPlayLoopback
@testable import CarPlaySameDevice
@testable import EasyConnSink
@testable import Simulation

/// 在内存里从模拟手机交出的音频包一直核对到亿连业务口。合成的每块各有一个标记，不读取或录制实际声音。
extension CarPlayUDPAudioAndTimingTests {
    private enum PromptEnd { case immediate, expired, repaired, replaced, suspended, cancelled }

    /// 走生产的同机源与 MediaBoard，而非直接从解码器的 stream 取包。每块 20 ms；
    /// 1、3 之间缺一块，9 是另一条新流的第一块，用作旧转发任务已收尾的屏障。
    private func endPrompt(type: Int64, purpose: String, how: PromptEnd) async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let network = InMemoryDatagramNetwork()
        let notes = RecordingNotes()
        let phoneHost = network.host("192.168.43.1")
        let socket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            datagrams: network.host("192.168.43.2"), notes: notes)
        let car = VirtualEasyConnCar(pullCount: 1, microphonePackets: 0)
        car.start(env: env)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let phoneID = Data("prompt-end-test".utf8)
        let config = CarPlaySameDeviceConfig(
            advertisesAirPlayService: false,
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [phoneID: controller.publicKey])
        let source = CarPlaySameDeviceSource(
            identityStore: StaticImportedIdentityStore(), activator: NoopSameDeviceActivator(),
            config: config, localIPv4Fallback: "192.168.43.1")
        let sink = EasyConnReverseSink(pullHoldNanos: 0, inviteCooldown: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "虚拟车", sinkID: sink.id)
        let casting = Task {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 0)
        }
        defer { casting.cancel() }
        let ready = await waitUntil { !notes.notes(about: "carplay.same_device.started").isEmpty }
        XCTAssertTrue(ready)
        let phoneEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(),
            fabric: fabric.host("192.168.43.1"), datagrams: phoneHost)
        var opened = try await VirtualCarPlayPhone.open(
            env: phoneEnv, controlEndpoint: config.controlEndpoint,
            host: "carplay-receiver", controllerID: phoneID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 8, wantsAudio: false,
            answersCommands: true,
            onCommand: { _ in })
        func setup(_ id: UInt64) async throws -> DatagramEndpoint {
            let stream: BinaryPlist.Value = .dict([
                "type": .integer(type), "audioType": .string(purpose),
                "audioFormat": .integer(32768), "streamConnectionID": .uint64(id),
            ])
            let reply = try await opened.ask(
                "SETUP", "rtsp://carplay-receiver/1",
                body: .dict(["streams": .array([stream])]), what: "模拟提示音")
            guard case .dict(let root) = try BinaryPlist.parse(reply.body),
                case .array(let parts)? = root["streams"], case .dict(let fields)? = parts.first,
                case .integer(let port)? = fields["dataPort"], let port = UInt16(exactly: port)
            else { throw ProtocolError.malformed("未返回提示音端口") }
            return DatagramEndpoint(host: "192.168.43.2", port: port)
        }
        func emit(_ mark: UInt8, to peer: DatagramEndpoint, id: UInt64 = 45) async throws {
            let packet = try sealDownlinkAudio(
                secret: opened.secret, connectionID: id, seq: UInt16(mark),
                timestamp: UInt32(mark - 1) * 960, nonce: UInt64(mark),
                payload: Data(repeating: mark, count: 3840))
            try await socket.send(packet, to: peer)
        }
        @Sendable func heard() async -> [UInt8] {
            await car.recorder.frames.compactMap { frame in
                guard case .audio(let audio) = frame, audio.lane == .alternate,
                    let mark = audio.payload.first, mark != 0
                else { return nil }
                return mark
            }
        }
        let first = try await setup(45)
        try await emit(1, to: first)
        let arrived = await waitUntil { await heard() == [1] }
        XCTAssertTrue(arrived)
        clock.advance(by: .milliseconds(21))
        let before = clock.scheduledCount
        try await emit(3, to: first)
        let parked = await clock.newTimer(since: before, lasting: .milliseconds(5))
        XCTAssertTrue(parked)
        switch how {
        case .expired: clock.advance(by: .milliseconds(5))
        case .repaired:
            clock.advance(by: .milliseconds(1))
            try await emit(2, to: first)
        case .suspended:
            await source.setSinkSuspended(true)
            await source.setSinkSuspended(false)
        case .immediate, .replaced, .cancelled: break
        }
        if how == .expired || how == .repaired {
            let sent = await waitUntil { await heard().last == 3 }
            XCTAssertTrue(sent)
        }
        if how == .cancelled {
            casting.cancel()
        } else {
            if how != .replaced { try await opened.tearDown(host: "carplay-receiver", types: [type]) }
            let next = try await setup(46)
            clock.advance(by: .milliseconds(6))
            try await emit(9, to: next, id: 46)
            let newStream = await waitUntil { await heard().last == 9 }
            XCTAssertTrue(newStream)
            try await opened.tearDown(host: "carplay-receiver", types: [type])
        }
        casting.cancel()
        _ = try? await casting.value
        await source.stop()
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await socket.close()
        let marks = await heard()
        let expected: [UInt8] =
            switch how {
            case .immediate, .expired: [1, 3, 9]
            case .repaired: [1, 2, 3, 9]
            case .replaced, .suspended: [1, 9]
            case .cancelled: [1]
            }
        XCTAssertEqual(marks, expected, "\(type)/\(purpose) \(how)，要核对车机收到的内容，不只是解码计数")
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    func testNormalTeardownDrainsTheParkedPromptThroughTheSameDeviceSourceExactlyOnce() async throws {
        for (type, purpose): (Int64, String) in [(101, "default"), (100, "alert")] {
            try await endPrompt(type: type, purpose: purpose, how: .immediate)
        }
    }

    func testPromptTeardownAfterExpiryOrRepairDoesNotDuplicateTheLastPacket() async throws {
        for how: PromptEnd in [.expired, .repaired] {
            try await endPrompt(type: 101, purpose: "default", how: how)
        }
    }

    func testPromptReplacementSuspensionAndCancellationDiscardTheParkedPacket() async throws {
        for how: PromptEnd in [.replaced, .suspended, .cancelled] {
            try await endPrompt(type: 100, purpose: "alert", how: how)
        }
    }

    private final class PromptWire: Transport, @unchecked Sendable {
        let incoming = AsyncStream<Data> { _ in }
        private let lock = NSLock()
        private var blocks: [Data] = []
        var pcm: [Data] { lock.withLock { blocks } }

        func send(_ bytes: Data) async throws {
            var buffer = bytes
            let packet = try XCTUnwrap(EasyConnFraming.next(&buffer, business: true))
            if packet.command == 0x6000_0000 { lock.withLock { blocks.append(packet.body) } }
        }
        func close() async {}
    }

    private struct Capture {
        let frames: [AudioFrame]
        let notes: RecordingNotes
        let lastSample: UInt32?
        let pcm: [Data]
    }

    /// 发送顺序及到达的本机毫秒数。每包 20 ms，按每声道采样帧数推进 RTP 戳。
    private func capture(
        _ schedule: [(Int, Int64)], type: Int = 101, audio: String = "default", bits: UInt64 = 32768,
        mark: UInt8? = nil, start: UInt32 = 0, suspend: Set<Int> = [], empty: Set<Int> = [],
        forward: Bool = false
    ) async throws -> Capture {
        let network = InMemoryDatagramNetwork()
        let phone = try network.host("192.0.2.1").bind(port: 0, options: DatagramOptions())
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let fixture = Data(repeating: 31, count: 32)
        let format = try CarPlayAudioFormat(bits: bits)
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: network.host("192.0.2.2"), sharedSecret: fixture, peerHost: "192.0.2.1",
            streamType: type,
            audioType: audio, connectionID: 45, format: format, clock: clock, notes: notes)
        let stream = await receiver.start()
        let inbox = CarPlayTestStreamInbox(stream)
        defer { inbox.cancel() }
        let wire = PromptWire()
        let sender = AudioSender(notes: notes, cushion: .standard, now: { clock.now().nanos }, clock: clock)
        if forward { await sender.attach(wire) }
        let lane = CarPlayLoopbackSource.lane(forStreamType: Int64(type), audioType: audio)
        var delivered = [AudioFrame]()
        func consume() async throws {
            let count = await receiver.currentStats().decodedFrames
            while delivered.count < count {
                let decoded = try await inbox.next(description: "收下已解码的第 \(delivered.count + 1) 块")
                let frame = decoded.onLane(lane)
                delivered.append(frame)
                if forward {
                    let timer = clock.scheduledCount
                    await sender.enqueue(frame)
                    let sent = await clock.newTimer(since: timer, lasting: .seconds(1))
                    XCTAssertTrue(sent)
                }
            }
        }
        let destination = DatagramEndpoint(host: "192.0.2.2", port: receiver.dataPort)
        var elapsed: Int64 = 0
        var suspended = false
        for (index, value) in schedule.enumerated() {
            let (block, when) = value
            clock.advance(by: .milliseconds(when - elapsed))
            elapsed = when
            if suspended != suspend.contains(block) {
                suspended.toggle()
                await receiver.setDecodingSuspended(suspended)
            }
            let count = format.sampleRate / 50
            let stamp = start &+ UInt32((block - 1) * count)
            let pcm = Data(
                repeating: mark ?? UInt8(block),
                count: empty.contains(block) ? 0 : count * format.channels * 2)
            let bytes = try sealDownlinkAudio(
                secret: fixture, connectionID: 45, seq: UInt16(block), timestamp: stamp,
                nonce: UInt64(block), payload: pcm)
            try await phone.send(bytes, to: destination)
            let processed = await waitUntil { await receiver.currentStats().packets == index + 1 }
            XCTAssertTrue(processed)
            try await consume()
        }
        let feedback = await receiver.feedback(ntpTimestamp: 1)
        await receiver.stop()
        try await consume()
        let extra = try await inbox.nextOrEnd(description: "没有额外补出的重复块")
        XCTAssertNil(extra)
        if forward { await sender.stop() }
        await phone.close()
        XCTAssertTrue(clock.pendingDelays.isEmpty)
        XCTAssertEqual(network.activeSocketCount, 0)
        return Capture(frames: delivered, notes: notes, lastSample: feedback.sampleTime, pcm: wire.pcm)
    }

    private func render(_ scheduled: [(Int64, AudioFrame)]) async -> (pcm: [Data], notes: RecordingNotes) {
        let wire = PromptWire()
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let sender = AudioSender(
            notes: notes, now: { clock.now().nanos }, clock: clock)
        await sender.attach(wire)
        for (when, frame) in scheduled {
            clock.advance(by: .milliseconds(when - clock.now().nanos / 1_000_000))
            let before = clock.scheduledCount
            await sender.enqueue(frame)
            let written = await clock.newTimer(since: before, lasting: .seconds(1))
            XCTAssertTrue(written)
        }
        await sender.stop()
        return (wire.pcm, notes)
    }

    func testAOnePacketPromptInversionIsRecoveredBeforeTheNextPacketWithoutChangingFeedback() async throws {
        for start: UInt32 in [0, 0xFFFF_FC00] {
            let input = try await capture([(1, 0), (3, 21), (2, 22), (4, 59)], start: start, forward: true)
            XCTAssertEqual(input.lastSample, start &+ 2880)
            let totals = try XCTUnwrap(input.notes.notes(about: "easyconn.audio.totals").first)
            XCTAssertEqual(totals["dropped"], "0")
            XCTAssertEqual(totals["gaps"], "0")
            let content = input.pcm.filter { $0.first != 0 }
            XCTAssertEqual(content.compactMap(\.first), [1, 2, 3, 4])
            XCTAssertEqual(content.reduce(0) { $0 + $1.count } / 192, 80, "垫的 80 ms 不能计入提示内容")
            let pts = input.frames.map(\.ptsNanos)
            XCTAssertEqual(zip(pts, pts.dropFirst()).map { $1 - $0 }, [20_000_000, 20_000_000, 20_000_000])
            let samples = input.notes.notes(about: "carplay.udp_audio.samples").first
            XCTAssertEqual(samples?["decodedSamples"], "3840")
            XCTAssertEqual(samples?["reordered"], "1")
            XCTAssertEqual(samples?["uncoveredSamples"], "0")
        }
    }

    func testRealPromptHoleAndTooLateArrivalRemainVisibleEvenWithNoPlayoutGap() async throws {
        for late in [false, true] {
            let input = try await capture(
                late ? [(1, 0), (3, 21), (2, 44), (4, 59)] : [(1, 0), (3, 21), (4, 59)],
                forward: true)
            let totals = try XCTUnwrap(input.notes.notes(about: "easyconn.audio.totals").first)
            XCTAssertEqual(totals["dropped"], "0")
            XCTAssertEqual(totals["gaps"], "0")
            XCTAssertEqual(input.pcm.filter { $0.first != 0 }.compactMap(\.first), [1, 3, 4])
            XCTAssertEqual(
                input.notes.notes(about: "carplay.udp_audio.stopped").first?["late"], late ? "1" : "0")
            let samples = input.notes.notes(about: "carplay.udp_audio.samples").first
            XCTAssertEqual(samples?["decodedSamples"], "2880")
            XCTAssertEqual(samples?["decodedMs"], "60")
            XCTAssertEqual(samples?["uncoveredSamples"], "960")
        }
    }

    func testOnlyASinglePCMAlertHoleGetsABoundedWaitAndItsDeadlineNeedsNoFurtherPacket() async throws {
        for (type, purpose, second, holds) in [
            (100, "alert", 3, true), (101, "default", 3, true),
            (100, "media", 3, false), (101, "default", 2, false), (101, "default", 5, false),
        ] {
            let network = InMemoryDatagramNetwork()
            let phone = try network.host("192.0.2.1").bind(port: 0, options: DatagramOptions())
            let clock = VirtualClock()
            let fixture = Data(repeating: 31, count: 32)
            let receiver = try CarPlayUDPAudioReceiver(
                datagrams: network.host("192.0.2.2"), sharedSecret: fixture, peerHost: "192.0.2.1",
                streamType: type, audioType: purpose, connectionID: 45,
                format: try CarPlayAudioFormat(bits: 32768),
                clock: clock)
            let stream = await receiver.start()
            let destination = DatagramEndpoint(host: "192.0.2.2", port: receiver.dataPort)
            for (index, block) in [1, second].enumerated() {
                let packet = try sealDownlinkAudio(
                    secret: fixture, connectionID: 45, seq: UInt16(block),
                    timestamp: UInt32((block - 1) * 960),
                    nonce: UInt64(block), payload: Data(repeating: UInt8(block), count: 3840))
                try await phone.send(packet, to: destination)
                let got = await waitUntil { await receiver.currentStats().packets == index + 1 }
                XCTAssertTrue(got)
            }
            let feedback = await receiver.feedback(ntpTimestamp: 0)
            XCTAssertEqual(feedback.sampleTime, UInt32((second - 1) * 960))
            XCTAssertEqual(
                clock.pendingDelays, holds ? [.milliseconds(5)] : [], "\(type) \(purpose), \(second)")
            clock.advance(by: .milliseconds(5))
            let expired = await waitUntil { await receiver.currentStats().decodedFrames == 2 }
            XCTAssertTrue(expired, "真的缺一包，下一包即使没来，也得把手上的交出去")
            await receiver.stop()
            var received: [UInt8] = []
            for await frame in stream { if let mark = frame.payload.first { received.append(mark) } }
            XCTAssertEqual(received, [1, UInt8(second)])
            XCTAssertTrue(clock.pendingDelays.isEmpty)
            await phone.close()
        }
    }

    func testPausedStreamDoesNotReleaseAParkedAlertAfterResuming() async throws {
        let input = try await capture([(1, 0), (3, 20), (4, 21), (5, 40)], suspend: [4])
        XCTAssertEqual(input.frames.compactMap(\.payload.first), [1, 5])
        XCTAssertEqual(input.lastSample, 3840)
        XCTAssertEqual(input.notes.notes(about: "carplay.udp_audio.stopped").first?["suspended"], "2")
        XCTAssertEqual(input.notes.notes(about: "carplay.udp_audio.samples").first?["uncoveredSamples"], "0")
    }

    func testAnAlertCanRecoverTwiceButNeverReplaysAfterALaterPacketWasSent() async throws {
        let recovered = try await capture(
            [(1, 0), (3, 20), (2, 21), (5, 22), (4, 23)], type: 100, audio: "alert", bits: 2048)
        XCTAssertEqual(recovered.frames.compactMap(\.payload.first), [1, 2, 3, 4, 5])
        XCTAssertEqual(recovered.lastSample, 4 * 882, "最后补的第 4 包不倒拨反馈")
        XCTAssertEqual(recovered.notes.notes(about: "carplay.udp_audio.samples").first?["reordered"], "2")
        let movedOn = try await capture([(1, 0), (3, 20), (4, 21), (2, 22)])
        XCTAssertEqual(movedOn.frames.compactMap(\.payload.first), [1, 3, 4])
        XCTAssertEqual(movedOn.notes.notes(about: "carplay.udp_audio.stopped").first?["late"], "1")
        XCTAssertEqual(
            movedOn.notes.notes(about: "carplay.udp_audio.samples").first?["uncoveredSamples"], "960")
    }

    func testPauseEmptyDecodeAndEndOfStreamAreNotHiddenAsNetworkLoss() async throws {
        let paused = try await capture([(1, 0), (2, 20), (5, 100)], suspend: [2])
        XCTAssertEqual(paused.frames.compactMap(\.payload.first), [1, 5])
        let empty = try await capture([(1, 0), (2, 20), (3, 40)], empty: [2])
        XCTAssertEqual(empty.frames.compactMap(\.payload.first), [1, 3])
        for capture in [paused, empty] {
            let samples = capture.notes.notes(about: "carplay.udp_audio.samples").first
            XCTAssertEqual(samples?["decodedMs"], "40")
            XCTAssertEqual(samples?["uncoveredSamples"], "0", "暂停、解码器没产出分开记")
        }
        XCTAssertEqual(empty.notes.notes(about: "carplay.udp_audio.samples").first?["emptyDecodes"], "1")
        let last = try await capture([(1, 0), (3, 21)])
        XCTAssertEqual(last.frames.compactMap(\.payload.first), [1, 3], "末包之后没包唤醒，停止也不吞掉它")
        XCTAssertEqual(last.lastSample, 1920)
    }

    func testTwoPromptInputsMustNotInterpolateAcrossASourceOrAReplacement() async throws {
        // 两路同为 44.1 kHz，正在播的轨是 48 kHz。换到另一条流，首个负样本绝不能混进前一条流的正值。
        let playing = try await capture([(1, 0)], mark: 5)
        let first = try await capture([(1, 0)], type: 100, audio: "alert", bits: 2048, mark: 0x17)
        for type in [100, 101] {
            let next = try await capture(
                [(1, 0)], type: type, audio: type == 100 ? "alert" : "default", bits: 2048, mark: 0xE7)
            let out = await render([
                (0, try XCTUnwrap(playing.frames.first)), (20, try XCTUnwrap(first.frames.first)),
                (40, try XCTUnwrap(next.frames.first)),
            ])
            let third = try XCTUnwrap(out.pcm.last)
            XCTAssertEqual(third.count, 960 * 4)
            XCTAssertTrue(third.allSatisfy { $0 == 0xE7 }, "流 \(type) 的开头混入前一条流的插值历史")
        }
    }

    func testTwoStreamsOnOnePromptTrackKeepTheirDurationsAndShowInterleavingWithoutMixing() async throws {
        let a = try await capture([(1, 0)], type: 100, audio: "alert", mark: 3)
        let b = try await capture([(1, 0)], type: 101, mark: 7)
        let first = try XCTUnwrap(a.frames.first)
        let second = try XCTUnwrap(b.frames.first)
        XCTAssertEqual(first.lane, .alternate)
        XCTAssertEqual(second.lane, .alternate)
        for together in [false, true] {
            var scheduled: [(Int64, AudioFrame)] = []
            for i: Int64 in 0..<25 {
                scheduled.append((i * 20, first))
                if together { scheduled.append((i * 20, second)) }
            }
            if !together { for i: Int64 in 25..<50 { scheduled.append((i * 20, second)) } }
            let out = await render(scheduled)
            XCTAssertEqual(out.pcm.compactMap(\.first), scheduled.compactMap { $0.1.payload.first })
            XCTAssertEqual(out.pcm.reduce(0) { $0 + $1.count } / 192, 1000)
            let sources = out.notes.notes(about: "easyconn.audio.sources")
            XCTAssertEqual(sources.count, 1)
            XCTAssertEqual(sources.first?["type"], "tts")
            XCTAssertEqual(sources.first?["mainMs"], "500")
            XCTAssertEqual(sources.first?["alternateMs"], "500")
            XCTAssertEqual(sources.first?["spanMs"], together ? "500" : "1000")
            XCTAssertEqual(sources.first?["switches"], together ? "49" : "1")
        }
    }
}

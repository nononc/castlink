import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 请车机录它的麦克风、把声音送上来（`startMicrophone` / `stopMicrophone`）。
///
/// 车机照真接收端的样子发：每包 30 毫秒、按请求的采样率、单声道 16 位，在业务口第一条上，每包都要回执。
/// 内容是一个 1 kHz、幅度 8000 的正弦（`VirtualEasyConnCar.microphoneSample`）。
final class EasyConnMicrophoneTests: XCTestCase {
    private struct Rig {
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let link = VirtualConnectivityMonitor()
        let notes = RecordingNotes()
        let sink: EasyConnReverseSink
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// - Parameters:
        ///   - packetBytes: 车机每包多少字节；不给就是照真接收端的 30 毫秒一包。
        ///   - carSaysItHasAMicrophone: 车机在握手里报的 `supportMic`；不给就是不带这个键。
        ///   - askingAnyway: 宿造的时候给没给「车机说没有也照请」（测试台对照用的那一个）。
        init(
            packets: Int, packetBytes: Int? = nil, carSaysItHasAMicrophone: Bool? = nil,
            askingAnyway: Bool = false, clock: any TimeSource = VirtualClock(),
            firstAudioLimit: TimeSpan? = EasyConnReverseSink.defaultMicrophoneFirstPacketTimeout
        ) {
            sink = EasyConnReverseSink(
                asksForMicrophoneEvenIfTheCarSaysNone: askingAnyway,
                microphoneFirstPacketTimeout: firstAudioLimit)
            // 视频帧从不供给：车机一直在拉帧，会话一直活着。
            car = VirtualEasyConnCar(
                pullCount: 1, microphonePackets: packets, microphonePacketBytes: packetBytes,
                saysItHasAMicrophone: carSaysItHasAMicrophone)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(),
                connectivity: link, notes: notes)
            car.start(env: env)
        }

        func connect() async throws -> EasyConnReverseSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            let session = try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            return try XCTUnwrap(session as? EasyConnReverseSession)
        }

        func microphoneNotes() -> [String] {
            notes.notes(about: "easyconn.mic").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        /// 车机发的每一包都回执了。
        func everyPacketAcknowledged(_ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.unansweredC2P().isEmpty }
        }
    }

    private static func collect(_ stream: AsyncStream<Data>, packets: Int) async throws -> [Data] {
        try await withTimeout("\(packets) 包麦克风声音到了上层", seconds: 10) {
            var got: [Data] = []
            for await packet in stream {
                got.append(packet)
                if got.count == packets { break }
            }
            return got
        }
    }

    private static func samples(_ data: Data) -> [Int16] {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - 1, by: 2).map {
            Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)
        }
    }

    /// 要 48 kHz：车机就录 48 kHz，一包 2880 字节，原样送上来。
    func testARateTheCarRecordsDirectlyComesUpUntouched() async throws {
        let rig = Rig(packets: 4)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 48_000)
        let stream = try XCTUnwrap(started)
        let packets = try await Self.collect(stream, packets: 4)

        XCTAssertEqual(packets.map(\.count), [2_880, 2_880, 2_880, 2_880])
        let expected = (0..<(4 * 1_440)).map { VirtualEasyConnCar.microphoneSample($0, sampleRate: 48_000) }
        XCTAssertEqual(Self.samples(packets.reduce(Data(), +)), expected)
        let asked = await rig.car.mirror.microphoneRequests
        XCTAssertEqual(asked, [48_000])
        XCTAssertEqual(
            rig.microphoneNotes(),
            ["state=started rate=48000 carRate=48000 carMic=unknown forced=0"])
        try await rig.everyPacketAcknowledged("四包都回执了")
        await session.teardown()
    }

    // 车机在握手里明说它没有麦克风（`0x10010` 的 `supportMic` 是假；实车就这样报，也不给录音那一路）：
    // 不请它录。说有的、没说的照旧请。测试台的车机报没有、请它录它
    // 照录，所以留了一个造宿时给的口子（预览工具的 `--car-mic-anyway`）。

    /// 车机说没有：`0x200F0` 不发，没有流，记一笔「车机报没有，没请」；这条会话报出去的也是「没有麦克风」。
    /// 握手里报的蓝牙地址这条会话也报得出（整理成大写、冒号隔开）。
    func testACarThatSaysItHasNoMicrophoneIsNotAskedToRecord() async throws {
        let rig = Rig(packets: 4, carSaysItHasAMicrophone: false)
        let session = try await rig.connect()
        XCTAssertEqual(session.receiverHasMicrophone, false)
        XCTAssertEqual(session.receiverBluetoothAddress, "AA:BB:CC:DD:EE:FF")
        let started = await session.startMicrophone(sampleRate: 16_000)
        XCTAssertNil(started, "没有流")
        XCTAssertEqual(rig.microphoneNotes(), ["state=unsupported rate=16000"])
        // 要是发了，车机收到就会记下来、接着发声音包上来：等手机这头和车机的往来落定再看。
        try await rig.everyPacketAcknowledged("车机没有等着回执的包")
        await rig.car.syncP2C()
        let asked = await rig.car.mirror.microphoneRequests
        XCTAssertEqual(asked, [], "0x200F0 没有发")
        await session.stopMicrophone()
        let stops = await rig.car.mirror.microphoneStops
        XCTAssertEqual(stops, 0, "没请过，也就不发停录")
        await session.teardown()
    }

    /// 对照：车机说有、车机没说（不带那个键）——照旧请它录。
    func testACarThatSaysItHasAMicrophoneOrSaysNothingIsAskedAsBefore() async throws {
        for said in [true, nil] as [Bool?] {
            let rig = Rig(packets: 2, carSaysItHasAMicrophone: said)
            let session = try await rig.connect()
            XCTAssertEqual(session.receiverHasMicrophone, said)
            let started = await session.startMicrophone(sampleRate: 16_000)
            let stream = try XCTUnwrap(started, "车机说的是 \(String(describing: said))")
            _ = try await Self.collect(stream, packets: 2)
            let asked = await rig.car.mirror.microphoneRequests
            XCTAssertEqual(asked, [16_000])
            let expectedCarMic = said == true ? "yes" : "unknown"
            XCTAssertEqual(
                rig.microphoneNotes(),
                ["state=started rate=16000 carRate=16000 carMic=\(expectedCarMic) forced=0"])
            await session.teardown()
        }
    }

    /// 造宿时给了「车机说没有也照请」（App 的组合根一直给着 / 测试台对照）：照请，车机照录，记 `carMic=no forced=1`。
    /// 这条会话报出去的不是「没有麦克风」而是「不知道」——上层据「明说没有」在实时状态里写「车机报告无麦克风」，
    /// 和这里实际照样去请对不上。
    func testAskingAnywayStillRecordsFromACarThatSaysItHasNone() async throws {
        let rig = Rig(packets: 2, carSaysItHasAMicrophone: false, askingAnyway: true)
        let session = try await rig.connect()
        XCTAssertNil(session.receiverHasMicrophone, "照请的不当「没有」报上去")
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        let packets = try await Self.collect(stream, packets: 2)
        XCTAssertEqual(packets.map(\.count), [960, 960])
        let asked = await rig.car.mirror.microphoneRequests
        XCTAssertEqual(asked, [16_000])
        XCTAssertEqual(
            rig.microphoneNotes(),
            ["state=started rate=16000 carRate=16000 carMic=no forced=1"])
        await session.teardown()
    }

    /// 首包超时保险：硬请录音后若 2.5 秒内未收到车机任何 `0x10060` 音频包，主动发 `0x20100` 叫停车机、
    /// 结束流并记 `why=no_audio`，此后不再重请；诊断记录中绝不包含任何音频内容。
    func testNoAudioWithinTimeoutStopsCarAndDoesNotRetry() async throws {
        let rig = Rig(packets: 0, carSaysItHasAMicrophone: false, askingAnyway: true)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)

        let car = rig.car
        try await waitUntil("车机收到开录请求", timeoutSeconds: 10) {
            await car.mirror.microphoneRequests == [16_000]
        }
        // 未满 2.5 秒时不提前叫停。
        clock.advance(by: .milliseconds(2400))
        try await Task.sleep(nanoseconds: 20_000_000)
        let stopsBefore = await car.mirror.microphoneStops
        XCTAssertEqual(stopsBefore, 0)

        // 满 2.5 秒仍无音频包：主动发 0x20100 叫停并结束流。
        clock.advance(by: .milliseconds(100))
        let receivedCount = try await withTimeout("无声超时后流结束", seconds: 10) { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        XCTAssertEqual(receivedCount, 0)
        try await waitUntil("车机收到停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }
        XCTAssertEqual(
            rig.microphoneNotes(),
            [
                "state=started rate=16000 carRate=16000 carMic=no forced=1",
                "state=stopped why=no_audio rate=16000 packets=0 dropped=0 ms=2500",
            ])
        try await waitUntil("收到车机 0x200F1 回执", timeoutSeconds: 10) {
            rig.notes.notes(about: "easyconn.mic.reply").contains {
                $0.fields.contains { $0.name == "cmd" && $0.value == "start" }
            }
        }

        // 会话仍活着，再过 3 秒也不再重请。
        clock.advance(by: .seconds(3))
        try await Task.sleep(nanoseconds: 20_000_000)
        let requestsAfter = await car.mirror.microphoneRequests
        XCTAssertEqual(requestsAfter, [16_000], "叫停后不再重请")
        await session.teardown()
    }

    /// 等不到声音停掉的那一次，会话说得出来（`MicrophoneSilenceReportingSession`）：编排器据此记「无样本结束」，
    /// 不靠读录音流的任务赶在会话收尾之前醒来。再开一次录音就重新算；被叫停的不算。
    func testTheSessionSaysWhenARecordingWasStoppedForLackOfAudio() async throws {
        let rig = Rig(packets: 0, carSaysItHasAMicrophone: false, askingAnyway: true)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let reporting = try XCTUnwrap(session as? any MicrophoneSilenceReportingSession)
        XCTAssertFalse(reporting.lastMicrophoneEndedForLackOfAudio)
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        let car = rig.car
        try await waitUntil("车机收到开录请求", timeoutSeconds: 10) {
            await car.mirror.microphoneRequests == [16_000]
        }
        XCTAssertFalse(reporting.lastMicrophoneEndedForLackOfAudio)
        clock.advance(by: .milliseconds(2500))
        try await withTimeout("无声超时后流结束", seconds: 10) { for await _ in stream {} }
        XCTAssertTrue(reporting.lastMicrophoneEndedForLackOfAudio)

        let again = await session.startMicrophone(sampleRate: 16_000)
        XCTAssertNotNil(again)
        XCTAssertFalse(reporting.lastMicrophoneEndedForLackOfAudio, "再开一次录音重新算")
        await session.stopMicrophone()
        XCTAssertFalse(reporting.lastMicrophoneEndedForLackOfAudio, "被叫停的不算等不到声音")
        await session.teardown()
    }

    /// 收到首包后取消无声超时保险：之后再过 3 秒也不会误触发 `why=no_audio`。
    func testReceivingFirstPacketCancelsNoAudioTimeout() async throws {
        let rig = Rig(packets: 2, carSaysItHasAMicrophone: false, askingAnyway: true)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        let packets = try await Self.collect(stream, packets: 2)
        XCTAssertEqual(packets.count, 2)

        clock.advance(by: .seconds(3))
        try await Task.sleep(nanoseconds: 20_000_000)
        let stops = await rig.car.mirror.microphoneStops
        XCTAssertEqual(stops, 0, "已收到首包后不再因无声超时停录")
        // 全部诊断记录不得包含任何音频样本原文（十六进制或原始字节串）。
        let sampleHex = packets[0].prefix(8).map { String(format: "%02x", $0) }.joined()
        let allNotesText = rig.notes.notes.map { String(describing: $0) }.joined(separator: "\n")
        XCTAssertFalse(allNotesText.contains(sampleHex), "诊断记录不得含音频字节")
        await session.teardown()
    }

    /// 模拟挂起后唤醒：读数已经到了，定时回调还排在后面，业务口先处理了一包。
    private struct DelayedTimers: TimeSource {
        let reading = VirtualClock()
        let callbacks = VirtualClock()
        func now() -> Instant { reading.now() }
        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> any CancelToken {
            callbacks.schedule(after: after, work)
        }
    }

    func testTimeSpentAfterQueuingTheStartDoesNotExtendTheNoAudioDeadline() async throws {
        struct SlowStartNote: DiagnosticNotes {
            let clock: VirtualClock
            let notes: RecordingNotes
            func record(_ note: DiagnosticNote) {
                notes.record(note)
                if note.topic == "easyconn.mic", note["state"] == "started" {
                    clock.advance(by: .milliseconds(300))
                }
            }
        }
        let clock = VirtualClock()
        let rig = Rig(packets: 0, clock: clock)
        let env = RuntimeEnv(
            clock: clock, random: rig.env.random, fabric: rig.env.fabric,
            notes: SlowStartNote(clock: clock, notes: rig.notes))
        let session = try await rig.sink.connect(to: rig.peer, env: env)
        _ = await session.startMicrophone(sampleRate: 16_000)
        try await waitUntil("开录已发出") { await rig.car.mirror.microphoneRequests == [16_000] }
        clock.advance(by: .milliseconds(2199))
        XCTAssertNil(rig.notes.notes(about: "easyconn.mic").last?["why"])
        clock.advance(by: .milliseconds(1))
        let end = rig.notes.notes(about: "easyconn.mic").last
        XCTAssertEqual(end?["why"], "no_audio")
        XCTAssertEqual(end?["ms"], "2500")
        await session.teardown()
    }

    func testFirstAudioArrivingAtOrAfterTheDeadlineCannotWinAgainstALateTimer() async throws {
        for millis: Int64 in [2500, 2501, 2700] {
            let clock = DelayedTimers()
            let rig = Rig(packets: 0, clock: clock)
            let session = try await rig.connect()
            let recording = await session.startMicrophone(sampleRate: 24_000)
            let stream = try XCTUnwrap(recording)
            try await waitUntil("开录确实到车机") { await rig.car.mirror.microphoneRequests == [48_000] }
            clock.reading.advance(by: .milliseconds(millis))
            await rig.car.sendC2P(0x10060, Data(count: 1920))
            try await rig.everyPacketAcknowledged("过期的包也有回执")
            XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").last?["why"], "no_audio", "\(millis) ms")
            clock.callbacks.advance(by: .milliseconds(millis))
            await session.stopMicrophone()
            var bytes = 0
            for await block in stream { bytes += block.count }
            XCTAssertEqual(bytes, 0, "迟到首包不能作为本次录音，\(millis) ms")
            XCTAssertTrue(rig.notes.notes(about: "easyconn.mic.samples").isEmpty)
            try await waitUntil("已发的开录要有停录") { await rig.car.mirror.microphoneStops == 1 }
            await session.teardown()
            let commands = await rig.car.mirror.microphoneCommands
            XCTAssertEqual(commands, ["start 48000", "stop"])
        }
    }

    func testAFirstSampleSplitAcrossTheDeadlineCannotReviveTheExpiredRequest() async throws {
        let clock = DelayedTimers()
        let rig = Rig(packets: 0, clock: clock, firstAudioLimit: .milliseconds(150))
        let session = try await rig.connect()
        let recording = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(recording)
        try await waitUntil("已开录") { await rig.car.mirror.microphoneRequests == [16_000] }
        clock.reading.advance(by: .milliseconds(149))
        await rig.car.sendC2P(0x10060, Data([1]))
        try await rig.everyPacketAcknowledged("完整样本未到")
        clock.reading.advance(by: .milliseconds(1))
        await rig.car.sendC2P(0x10060, Data([0]))
        try await rig.everyPacketAcknowledged("另一半也有回执")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").last?["why"], "no_audio")
        await session.stopMicrophone()
        for await _ in stream { XCTFail("只有半个采样赶上了时限") }

        let next = await session.startMicrophone(sampleRate: 16_000)
        let fresh = try XCTUnwrap(next)
        try await waitUntil("下一次已到车机") { await rig.car.mirror.microphoneRequests.count == 2 }
        await rig.car.sendC2P(0x10060, Data([2, 0]))
        let received = try await Self.collect(fresh, packets: 1)
        XCTAssertEqual(received, [Data([2, 0])])
        clock.callbacks.advance(by: .milliseconds(150))
        await session.stopMicrophone()
        try await waitUntil("两次各停一次") { await rig.car.mirror.microphoneStops == 2 }
        await session.teardown()
    }

    func testAnOnTimeSampleOrDisabledDeadlineAllowsLaterAudioWithDelayedTimers() async throws {
        for limit in [TimeSpan.milliseconds(2500), nil] {
            let clock = DelayedTimers()
            let rig = Rig(packets: 0, clock: clock, firstAudioLimit: limit)
            let session = try await rig.connect()
            let recording = await session.startMicrophone(sampleRate: 16_000)
            let stream = try XCTUnwrap(recording)
            try await waitUntil("已开录") { await rig.car.mirror.microphoneRequests == [16_000] }
            clock.reading.advance(by: .milliseconds(limit == nil ? 2700 : 2499))
            await rig.car.sendC2P(0x10060, Data([0, 0]))
            try await rig.everyPacketAcknowledged("静音也算完整样本")
            clock.reading.advance(by: .seconds(1))
            clock.callbacks.advance(by: .seconds(3))
            await rig.car.sendC2P(0x10060, Data([1, 0]))
            try await rig.everyPacketAcknowledged("超过首包期限的后续包不受影响")
            await session.stopMicrophone()
            var received: [Data] = []
            for await block in stream { received.append(block) }
            XCTAssertEqual(received, [Data([0, 0]), Data([1, 0])])
            XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").last?["why"], "released")
            await session.teardown()
        }
    }

    func testAnEmptyPacketAndAHalfSampleCannotDisarmTheFirstAudioDeadline() async throws {
        let rig = Rig(packets: 0)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let recording = await session.startMicrophone(sampleRate: 16000)
        XCTAssertNotNil(recording)
        let car = rig.car
        try await waitUntil("开录已到车机") { await car.mirror.microphoneRequests == [16000] }
        await car.sendC2P(0x10060, Data())
        await car.sendC2P(0x10060, Data([0x37]))
        try await rig.everyPacketAcknowledged("两个不构成采样的包也都要应答")
        clock.advance(by: .milliseconds(2500))
        let stopped = rig.notes.notes(about: "easyconn.mic").last
        XCTAssertEqual(stopped?["why"], "no_audio", "没有一整个 PCM 采样，不应一直保持录音请求")
        XCTAssertEqual(stopped?["packets"], "2", "原始回包数仍如实报告")
        await session.teardown()
    }

    func testCompleteSilentSamplesAreDataAndTheSummarySeparatesLevelsFromPacketCount() async throws {
        let rig = Rig(packets: 0)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let recording = await session.startMicrophone(sampleRate: 16000)
        let stream = try XCTUnwrap(recording)
        let car = rig.car
        try await waitUntil("开录已到车机") { await car.mirror.microphoneRequests == [16000] }
        clock.advance(by: .milliseconds(17))
        await car.sendC2P(0x10060, Data(count: 1280))
        try await rig.everyPacketAcknowledged("40 ms 全零样本已收到")
        clock.advance(by: .milliseconds(40))
        await car.sendC2P(0x10060, Data((0..<320).flatMap { _ in [UInt8(3), 0] }))
        try await rig.everyPacketAcknowledged("20 ms 底噪已收到")
        clock.advance(by: .milliseconds(20))
        await car.sendC2P(0x10060, Data(repeating: 0x71, count: 640))
        try await rig.everyPacketAcknowledged("20 ms 有效电平已收到")
        let pcm = try await Self.collect(stream, packets: 3)
        XCTAssertEqual(pcm.map(\.count), [1280, 640, 640])
        clock.advance(by: .milliseconds(2500))
        XCTAssertFalse(rig.microphoneNotes().contains { $0.contains("no_audio") })
        await session.stopMicrophone()
        await session.teardown()
        let summaries = rig.notes.notes(about: "easyconn.mic.samples")
        XCTAssertEqual(summaries.count, 1)
        let note = try XCTUnwrap(summaries.first)
        XCTAssertEqual(note["bytes"], "2560")
        XCTAssertEqual(note["pcmMs"], "80")
        XCTAssertEqual(note["silentMs"], "40")
        XCTAssertEqual(note["faintMs"], "20")
        XCTAssertEqual(note["signalMs"], "20")
        XCTAssertEqual(note["firstMs"], "17")
        XCTAssertEqual(note["maxGapMs"], "40")
        XCTAssertEqual(note["peak"], "29041", "整段里最响的那个样本（0x7171）")
        XCTAssertEqual(note["loudMs"], "20", "够得上人声的只有最后那 20 ms")
        XCTAssertTrue(note.fields.allSatisfy { Int($0.value) != nil }, "不记原始内容或设备标识")
    }

    /// `signalMs` 的门槛只比数字静音高一点（样本超过 8，满刻度的万分之二点几）：没接麦克风的输入口上的底噪、
    /// 车里的环境声都算「有信号」，凭它看不出车机有没有收到人声。真机上六次 Siri 都是「全程有信号」、可 Siri
    /// 每次听几秒就收了。所以另记两样只看大小的数：整段最响的样本 `peak`，和够得上人声的时长 `loudMs`
    /// （那一块里最响的样本到了满刻度的 1/32，约 −30 dB）。只有底噪的一段：`signalMs` 是满的，`peak` 很小、
    /// `loudMs` 是 0。
    func testNoiseFloorCountsAsSignalButNotAsLoudEnoughForSpeech() async throws {
        let rig = Rig(packets: 0)
        let session = try await rig.connect()
        let recording = await session.startMicrophone(sampleRate: 16000)
        let stream = try XCTUnwrap(recording)
        let car = rig.car
        try await waitUntil("开录已到车机") { await car.mirror.microphoneRequests == [16000] }
        // 三块 20 ms：两块底噪（样本在 ±200 上下），一块刚够不上门槛的（最响 1023）。
        let hum = Data((0..<320).flatMap { index -> [UInt8] in index % 2 == 0 ? [200, 0] : [0x38, 0xFF] })
        let almost = Data((0..<320).flatMap { index -> [UInt8] in index == 7 ? [0xFF, 0x03] : [20, 0] })
        for block in [hum, hum, almost] {
            await car.sendC2P(0x10060, block)
        }
        try await rig.everyPacketAcknowledged("三块底噪已收到")
        _ = try await Self.collect(stream, packets: 3)
        await session.stopMicrophone()
        await session.teardown()
        let note = try XCTUnwrap(rig.notes.notes(about: "easyconn.mic.samples").first)
        XCTAssertEqual(note["pcmMs"], "60")
        XCTAssertEqual(note["signalMs"], "60", "底噪也算「有信号」")
        XCTAssertEqual(note["peak"], "1023")
        XCTAssertEqual(note["loudMs"], "0", "没有一块够得上人声")

        // 正好到门槛的那一块算够响。
        let edge = Rig(packets: 0)
        let edgeSession = try await edge.connect()
        let edgeStarted = await edgeSession.startMicrophone(sampleRate: 16000)
        let edgeStream = try XCTUnwrap(edgeStarted)
        let edgeCar = edge.car
        try await waitUntil("开录已到车机") { await edgeCar.mirror.microphoneRequests == [16000] }
        let exact = Data((0..<320).flatMap { index -> [UInt8] in index == 7 ? [0x00, 0x04] : [20, 0] })
        await edgeCar.sendC2P(0x10060, almost)
        await edgeCar.sendC2P(0x10060, exact)
        try await edge.everyPacketAcknowledged("两块已收到")
        _ = try await Self.collect(edgeStream, packets: 2)
        await edgeSession.stopMicrophone()
        await edgeSession.teardown()
        let atEdge = try XCTUnwrap(edge.notes.notes(about: "easyconn.mic.samples").first)
        XCTAssertEqual(atEdge["peak"], "1024")
        XCTAssertEqual(atEdge["loudMs"], "20", "只有正好到门槛的那一块")

        // 再来一段：负的那一头最响（-32768）也认，够响的那一块算进去。
        let second = Rig(packets: 0)
        let again = try await second.connect()
        let started = await again.startMicrophone(sampleRate: 16000)
        let loudStream = try XCTUnwrap(started)
        let secondCar = second.car
        try await waitUntil("开录已到车机") { await secondCar.mirror.microphoneRequests == [16000] }
        let speech = Data(
            (0..<320).flatMap { index -> [UInt8] in index == 100 ? [0x00, 0x80] : [0x00, 0x04] })
        await secondCar.sendC2P(0x10060, hum)
        await secondCar.sendC2P(0x10060, speech)
        try await second.everyPacketAcknowledged("两块已收到")
        _ = try await Self.collect(loudStream, packets: 2)
        await again.stopMicrophone()
        await again.teardown()
        let loud = try XCTUnwrap(second.notes.notes(about: "easyconn.mic.samples").first)
        XCTAssertEqual(loud["peak"], "32768")
        XCTAssertEqual(loud["loudMs"], "20")
        XCTAssertEqual(loud["signalMs"], "40")
    }

    func testCarInitiatedMicStatusIsNotARequestOrProofOfRecording() async throws {
        let rig = Rig(packets: 0)
        let session = try await rig.connect()
        for status in [4160, 1234, 4161] {
            await rig.car.sendCarStatus(Data("{\"micStatus\":\(status)}".utf8))
        }
        try await rig.everyPacketAcknowledged("车端状态都已应答")
        let requested = await rig.car.mirror.microphoneRequests
        XCTAssertTrue(requested.isEmpty)
        XCTAssertTrue(rig.microphoneNotes().isEmpty)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic.switch").map { $0["event"] }, ["on", "off"])
        await session.teardown()
    }

    /// 车机报它的蓝牙连没连着手机（`0x10460` 里的 `bluetooth`）：变一次记一笔 `easyconn.car.bluetooth`，说的是
    /// 哪一种；接连报同一种的不重记。为什么要记：手机的蓝牙电话连着车机时，通话的声音两头不通；想让手机在投屏
    /// 期间自己停用那条蓝牙（实验功能「向手机报告车机蓝牙地址」），停没停成从这一笔看得出来。
    func testTheCarsBluetoothStateIsNotedEachTimeItChanges() async throws {
        let rig = Rig(packets: 0)
        let session = try await rig.connect()
        for state in [4130, 4130, 1234, 4129, 4129, 4131, 4128] {
            await rig.car.sendCarStatus(Data("{\"bluetooth\":\(state)}".utf8))
        }
        try await rig.everyPacketAcknowledged("车端状态都已应答")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.car.bluetooth").map { $0["state"] },
            ["connected", "unconnected", "connectedSame", "closed"])
        await session.teardown()
    }

    func testQueuedStartIsNotAWrittenCommandAndAnAcknowledgementIsNotAudio() async throws {
        let rig = Rig(packets: 0)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let order = GapOrder()
        defer { order.remove() }
        order.hold(.microphoneCommandTaken)
        _ = await session.startMicrophone(sampleRate: 16000)
        try await waitUntil("开录在队列中，尚未写出") { order.visits(.microphoneCommandTaken) == 1 }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").first?["state"], "started")
        XCTAssertTrue(rig.notes.notes(about: "easyconn.mic.command").isEmpty)
        XCTAssertTrue(rig.notes.notes(about: "easyconn.mic.reply").isEmpty)
        clock.advance(by: .milliseconds(175))
        order.letGo(.microphoneCommandTaken)
        try await waitUntil("虚拟车已应答") { !rig.notes.notes(about: "easyconn.mic.reply").isEmpty }
        // 等待发令任务处理后续命令，避免假定 send 返回和应答的排程顺序。
        clock.advance(by: .milliseconds(2325))
        try await waitUntil("2.5 秒从请求入队起算，收到应答但没有样本仍须停") {
            await rig.car.mirror.microphoneStops == 1
        }
        let command = rig.notes.notes(about: "easyconn.mic.command").first
        XCTAssertEqual(command?["cmd"], "start")
        XCTAssertEqual(command?["result"], "written")
        XCTAssertEqual(command?["queueMs"], "175")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").last?["why"], "no_audio")
        XCTAssertTrue(rig.notes.notes(about: "easyconn.mic.samples").isEmpty)
        await session.teardown()
    }

    /// 发令任务已取出开录，但还没调用传输。下一次合法开录到车上就是排队命令都已处理完的屏障。
    func testWithdrawnExpiredAndReplacedStartsNeverReachTheCarLate() async throws {
        enum End: CaseIterable { case withdrawn, expired, replaced }
        for end in End.allCases {
            let rig = Rig(packets: 0)
            let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
            let session = try await rig.connect()
            let order = GapOrder()
            defer { order.remove() }
            order.hold(.microphoneCommandTaken)
            let started = await session.startMicrophone(sampleRate: 16000)
            let first = try XCTUnwrap(started)
            try await waitUntil("第一条开录尚未写") { order.visits(.microphoneCommandTaken) == 1 }
            switch end {
            case .withdrawn: await session.stopMicrophone()
            case .expired: clock.advance(by: .milliseconds(2500))
            case .replaced: break
            }
            _ = await session.startMicrophone(sampleRate: 8000)
            try await withTimeout("失效请求的流已经结束", seconds: 5) {
                for await _ in first { XCTFail("未发过开录的流不得有声音") }
            }
            let before = await rig.car.mirror.microphoneCommands
            XCTAssertTrue(before.isEmpty)
            order.letGo(.microphoneCommandTaken)
            try await waitUntil("仍有效的请求已送达") { await rig.car.mirror.microphoneRequests.last == 8000 }
            await session.stopMicrophone()
            try await waitUntil("新请求已停录") { await rig.car.mirror.microphoneCommands.last == "stop" }
            await session.teardown()
            let commands = await rig.car.mirror.microphoneCommands
            XCTAssertEqual(commands, ["start 8000", "stop"], "失效的 16 kHz 不能晚开，也不应凭空发停：\(end)")
        }
    }

    func testAudioBeforeStartIsAcknowledgedButCannotFeedTheRequestOrDisarmItsTimer() async throws {
        let rig = Rig(packets: 0, carSaysItHasAMicrophone: false, askingAnyway: true)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let order = GapOrder()
        defer { order.remove() }
        order.hold(.microphoneCommandTaken)
        let requested = await session.startMicrophone(sampleRate: 24000)
        let stream = try XCTUnwrap(requested)
        try await waitUntil("开始命令还在排队") { order.visits(.microphoneCommandTaken) == 1 }
        await rig.car.sendC2P(0x10060, Data(count: 1920))
        try await rig.everyPacketAcknowledged("早到的完整样本也必须回执")
        clock.advance(by: .milliseconds(2500))
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").last?["why"], "no_audio")
        await session.stopMicrophone()
        order.letGo(.microphoneCommandTaken)
        var count = 0
        for await block in stream { count += block.count }
        XCTAssertEqual(count, 0, "开录之前的声音不能被当成本次输入")
        XCTAssertTrue(rig.notes.notes(about: "easyconn.mic.samples").isEmpty)
        await session.teardown()
    }

    func testHalfSampleBeforeStartDoesNotContaminateTheFirstRealSample() async throws {
        let rig = Rig(packets: 0)
        let session = try await rig.connect()
        let order = GapOrder()
        defer { order.remove() }
        order.hold(.microphoneCommandTaken)
        let requested = await session.startMicrophone(sampleRate: 16000)
        let stream = try XCTUnwrap(requested)
        try await waitUntil("开始命令还在排队") { order.visits(.microphoneCommandTaken) == 1 }
        await rig.car.sendC2P(0x10060, Data([0xff]))
        try await rig.everyPacketAcknowledged("半个采样也要应答")
        order.letGo(.microphoneCommandTaken)
        try await waitUntil("车机现在才被要求录音") { await rig.car.mirror.microphoneRequests == [16000] }
        let input = Data([1, 0, 2, 0])
        await rig.car.sendC2P(0x10060, input)
        let blocks = try await Self.collect(stream, packets: 1)
        XCTAssertEqual(Self.samples(blocks[0]), [1, 2], "早到字节不能进入整形器")
        await session.stopMicrophone()
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic.samples").last?["bytes"], "4")
        await session.teardown()
    }

    /// 没有任何一种开录在进行时车机送来 `0x10060`：应答 `0x10061` 照回、声音直接丢弃不攒进 `carMicAudio`、
    /// 按上限记数（首包 + 收尾汇总），且未叫停过时不乱发 `0x20100`。
    func testUnrequestedMicrophonePacketsAreAcknowledgedDroppedAndCountedWithoutBufferingInCarMicAudio()
        async throws
    {
        let rig = Rig(packets: 0)
        let session = try await rig.connect()
        let carMicStream = session.carMicAudio
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x12, 0x34, 0x56, 0x78])

        for _ in 0..<5 {
            await rig.car.sendC2P(EasyConnMicUplink.audioDataCommand, payload)
        }
        try await rig.everyPacketAcknowledged("未请求车麦包每包都回执 0x10061")
        let stopsBefore = await rig.car.mirror.microphoneStops
        XCTAssertEqual(stopsBefore, 0, "从未请录过时不乱发 0x20100")

        await session.teardown()
        var bufferedFrames = 0
        for await _ in carMicStream { bufferedFrames += 1 }
        XCTAssertEqual(bufferedFrames, 0, "未请求车麦包不得攒进 carMicAudio")
        XCTAssertEqual(
            rig.microphoneNotes(),
            [
                "state=unrequested packets=1 stopRetries=0",
                "state=unrequested packets=5 stopRetries=0",
            ])
        let allNotesText = rig.notes.notes.map { String(describing: $0) }.joined(separator: "\n")
        XCTAssertFalse(allNotesText.contains("deadbeef"), "诊断记录不得含音频字节")
    }

    /// 叫停之后车机仍继续送 `0x10060`：应答照回、声音直接丢弃不进 `carMicAudio`，每满重试间隔再补发一次
    /// `0x20100`，达到上限（3 次）后不再补发。
    func testLateMicrophonePacketsAfterStopRetryStopUpToCapAndAcknowledgeEveryPacket() async throws {
        let rig = Rig(packets: 0, carSaysItHasAMicrophone: false, askingAnyway: true)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let carMicStream = session.carMicAudio
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        let car = rig.car
        try await waitUntil("车机收到开录请求", timeoutSeconds: 10) {
            await car.mirror.microphoneRequests == [16_000]
        }

        // 先触发 2.5 秒无声超时叫停（第 1 次 0x20100）。
        clock.advance(by: EasyConnReverseSink.defaultMicrophoneFirstPacketTimeout)
        try await withTimeout("无声超时后流结束", seconds: 10) {
            for await _ in stream {}
        }
        try await waitUntil("车机收到超时停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }

        let latePayload = Data(repeating: 0x5A, count: 64)
        // 叫停后未满 3 秒送包：照回应答、丢弃、不补发停录。
        clock.advance(by: .milliseconds(2500))
        await rig.car.sendC2P(EasyConnMicUplink.audioDataCommand, latePayload)
        try await rig.everyPacketAcknowledged("晚到第 1 包回执")
        try await Task.sleep(nanoseconds: 20_000_000)
        let stopsBeforeRetry = await rig.car.mirror.microphoneStops
        XCTAssertEqual(stopsBeforeRetry, 1, "未满重试间隔不补发停录")

        // 连续满 3 秒送包 4 轮：前 3 轮各补发一次 0x20100，第 4 轮已达上限不再发。
        for expectedRetries in 1...EasyConnReverseSession.maxUnrequestedMicrophoneStopRetries {
            clock.advance(by: EasyConnReverseSession.unrequestedMicrophoneStopRetryInterval)
            await rig.car.sendC2P(EasyConnMicUplink.audioDataCommand, latePayload)
            try await rig.everyPacketAcknowledged("补停第 \(expectedRetries) 轮包回执")
            try await waitUntil("补发第 \(expectedRetries) 次停录", timeoutSeconds: 10) {
                await car.mirror.microphoneStops == 1 + expectedRetries
            }
        }
        clock.advance(by: EasyConnReverseSession.unrequestedMicrophoneStopRetryInterval)
        await rig.car.sendC2P(EasyConnMicUplink.audioDataCommand, latePayload)
        try await rig.everyPacketAcknowledged("超上限后的包仍回执")
        try await Task.sleep(nanoseconds: 20_000_000)
        let finalStops = await rig.car.mirror.microphoneStops
        XCTAssertEqual(
            finalStops, 1 + EasyConnReverseSession.maxUnrequestedMicrophoneStopRetries,
            "补发停录不得超过上限")

        await session.teardown()
        var bufferedFrames = 0
        for await _ in carMicStream { bufferedFrames += 1 }
        XCTAssertEqual(bufferedFrames, 0, "叫停后的晚到包不得攒进 carMicAudio")
        XCTAssertEqual(
            rig.microphoneNotes().filter { $0.hasPrefix("state=unrequested") },
            [
                "state=unrequested packets=1 stopRetries=0",
                "state=unrequested packets=2 stopRetries=1",
                "state=unrequested packets=3 stopRetries=2",
                "state=unrequested packets=4 stopRetries=3",
                "state=unrequested packets=5 stopRetries=3",
            ])
    }

    /// 正常录过声音、手机不要了主动停录（`stopMicrophone()`）之后车机仍继续送 `0x10060`：
    /// 同样记着「叫停过」——满重试间隔再补发 `0x20100`、照回 `0x10061` 且不攒进 `carMicAudio`。
    func testLateMicrophonePacketsAfterUserStopAlsoRetryStopAndAcknowledgeEveryPacket() async throws {
        let rig = Rig(packets: 2, carSaysItHasAMicrophone: false, askingAnyway: true)
        let clock = try XCTUnwrap(rig.env.clock as? VirtualClock)
        let session = try await rig.connect()
        let carMicStream = session.carMicAudio
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        _ = try await Self.collect(stream, packets: 2)

        await session.stopMicrophone()
        try await withTimeout("主动停录后流结束", seconds: 10) {
            for await _ in stream {}
        }
        let car = rig.car
        try await waitUntil("车机收到主动停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }

        clock.advance(by: EasyConnReverseSession.unrequestedMicrophoneStopRetryInterval)
        await rig.car.sendC2P(EasyConnMicUplink.audioDataCommand, Data(repeating: 0x3C, count: 64))
        try await rig.everyPacketAcknowledged("主动停录后的晚到包照回 0x10061")
        try await waitUntil("主动停录后满间隔补发一次停录", timeoutSeconds: 10) {
            await car.mirror.microphoneStops == 2
        }

        await session.teardown()
        var bufferedFrames = 0
        for await _ in carMicStream { bufferedFrames += 1 }
        XCTAssertEqual(bufferedFrames, 0, "主动停录后的晚到包不得攒进 carMicAudio")
        XCTAssertEqual(
            rig.microphoneNotes().filter { $0.hasPrefix("state=unrequested") },
            ["state=unrequested packets=1 stopRetries=1"])
    }

    /// 要 24 kHz：车机 24 kHz 一包要攒 100 多毫秒，所以请它录 48 kHz、这边抽一半。送上来的是 24 kHz：
    /// 每包 1440 字节，里面还是那个 1 kHz 的正弦、一样响。
    func testAskingFor24kMakesTheCarRecord48kAndHalvesIt() async throws {
        let rig = Rig(packets: 6)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 24_000)
        let stream = try XCTUnwrap(started)
        let packets = try await Self.collect(stream, packets: 6)

        XCTAssertEqual(packets.map(\.count), [1_440, 1_440, 1_440, 1_440, 1_440, 1_440], "每包还是 30 毫秒")
        let asked = await rig.car.mirror.microphoneRequests
        XCTAssertEqual(asked, [48_000], "向车机请的是 48 kHz")
        XCTAssertEqual(
            rig.microphoneNotes(),
            ["state=started rate=24000 carRate=48000 carMic=unknown forced=0"])

        // 稳下来之后和「24 kHz 采样的同一个正弦」对：幅度一样、相位只差滤波那 31 个输入采样的延迟。
        let output = Self.samples(packets.reduce(Data(), +))
        let settled = output.dropFirst(64)
        let level = (settled.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(settled.count))
            .squareRoot()
        XCTAssertEqual(level, 8_000 / 2.0.squareRoot(), accuracy: 8_000 * 0.03, "1 kHz 的声音一样响")
        for (index, value) in output.enumerated().dropFirst(64) {
            let delayed = 8_000 * sin(2 * Double.pi * 1_000 * (Double(2 * index) - 31) / 48_000)
            XCTAssertEqual(Double(value), delayed, accuracy: 120, "第 \(index) 个采样")
        }
        await session.teardown()
    }

    /// 要 32 kHz（手机打电话时可以要它）：车机录 16 kHz，这边翻一倍送上去——每包还是 30 毫秒，1 kHz 的声音
    /// 一样响、落在同一条曲线上。
    func testAskingFor32kMakesTheCarRecord16kAndDoublesIt() async throws {
        let rig = Rig(packets: 6)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 32_000)
        let stream = try XCTUnwrap(started)
        let packets = try await Self.collect(stream, packets: 6)

        XCTAssertEqual(packets.map(\.count), [1_920, 1_920, 1_920, 1_920, 1_920, 1_920], "每包还是 30 毫秒")
        let asked = await rig.car.mirror.microphoneRequests
        XCTAssertEqual(asked, [16_000], "向车机请的是 16 kHz")
        XCTAssertEqual(
            rig.microphoneNotes(),
            ["state=started rate=32000 carRate=16000 carMic=unknown forced=0"])

        // 稳下来之后和「32 kHz 采样的同一个正弦」对：幅度一样、只晚滤波那 31 个输出采样。
        let output = Self.samples(packets.reduce(Data(), +))
        for (index, value) in output.enumerated().dropFirst(64) {
            let delayed = 8_000 * sin(2 * Double.pi * 1_000 * (Double(index) - 31) / 32_000)
            XCTAssertEqual(Double(value), delayed, accuracy: 120, "第 \(index) 个采样")
        }
        await session.teardown()
    }

    /// 上层是隔着接收端的端口（`SinkSession`）来开的：接到的是亿连会话自己的这一套，不是端口的默认实现
    /// （那个一律说没有麦克风）。
    func testThroughTheSinkSessionPortTheCarMicrophoneIsThere() async throws {
        let rig = Rig(packets: 2)
        let session: any SinkSession = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started, "亿连会话有麦克风")
        let packets = try await Self.collect(stream, packets: 2)
        XCTAssertEqual(packets.map(\.count), [960, 960])
        await session.stopMicrophone()
        let car = rig.car
        try await waitUntil("车机收到了停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }
        await session.teardown()
    }

    /// 交上去的每一包都从采样边界开始、字节数是偶数——上层只按字节数切块，来半个采样后面就全错位。
    /// 车机的包要是切在半个采样上（每包 961 字节），多出来的半个留给下一包；声音一个字节不少、不乱。
    func testEveryPacketHandedUpIsAWholeNumberOfSamples() async throws {
        for rate in [16_000, 24_000] {
            let rig = Rig(packets: 6, packetBytes: 961)
            let session = try await rig.connect()
            let started = await session.startMicrophone(sampleRate: rate)
            let stream = try XCTUnwrap(started)
            let packets = try await Self.collect(stream, packets: 6)
            XCTAssertEqual(packets.map { $0.count % 2 }, [0, 0, 0, 0, 0, 0], "\(rate) Hz：每包都是偶数个字节")
            if rate == 16_000 {
                XCTAssertEqual(packets.map(\.count), [960, 962, 960, 962, 960, 962])
                let expected = (0..<2_883).map { VirtualEasyConnCar.microphoneSample($0, sampleRate: 16_000) }
                XCTAssertEqual(Self.samples(packets.reduce(Data(), +)), expected, "连起来还是原来那段声音")
            }
            await session.teardown()
        }
    }

    /// 车机整帧给不出的采样率：不录，返回空，也不去请车机。
    func testARateTheCarCannotGiveCleanlyIsRefused() async throws {
        let rig = Rig(packets: 2)
        let session = try await rig.connect()
        for rate in [44_100, 12_000, 0] {
            let started = await session.startMicrophone(sampleRate: rate)
            XCTAssertNil(started, "\(rate) Hz")
        }
        let asked = await rig.car.mirror.microphoneRequests
        XCTAssertEqual(asked, [])
        XCTAssertEqual(
            rig.microphoneNotes(),
            ["state=unavailable rate=44100", "state=unavailable rate=12000", "state=unavailable rate=0"])
        await session.teardown()
    }

    /// 停录：流结束，车机收到停录的请求，记一笔来了几包、丢了几包。没在录的时候再停什么都不做。
    func testStoppingEndsTheStreamAndTellsTheCar() async throws {
        let rig = Rig(packets: 3)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        let packets = try await Self.collect(stream, packets: 3)
        XCTAssertEqual(packets.map(\.count), [960, 960, 960], "16 kHz 一包 960 字节")

        await session.stopMicrophone()
        let rest = try await withTimeout("流结束", seconds: 10) { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        XCTAssertEqual(rest, 0)
        let car = rig.car
        try await waitUntil("车机收到了停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }
        XCTAssertEqual(
            rig.microphoneNotes(),
            [
                "state=started rate=16000 carRate=16000 carMic=unknown forced=0",
                "state=stopped why=released rate=16000 packets=3 dropped=0 ms=0",
            ])

        await session.stopMicrophone()
        try await rig.everyPacketAcknowledged("之后的问答照常")
        let stops = await rig.car.mirror.microphoneStops
        XCTAssertEqual(stops, 1, "没在录：不再发停录")
        XCTAssertEqual(rig.microphoneNotes().count, 2)
        await session.teardown()
    }

    /// 上层不取：流里只留最新的 8 包，再来就丢最旧的；车机的每一包照样都回执（不回它 10 秒后拆会话）。
    func testAStreamNobodyReadsKeepsOnlyTheNewestPacketsAndStillAcknowledgesAll() async throws {
        let rig = Rig(packets: 20)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        let car = rig.car
        try await waitUntil("车机的 20 包都发了、都回执了", timeoutSeconds: 10) {
            let sent = await car.mirror.microphonePacketsSent
            let unanswered = await car.unansweredC2P()
            return sent == 20 && unanswered.isEmpty
        }
        // 回执是收到一包回一包的：20 包都发了、都回了，说明 20 包都过了手。
        await session.stopMicrophone()
        XCTAssertEqual(
            rig.microphoneNotes().last,
            "state=stopped why=released rate=16000 packets=20 dropped=12 ms=0", "留 8 包，丢 12 包")

        var kept: [Data] = []
        for await packet in stream { kept.append(packet) }
        XCTAssertEqual(kept.count, 8)
        let expected = (12 * 480..<(20 * 480)).map {
            VirtualEasyConnCar.microphoneSample($0, sampleRate: 16_000)
        }
        XCTAssertEqual(Self.samples(kept.reduce(Data(), +)), expected, "留下的是最新的那 8 包")
        await session.teardown()
    }

    /// 还在录的时候再开一次（换了采样率）：前一条流到此为止，车机按新的重新录。
    func testStartingAgainEndsThePreviousStream() async throws {
        let rig = Rig(packets: 2)
        let session = try await rig.connect()
        let firstStarted = await session.startMicrophone(sampleRate: 16_000)
        let first = try XCTUnwrap(firstStarted)
        _ = try await Self.collect(first, packets: 2)
        let secondStarted = await session.startMicrophone(sampleRate: 8_000)
        let second = try XCTUnwrap(secondStarted)

        let leftover = try await withTimeout("前一条流结束", seconds: 10) { () -> Int in
            var count = 0
            for await _ in first { count += 1 }
            return count
        }
        XCTAssertEqual(leftover, 0)
        let packets = try await Self.collect(second, packets: 2)
        XCTAssertEqual(packets.map(\.count), [480, 480], "8 kHz 一包 480 字节")
        // 车机停的时候才放掉录音器：不先停，它接着用原来的采样率录。所以中间有一个停。
        let commands = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop", "start 8000"])
        XCTAssertEqual(
            rig.microphoneNotes(),
            [
                "state=started rate=16000 carRate=16000 carMic=unknown forced=0",
                "state=stopped why=replaced rate=16000 packets=2 dropped=0 ms=0",
                "state=started rate=8000 carRate=8000 carMic=unknown forced=0",
            ], "被顶掉的那一次也记一笔")
        await session.teardown()
    }

    /// 已经开始的 30 次都要按顺序停。确认每次开始到达后立即停，不等停到达就请下一次。
    func testStartsAndStopsReachTheCarInTheOrderTheyWereAsked() async throws {
        let rig = Rig(packets: 1)
        let session = try await rig.connect()
        let car = rig.car
        var expected: [String] = []
        for round in 0..<30 {
            let rate = [16_000, 48_000, 8_000][round % 3]
            let started = await session.startMicrophone(sampleRate: rate)
            XCTAssertNotNil(started)
            try await waitUntil("第 \(round + 1) 次开录已到车上") {
                await car.mirror.microphoneRequests.count == round + 1
            }
            await session.stopMicrophone()
            expected += ["start \(rate)", "stop"]
        }
        try await waitUntil("60 条命令都到了车机", timeoutSeconds: 10) {
            await car.mirror.microphoneCommands.count == 60
        }
        let commands = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(commands, expected)
        await session.teardown()
    }

    /// 换采样率（没停就再开）：车机先收到停、再收到新的开；要 24 kHz 的那一次请的是 48 kHz。
    func testSwitchingTheRateWithoutStoppingStopsTheCarFirst() async throws {
        let rig = Rig(packets: 1)
        let session = try await rig.connect()
        let car = rig.car
        _ = await session.startMicrophone(sampleRate: 16_000)
        try await waitUntil("旧采样率的录音确实已开始") { await car.mirror.microphoneRequests == [16_000] }
        _ = await session.startMicrophone(sampleRate: 24_000)
        try await waitUntil("三条命令都到了车机", timeoutSeconds: 10) {
            await car.mirror.microphoneCommands.count == 3
        }
        let commands = await rig.car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop", "start 48000"])
        await session.teardown()
    }

    /// 会话好好收尾（用户停了）：流结束，车机收到停录。
    func testANormalTeardownStopsTheRecording() async throws {
        let rig = Rig(packets: 2)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        _ = try await Self.collect(stream, packets: 2)
        await session.teardown()

        let rest = try await withTimeout("流结束", seconds: 10) { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        XCTAssertEqual(rest, 0)
        let car = rig.car
        try await waitUntil("车机收到了停录", timeoutSeconds: 10) { await car.mirror.microphoneStops == 1 }
        XCTAssertEqual(
            rig.microphoneNotes().last,
            "state=stopped why=ended rate=16000 packets=2 dropped=0 ms=0")
        let late = await session.startMicrophone(sampleRate: 16_000)
        XCTAssertNil(late, "会话没了：开不了")
    }

    /// 监听正报着断的时候收尾（连接留着晚关的那一种）：流照样结束，但不往业务口上写停录。
    func testATeardownThatHoldsTheConnectionsDoesNotWriteTheStop() async throws {
        let rig = Rig(packets: 2)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        _ = try await Self.collect(stream, packets: 2)
        try await rig.everyPacketAcknowledged("两包都回执了")

        rig.link.set(.down)
        await session.teardown()
        let rest = try await withTimeout("流结束", seconds: 10) { () -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        XCTAssertEqual(rest, 0)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.held").count, 1, "前提：这一次收尾把连接留着了")
        try await Task.sleep(nanoseconds: 50_000_000)
        let stops = await rig.car.mirror.microphoneStops
        XCTAssertEqual(stops, 0, "留着的连接上不写")
    }

    /// 说了停录、紧接着好好收尾，那条停录还排着没发：发令的任务到此为止，停录由收尾补上——车机收到一次
    /// 停录。不补的话车机一直录到连接关掉。
    func testAStopStillQueuedWhenTheSessionEndsNormallyIsSentByTheTeardown() async throws {
        let rig = Rig(packets: 2)
        let session = try await rig.connect()
        let started = await session.startMicrophone(sampleRate: 16_000)
        let stream = try XCTUnwrap(started)
        _ = try await Self.collect(stream, packets: 2)

        let order = GapOrder()
        defer { order.remove() }
        order.hold(.microphoneCommandTaken)
        await session.stopMicrophone()
        try await waitUntil("发令的任务取到了停录，还没发", timeoutSeconds: 10) {
            order.visits(.microphoneCommandTaken) == 1
        }
        let events = session.inputEvents
        let tearingDown = Task { await session.teardown() }
        try await withTimeout("收尾开始了（给上层的流结束了）", seconds: 10) { for await _ in events {} }
        order.letGo(.microphoneCommandTaken)
        await tearingDown.value

        let car = rig.car
        try await waitUntil("车机收到了停录", timeoutSeconds: 5) { await car.mirror.microphoneStops == 1 }
        let commands = await car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop"], "停录只有一次")
    }

    // MARK: - 撑开空当

    /// 开录 / 停录的几条场景，在固定的几个种子下把会话里的空当随机撑开再各跑一遍（见 `SeededGapRuns`）。
    func testTheMicrophoneScenariosHoldWithTheGapsStretched() async {
        let visited = await runUnderSeededGaps([
            ("开和停按先后到车机", testStartsAndStopsReachTheCarInTheOrderTheyWereAsked),
            ("换采样率没先停，车机先收到停", testSwitchingTheRateWithoutStoppingStopsTheCarFirst),
            ("好好收尾，车机收到停录", testANormalTeardownStopsTheRecording),
        ])
        XCTAssertEqual(SeededGapRuns.recording.subtracting(visited), [], "这几条场景该走到的空当，有没走到的")
    }
}

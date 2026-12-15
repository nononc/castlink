import BinaryPlist
import CarPlayCrypto
import CarPlaySameDevice
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 仅仿真：车机按键 → 同机接收端 → 脚本手机重新要求 Siri 语音流 → 协调器 → 虚拟车。
/// 不使用系统录音器。输入仅为测试指定的常量样本。
extension CarPlayUDPAudioAndTimingTests {
    private enum NextAsk {
        case user, automatic, duplicate, expired, beforeTimeout, noID, noInputFlag, healthy, withdrawn,
            invalidWithdrawal, lastStreamWithdrawn, disabled, released
        case userRate, rateOnly, tap, tapAfterTeardown
        case reconnect, retunedWhileDisconnected, releasedWhileDisconnected

        var reconnects: Bool {
            self == .reconnect || self == .retunedWhileDisconnected || self == .releasedWhileDisconnected
        }

        var withdrawsInput: Bool {
            self == .withdrawn || self == .invalidWithdrawal || self == .lastStreamWithdrawn
        }

        var renews: Bool { self == .user || self == .userRate }
        var newRate: Bool { self == .userRate || self == .rateOnly }
    }

    private func siri(_ next: NextAsk) async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let network = InMemoryDatagramNetwork()
        let notes = RecordingNotes()
        let phoneHost = network.host("192.168.43.1")
        let socket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            datagrams: network.host("192.168.43.2"), notes: notes)
        let car = VirtualEasyConnCar(
            pullCount: 1, reconnectable: next.reconnects, microphonePackets: 0, saysItHasAMicrophone: true)
        car.start(env: env)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let phoneID = Data("scripted-siri".utf8)
        let enabled = next != .disabled
        let config = CarPlaySameDeviceConfig(
            advertisesAirPlayService: false, forwardsSiriAudio: enabled, enablesSiriMicrophoneUplink: enabled,
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [phoneID: controller.publicKey])
        let source = CarPlaySameDeviceSource(
            identityStore: StaticImportedIdentityStore(),
            activator: NoopSameDeviceActivator(), config: config, localIPv4Fallback: "192.168.43.1")
        let sink = EasyConnReverseSink(
            pullHoldNanos: 0, inviteCooldown: nil,
            lateCloseLimit: next.reconnects ? nil : EasyConnReverseSink.defaultLateCloseLimit)
        let peer = DiscoveredPeer(id: "car:10930", name: "虚拟车", sinkID: sink.id)
        let coordinator = SessionCoordinator()
        let casting = Task {
            try await coordinator.run(
                source: source, sink: sink, peer: peer, env: env,
                maxReconnects: next.reconnects ? 1 : 0, relaysMicrophone: enabled)
        }
        defer { casting.cancel() }
        let ready = await waitUntil { !notes.notes(about: "carplay.same_device.started").isEmpty }
        XCTAssertTrue(ready)
        let phoneEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric.host("192.168.43.1"),
            datagrams: phoneHost)
        let invoked = OneShotSignal()
        let tapped = OneShotSignal()
        var opened = try await VirtualCarPlayPhone.open(
            env: phoneEnv, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
            controllerID: phoneID, controllerLTSK: controller.privateKey, accessoryLTPK: accessory.publicKey,
            streamConnectionID: 8, wantsAudio: false, answersCommands: true
        ) { message in
            guard case .dict(let command) = message else { return }
            if command["type"] == .string("requestSiri") { invoked.fire() }
            if command["type"] == .string("hidSendReport") { tapped.fire() }
        }
        func ask(_ id: UInt64, rate: Int = 24000) async throws {
            let port = try await opened.askForMicrophone(
                host: "carplay-receiver", audioType: "speechRecognition",
                sampleRate: rate, connectionID: id, phonePort: Int(socket.localPort))
            XCTAssertNotNil(port)
        }
        func invoke() async {
            await car.sendC2P(0x10350, Data(#"{"code":4144,"type":2}"#.utf8))
            let heard = await waitUntil { invoked.isFired }
            XCTAssertTrue(heard, "这次明确按过语音助手键")
        }
        func checkWrite(_ level: String) async {
            let received = await waitUntil {
                guard !notes.notes(about: "carplay.udp_audio.mic_first_packet").isEmpty else { return false }
                let stats = LiveStats(
                    video: .init(bitsPerSecond: 0, framesPerSecond: 0),
                    audio: .init(state: .idle, microphone: await coordinator.microphoneUplink))
                let line = CastPresentation(copy: .chineseSimplified).liveStatsLines(stats).lines[2]
                return line.value.contains(level) && line.value.contains("已写出")
            }
            XCTAssertTrue(received, "必须区分实际电平「\(level)」和已写出；均不代表 Siri 已识别")
        }
        let before = clock.scheduledCount
        try await ask(1001)
        if enabled {
            let started = await waitUntil { await car.mirror.microphoneRequests == [48000] }
            XCTAssertTrue(started)
            let armed = await clock.newTimer(since: before, lasting: .milliseconds(2500))
            XCTAssertTrue(armed)
            if next == .healthy || next.withdrawsInput || next == .tapAfterTeardown {
                await car.sendC2P(0x10060, Data(repeating: 0x21, count: 3840))
                await checkWrite("有信号")
            } else {
                if next == .beforeTimeout { await invoke() }
                clock.advance(by: .milliseconds(2500))
                let expired = await waitUntil {
                    guard await car.mirror.microphoneStops == 1 else { return false }
                    return notes.notes(about: "session.microphone").contains { $0["state"] == "finished" }
                }
                XCTAssertTrue(expired)
                let ended = await coordinator.microphoneUplink
                XCTAssertEqual(ended, .noData, "本次请求没有音频，不暗示录音成功或已切回手机麦克风")
                let first = await car.mirror.microphoneRequests
                XCTAssertEqual(first, [48000], "首包超时本身不能触发重新开录")
            }
        }
        if next == .tapAfterTeardown {
            // 留存的两次 24 kHz 请求之间有明确释放。不要把下一次正常请求误当成续流。
            try await opened.tearDown(host: "carplay-receiver", types: [100])
            let stopped = await waitUntil { await car.mirror.microphoneStops == 1 }
            XCTAssertTrue(stopped)
        }
        if next.reconnects {
            // 手机这通车载界面不挂。重连订阅只重播当前值，不保证看见中间的撤回。
            let mark = clock.scheduledCount
            await car.dropSession()
            let backingOff = await clock.newTimer(since: mark, lasting: .milliseconds(200))
            XCTAssertTrue(backingOff)
            if next == .releasedWhileDisconnected {
                try await opened.tearDown(host: "carplay-receiver", types: [100])
            }
            if next != .reconnect {
                try await ask(1002, rate: 16000)
                let wanted = await waitUntil {
                    notes.notes(about: "carplay.receiver.microphone").last?["rate"] == "16000"
                }
                XCTAssertTrue(wanted)
            }
            clock.advance(by: .milliseconds(200))
            let reconnected = await waitUntil {
                guard notes.notes(about: "easyconn.car").count == 2 else { return false }
                if await car.mirror.microphoneRequests.count > 1 { return true }
                return await coordinator.microphoneUplink == .noData
            }
            XCTAssertTrue(reconnected)
            if next != .releasedWhileDisconnected {
                let attempts = await car.mirror.microphoneRequests
                XCTAssertEqual(attempts, [48000], "没撤回、没按语音键，仅重连或换速率不能再开录")
                await invoke()
                try await ask(1003, rate: 16000)
            }
            let fresh = await waitUntil { await car.mirror.microphoneRequests.last == 16000 }
            XCTAssertTrue(fresh)
        } else if next == .tap || next == .tapAfterTeardown {
            for phase: TouchEvent.Phase in [.began, .ended] {
                await source.inject(.touch(TouchEvent(phase: phase, point: .init(x: 0.5, y: 0.5))))
            }
            let reachedPhone = await waitUntil { tapped.isFired }
            XCTAssertTrue(reachedPhone)
            XCTAssertFalse(invoked.isFired, "普通触控不是语音助手按键")
        } else if next != .automatic && next != .beforeTimeout && next != .rateOnly {
            await invoke()
        }
        if next == .expired { clock.advance(by: .milliseconds(3001)) }
        if next.withdrawsInput || next == .noInputFlag {
            var stream: [String: BinaryPlist.Value] = [
                "type": .integer(100), "audioType": .string("speechRecognition"),
                "streamConnectionID": .uint64(1002), "audioFormat": .integer(64),
                "dataPort": .integer(Int64(socket.localPort)),
            ]
            var streams: [BinaryPlist.Value] = []
            if next == .lastStreamWithdrawn {
                stream["input"] = .bool(true)
                streams.append(.dict(stream))
                stream["streamConnectionID"] = .uint64(1003)
            }
            if next.withdrawsInput { stream["input"] = .bool(false) }
            if next == .invalidWithdrawal { stream["audioFormat"] = .integer(3) }
            streams.append(.dict(stream))
            _ = try await opened.ask(
                "SETUP", "rtsp://carplay-receiver/1",
                body: .dict(["streams": .array(streams)]), what: "没有明确要求输入")
            if next.withdrawsInput {
                let stopped = await waitUntil { await car.mirror.microphoneStops == 1 }
                XCTAssertTrue(stopped, "明确拒绝输入就应停录，不等 TEARDOWN：\(next)")
            }
        } else if next != .released && !next.reconnects {
            try await ask(
                next == .duplicate ? 1001 : next == .noID ? 0 : 1002, rate: next.newRate ? 16000 : 24000)
            if next == .duplicate { try await ask(1003) }  // 这次按键不能留给后面的自动换线。
            if next.renews || next == .tapAfterTeardown {
                let restarted = await waitUntil { await car.mirror.microphoneRequests.count == 2 }
                XCTAssertTrue(restarted, "明确的新请求应允许再试一次：\(next)")
                if restarted {
                    await car.sendC2P(0x10060, Data(count: next.newRate ? 1280 : 3840))
                    await checkWrite("静音")
                }
            }
        }
        try await opened.tearDown(host: "carplay-receiver", types: [100])
        if enabled {
            let expected: [String]
            if next.reconnects {
                expected = ["ended", "released"]
            } else if next.renews {
                expected = ["renewed", "released"]
            } else {
                expected = next == .tapAfterTeardown ? ["released", "released"] : ["released"]
            }
            let released = await waitUntil {
                notes.notes(about: "session.microphone").compactMap { $0["why"] }.count >= expected.count
            }
            XCTAssertTrue(released)
            let reasons = notes.notes(about: "session.microphone").compactMap { $0["why"] }
            XCTAssertEqual(reasons, expected, "\(next)")
        }
        casting.cancel()
        _ = try? await casting.value
        await source.stop()
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await socket.close()
        let starts = await car.mirror.microphoneRequests
        let stops = await car.mirror.microphoneStops
        var expectedStarts = enabled ? [48000] : []
        if next.renews || next == .tapAfterTeardown { expectedStarts.append(next.newRate ? 16000 : 48000) }
        if next.reconnects { expectedStarts.append(16000) }
        XCTAssertEqual(starts, expectedStarts, "\(next)")
        XCTAssertEqual(stops, starts.count)
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    func testExplicitNewSiriAfterAnEmptyTimeoutCanUseTheSameRateAgain() async throws {
        try await siri(.user)
    }

    func testReconnectingAnEmptySiriStreamRequiresANewActionEvenIfItsRateChanged() async throws {
        try await siri(.reconnect)
        try await siri(.retunedWhileDisconnected)
    }

    func testSiriReleasedAndRequestedAgainWhileTheCarWasAwayIsANewDemand() async throws {
        try await siri(.releasedWhileDisconnected)
    }

    func testChangingTheSiriRateAfterAnEmptyEndRequiresAFreshAction() async throws {
        try await siri(.rateOnly)
        try await siri(.userRate)
    }

    func testOrdinaryTouchDoesNotRenewSiriButANewRequestAfterTeardownWorks() async throws {
        try await siri(.tap)
        try await siri(.tapAfterTeardown)
    }

    func testNoAutomaticRetryOnStreamReplacementDuplicateSetupReleaseOrWithSiriDisabled() async throws {
        for next: NextAsk in [
            .automatic, .duplicate, .expired, .beforeTimeout, .noID, .noInputFlag, .released, .disabled,
        ] {
            try await siri(next)
        }
    }

    func testAHealthyRecordingSurvivesASameRateSiriReplacementWithoutASecondStart() async throws {
        try await siri(.healthy)
    }

    func testExplicitInputWithdrawalStopsAnActiveSiriRecordingEvenWithAValidPort() async throws {
        try await siri(.withdrawn)
    }

    func testWithdrawalWinsEvenIfTheReplacementFailsOrAnotherEntryAlsoRequestedInput() async throws {
        try await siri(.invalidWithdrawal)
        try await siri(.lastStreamWithdrawn)
    }
}

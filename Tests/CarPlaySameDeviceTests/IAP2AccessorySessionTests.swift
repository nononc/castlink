import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// `IAP2AccessorySession` 纯状态机与 `IAP2SameDeviceActivator` 全流程仿真/故障注入测试。
///
/// 全程不碰私有框架、不碰真实证书（使用纯占位字节桩），全部超时走 `VirtualClock` 毫秒级确定性验证。
final class IAP2AccessorySessionTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])

    // MARK: - 1. 帧编解码与边界校验

    func testLinkCodecRoundTripChunkedAndRejectsCorruptFrames() throws {
        let packet = IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: 7, acknowledgement: 2, session: 3,
            payload: Data([0x40, 0x40, 0x00, 0x06, 0xAA, 0x05]))
        let wire = try IAP2LinkPacket.presence + packet.encoded()

        // 按 1 字节碎片逐次喂入，验证增量解析无损还原。
        var decoder = IAP2LinkDecoder()
        var events: [IAP2LinkEvent] = []
        for byte in wire {
            events.append(contentsOf: try decoder.append(Data([byte])))
        }
        XCTAssertEqual(events, [.presence, .packet(packet)])

        // 破坏载荷校验和必须拒绝。
        var badPayload = try packet.encoded()
        badPayload[badPayload.count - 1] ^= 0x01
        var badDecoder = IAP2LinkDecoder()
        XCTAssertThrowsError(try badDecoder.append(badPayload))

        // 非法包长（10 字节 = 9 头 + 1，无法容纳有效载荷与校验）必须拒绝。
        var len10 = Data([0xFF, 0x5A, 0x00, 0x0A, 0x40, 0, 0, 0])
        len10.append(IAP2LinkPacket.checksum(len10))
        var lenDecoder = IAP2LinkDecoder()
        XCTAssertThrowsError(try lenDecoder.append(len10))
    }

    func testAccessoryMessagesBuildIdentificationAndStartSessionWithAndWithoutWiFi() throws {
        let idMsg = try IAP2AccessoryMessages.buildIdentification(
            name: "CastLink", deviceID: "11:22:33:44:55:66")
        let decodedID = try IAP2ControlMessage.decode(try idMsg.encoded())
        XCTAssertEqual(decodedID.id, IAP2AccessoryMessages.identificationInformation)
        XCTAssertEqual(decodedID.parameters.first(where: { $0.id == 0 })?.value, Data("CastLink\0".utf8))
        XCTAssertEqual(
            decodedID.parameters.first(where: { $0.id == 1 })?.value, Data("CP-Receiver-1\0".utf8))
        XCTAssertEqual(decodedID.parameters.first(where: { $0.id == 2 })?.value, Data("OEM\0".utf8))

        // 普通 Wi-Fi 模式携带分组 1（Wi-Fi 凭证）。
        let wifi = try IAP2WiFiParameters(ssid: "CarAP", password: "password123", channel: 36)
        let withWiFi = try IAP2AccessoryMessages.buildStartSession(
            address: "192.168.43.2", port: 7000, deviceID: "11:22:33:44:55:66", wifi: wifi)
        let decodedWithWiFi = try IAP2ControlMessage.decode(try withWiFi.encoded())
        XCTAssertEqual(decodedWithWiFi.id, IAP2AccessoryMessages.startCarPlaySession)
        let wifiGroup = try XCTUnwrap(decodedWithWiFi.parameters.first(where: { $0.id == 1 }))
        let wifiSub = try IAP2ControlParam.decodeAll(wifiGroup.value)
        XCTAssertEqual(wifiSub.first(where: { $0.id == 4 })?.value, Data([2]))

        // 显式指定 securityType 时优先使用指定值（如测试 WPA3/过渡安全类型）。
        let customSecWiFi = try IAP2WiFiParameters(
            ssid: "CarAP", password: "password123", channel: 40, securityType: 3)
        let withCustomSec = try IAP2AccessoryMessages.buildStartSession(
            address: "192.168.43.2", port: 7000, deviceID: "11:22:33:44:55:66", wifi: customSecWiFi)
        let decodedCustom = try IAP2ControlMessage.decode(try withCustomSec.encoded())
        let customGroup = try XCTUnwrap(decodedCustom.parameters.first(where: { $0.id == 1 }))
        let customSub = try IAP2ControlParam.decodeAll(customGroup.value)
        XCTAssertEqual(customSub.first(where: { $0.id == 2 })?.value, Data([40]))
        XCTAssertEqual(customSub.first(where: { $0.id == 4 })?.value, Data([3]))

        // 信道 0 允许（表示不指定信道，供 2.4G/5G 实测对照）。
        let anyChannelWiFi = try IAP2WiFiParameters(ssid: "CarAP", password: "", channel: 0)
        let withChannelZero = try IAP2AccessoryMessages.buildStartSession(
            address: "192.168.43.2", port: 7000, deviceID: "11:22:33:44:55:66", wifi: anyChannelWiFi)
        let decodedChannelZero = try IAP2ControlMessage.decode(try withChannelZero.encoded())
        let zeroGroup = try XCTUnwrap(decodedChannelZero.parameters.first(where: { $0.id == 1 }))
        let zeroSub = try IAP2ControlParam.decodeAll(zeroGroup.value)
        XCTAssertEqual(zeroSub.first(where: { $0.id == 2 })?.value, Data([0]))

        // 个人热点模式 wifi == nil 时省略分组 1。
        let hotspot = try IAP2AccessoryMessages.buildStartSession(
            address: "172.20.10.1", port: 7000, deviceID: "11:22:33:44:55:66", wifi: nil)
        let decodedHotspot = try IAP2ControlMessage.decode(try hotspot.encoded())
        XCTAssertNil(decodedHotspot.parameters.first(where: { $0.id == 1 }))

        // 非法 Wi-Fi 参数拒绝。
        XCTAssertThrowsError(try IAP2WiFiParameters(ssid: "", password: "password123", channel: 36))
        XCTAssertThrowsError(try IAP2WiFiParameters(ssid: "CarAP", password: "short", channel: 36))
        XCTAssertThrowsError(try IAP2WiFiParameters(ssid: "CarAP", password: "", channel: 197))
    }

    // MARK: - 2. 纯状态机完整时序 + 重复序号去重

    func testSessionFullHandshakeAndDuplicateSequenceDeduplication() throws {
        let wifi = try IAP2WiFiParameters(ssid: "CarAP", password: "password123", channel: 36)
        let params = IAP2AccessorySession.Parameters(
            accessoryName: "CastLink", deviceID: "AA:BB:CC:DD:EE:FF",
            localAddress: "192.168.43.2", controlPort: 7000, wifi: wifi)
        var session = IAP2AccessorySession(parameters: params)
        let signer = StubAuthSigner()

        let beginOut = session.begin()
        XCTAssertEqual(beginOut.outboundFrames, [IAP2LinkPacket.presence])
        XCTAssertEqual(session.phase, .probing)

        // 收到对端 SYN（session = 4）。
        var synPayload = IAP2AccessoryMessages.initialSYNPayload
        synPayload[10] = 4
        let hostSYN = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn, sequence: 1, acknowledgement: 0x10,
            session: 0, payload: synPayload
        ).encoded()
        let synOut = session.receive(IAP2LinkPacket.presence + hostSYN, signer: signer)
        XCTAssertEqual(synOut.events, [.presenceReceived, .linkEstablished(session: 4)])
        XCTAssertEqual(synOut.outboundFrames.count, 1)

        // 0xAA00 请求证书链 → 0xAA01。
        let certReq = try makeHostPacket(seq: 2, session: 4, msg: IAP2ControlMessage(id: 0xAA00))
        let certOut = session.receive(certReq, signer: signer)
        XCTAssertEqual(certOut.outboundFrames.count, 2)  // ACK + 0xAA01
        let certMsg = try decodeSingleControlMessage(from: certOut.outboundFrames[1])
        XCTAssertEqual(certMsg.id, IAP2AccessoryMessages.certificateResponse)
        XCTAssertEqual(certMsg.parameters.first?.value, signer.fakeChain)

        // 重传同一个 seq=2：只回 ACK，绝不重发 0xAA01。
        let dupOut = session.receive(certReq, signer: signer)
        XCTAssertEqual(dupOut.outboundFrames.count, 1)

        // 0xAA02 挑战 → 0xAA03。
        let challenge = Data([1, 2, 3, 4])
        let chalReq = try makeHostPacket(
            seq: 3, session: 4,
            msg: IAP2ControlMessage(id: 0xAA02, parameters: [IAP2ControlParam(id: 0, value: challenge)]))
        let chalOut = session.receive(chalReq, signer: signer)
        let chalMsg = try decodeSingleControlMessage(from: chalOut.outboundFrames[1])
        XCTAssertEqual(chalMsg.id, IAP2AccessoryMessages.challengeResponse)
        XCTAssertEqual(chalMsg.parameters.first?.value, Data([0x53, 0x49, 0x47]) + challenge)

        // 0xAA05 认证通过 → 0x1D00 识别请求 → 0x1D02 识别通过 → 0x4300 可用通知 → 0x4301 启动会话。
        let authOK = session.receive(
            try makeHostPacket(seq: 4, session: 4, msg: IAP2ControlMessage(id: 0xAA05)), signer: signer)
        XCTAssertEqual(authOK.events, [.messageReceived(id: 0xAA05, bytes: 6), .authenticated])

        let idReq = session.receive(
            try makeHostPacket(seq: 5, session: 4, msg: IAP2ControlMessage(id: 0x1D00)), signer: signer)
        let idMsg = try decodeSingleControlMessage(from: idReq.outboundFrames[1])
        XCTAssertEqual(idMsg.id, IAP2AccessoryMessages.identificationInformation)

        let idOK = session.receive(
            try makeHostPacket(seq: 6, session: 4, msg: IAP2ControlMessage(id: 0x1D02)), signer: signer)
        XCTAssertEqual(idOK.events, [.messageReceived(id: 0x1D02, bytes: 6), .identified])

        let avail = session.receive(
            try makeHostPacket(seq: 7, session: 4, msg: IAP2ControlMessage(id: 0x4300)), signer: signer)
        XCTAssertTrue(avail.events.contains(.carPlayAvailable(transports: [])))
        XCTAssertTrue(avail.events.contains(.sessionRequested))
        XCTAssertTrue(
            avail.events.contains { if case .messageSent(id: 0x4301, _) = $0 { true } else { false } })
        let startMsg = try decodeSingleControlMessage(from: avail.outboundFrames[1])
        XCTAssertEqual(startMsg.id, IAP2AccessoryMessages.startCarPlaySession)
        XCTAssertEqual(session.phase, .sessionRequested)

        // 控制口接入前再次收到 0x4300：照参考实现重发 0x4301。
        let avail2 = session.receive(
            try makeHostPacket(seq: 8, session: 4, msg: IAP2ControlMessage(id: 0x4300)), signer: signer)
        XCTAssertTrue(
            avail2.events.contains { if case .messageSent(id: 0x4301, _) = $0 { true } else { false } },
            "控制口未接入前再次收到 0x4300 应重发 0x4301")

        // 控制口一经 accepted 后再收到 0x4300：不再重发 0x4301。
        session.markControlAccepted()
        let avail3 = session.receive(
            try makeHostPacket(seq: 9, session: 4, msg: IAP2ControlMessage(id: 0x4300)), signer: signer)
        XCTAssertFalse(
            avail3.events.contains { if case .messageSent(id: 0x4301, _) = $0 { true } else { false } },
            "控制口 accepted 后不得再因 0x4300 重发 0x4301")
    }

    // MARK: - 3. 纯状态机故障注入（拒绝 / 乱序 / RST / 签名器失败）

    func testSessionHandlesAuthRejectionIdentificationRejectionEarlyCarPlayAndRST() throws {
        let signer = StubAuthSigner()

        // 认证被拒 0xAA04。
        var s1 = try makeLinkedSession(signer: signer)
        let r1 = s1.receive(
            try makeHostPacket(seq: 2, session: 1, msg: IAP2ControlMessage(id: 0xAA04)), signer: signer)
        XCTAssertTrue(r1.events.contains(.failed(.authenticationRejected)))

        // 识别被拒 0x1D03。
        var s2 = try makeLinkedSession(signer: signer)
        _ = s2.receive(
            try makeHostPacket(seq: 2, session: 1, msg: IAP2ControlMessage(id: 0xAA05)), signer: signer)
        let r2 = s2.receive(
            try makeHostPacket(
                seq: 3, session: 1,
                msg: IAP2ControlMessage(
                    id: 0x1D03,
                    parameters: [
                        IAP2ControlParam(id: 2, value: Data([0x01])),
                        IAP2ControlParam(id: 24, value: Data([0x02])),
                    ])),
            signer: signer)
        XCTAssertTrue(r2.events.contains(.failed(.identificationRejected([2, 24]))))

        // 未完成认证/识别前收到 0x4300 必须拒绝。
        var s3 = try makeLinkedSession(signer: signer)
        let r3 = s3.receive(
            try makeHostPacket(seq: 2, session: 1, msg: IAP2ControlMessage(id: 0x4300)), signer: signer)
        XCTAssertTrue(r3.events.contains(.failed(.carPlayBeforeReady)))

        // 对端发 RST。
        var s4 = try makeLinkedSession(signer: signer)
        let rst = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.rst, sequence: 2, acknowledgement: 0x10, session: 0
        ).encoded()
        let r4 = s4.receive(rst, signer: signer)
        XCTAssertEqual(r4.events, [.failed(.linkReset)])

        // 签名器抛错不崩溃，干净进 failed(.signerFailed(.certificateChain))，零自由文本。
        var s5 = try makeLinkedSession(signer: signer)
        let r5 = s5.receive(
            try makeHostPacket(seq: 2, session: 1, msg: IAP2ControlMessage(id: 0xAA00)),
            signer: FailingAuthSigner())
        XCTAssertTrue(
            r5.events.contains(.failed(.signerFailed(.certificateChain))),
            "期望 signerFailed(.certificateChain)，实际：\(r5.events)")
    }

    // MARK: - 4. IAP2SameDeviceActivator 正常激活与个人热点模式（VirtualClock）

    func testActivatorCompletesHandshakeInHotspotModeAndCancelsControlTimeout() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifi = try IAP2WiFiParameters(ssid: "CarAP", password: "password123", channel: 36)

        let activator = IAP2SameDeviceActivator(
            transport: host,
            signer: StubAuthSigner(),
            localAddress: "172.20.10.1",
            wifi: wifi,
            clock: clock,
            notes: notes)

        let request = SameDeviceActivationRequest(
            deviceName: "CastLink",
            deviceID: "AA:BB:CC:DD:EE:FF",
            controlPort: 7000,
            prefer: .hd1080p30,
            usesPersonalHotspot: true)

        let handle = try await activator.activateIAP2(request: request)
        // 拨钟 100 ms 触发初始 SYN 并跑完整 iAP2 握手。
        clock.advance(by: .milliseconds(100))

        let requested = await waitUntil { await host.receivedStartSession() != nil }
        XCTAssertTrue(requested, "应在拨钟 100 ms 后跑完握手并发出 0x4301")

        let startMsg = await host.receivedStartSession()
        XCTAssertNil(
            startMsg?.parameters.first(where: { $0.id == 1 }),
            "个人热点模式下 0x4301 不应携带 Wi-Fi 分组")

        // 模拟控制口已连上，再拨钟 60 秒不应触发 45 秒控制超时。
        await handle.notifyControlConnected()
        clock.advance(by: .seconds(60))
        let phase = await handle.currentPhase
        XCTAssertEqual(phase, .controlConnected)
        let stopCountBefore = await host.stopCount()
        XCTAssertEqual(stopCountBefore, 0)

        await handle.deactivate()
        let stopCountAfter = await host.stopCount()
        XCTAssertEqual(stopCountAfter, 1)
    }

    func testActivatorForwardsCustomTransportTypeAndLogsIt() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activator = IAP2SameDeviceActivator(
            transport: host,
            transportType: 8,
            signer: StubAuthSigner(),
            localAddress: "192.0.2.132",
            clock: clock,
            notes: notes)
        let request = SameDeviceActivationRequest(
            deviceName: "CastLink",
            deviceID: "AA:BB:CC:DD:EE:FF",
            controlPort: 7000,
            prefer: .hd1080p30,
            usesPersonalHotspot: false)

        let handle = try await activator.activateIAP2(request: request)
        let seenType = await host.lastTransportType()
        XCTAssertEqual(seenType, 8)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.endpoint_published" && $0["transportType"] == "8"
            })
        await handle.deactivate()
    }

    func testActivatorResendsStartSessionAt3And6And9SecondsAndSanitizesBridgeFailureCode()
        async throws
    {
        // 1. 验证 0x4301 在控制口未连上时按 3 / 6 / 9 秒重发共 4 次（首发 + 3 次重试）。
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:11:22:33:44:55",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

        let beforeFirst = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let firstSent = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(firstSent)
        let retry1Armed = await waitForNewTimer(.seconds(3), on: clock, after: beforeFirst)
        XCTAssertTrue(retry1Armed)

        let beforeRetry1 = clock.scheduledCount
        clock.advance(by: .seconds(3))
        let retry1 = await waitUntil { await host.startSessionCount() == 2 }
        XCTAssertTrue(retry1)
        let retry2Armed = await waitForNewTimer(.seconds(3), on: clock, after: beforeRetry1)
        XCTAssertTrue(retry2Armed)

        let beforeRetry2 = clock.scheduledCount
        clock.advance(by: .seconds(3))
        let retry2 = await waitUntil { await host.startSessionCount() == 3 }
        XCTAssertTrue(retry2)
        let retry3Armed = await waitForNewTimer(.seconds(3), on: clock, after: beforeRetry2)
        XCTAssertTrue(retry3Armed)

        clock.advance(by: .seconds(3))
        let retry3 = await waitUntil { await host.startSessionCount() == 4 }
        XCTAssertTrue(retry3)
        await handle.deactivate()

        // 2. 验证桥抛含自由文本 detail 的错误时，诊断只落白名单代号 connection_refused，不落 detail。
        struct BridgeLikeError: Error, CustomStringConvertible {
            var description: String { "connection_refused｜sensitive-secret-detail" }
        }
        XCTAssertEqual(CarPlayDiagnosticCode.classify(BridgeLikeError()), "connection_refused")
        struct ArbitrarySecretError: Error, CustomStringConvertible {
            var description: String { "PRIVATE-KEY-LEAK-1234" }
        }
        XCTAssertEqual(CarPlayDiagnosticCode.classify(ArbitrarySecretError()), "other")
    }

    /// 画面格式对不上、内容源拆了重起时，手机照上一个的请求已经连进来了：新起的这一个还没发过请求，控制连接
    /// 先接入，`0x4300` 到了也不再发 `0x4301`（不去打断正连着的那一条）。真机上见过的这一种是声音流要完了、
    /// 画面一直不来：等满启动时限收场。这不是「手机没提供车载界面」（它说了可用，连都连进来了），归到「手机连
    /// 过来了、没走完」——上头照这一种会自己再试一次，界面也不叫人去查 Siri 和访问限制。
    func testAPhoneThatCameUnaskedAndNeverStartsEndsAsStalledRatherThanNotOffered() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "11:22:33:44:55:66",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        await handle.notifyControlAccepted()

        clock.advance(by: .milliseconds(100))
        let heard = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.carplay_available" }
        }
        XCTAssertTrue(heard, "手机说了「车载界面可用」")
        let requested = await host.startSessionCount()
        XCTAssertEqual(requested, 0, "控制连接已经接入：不再发 0x4301")
        // 「可用」那一下办完了再拨钟。
        for _ in 0..<100 { await Task.yield() }

        for (step, total) in [(5_200, "5.3"), (14_600, "19.9")] {
            clock.advance(by: .milliseconds(Int64(step)))
            for _ in 0..<100 { await Task.yield() }
            let stoppedEarly = await host.stopCount()
            XCTAssertEqual(stoppedEarly, 0, "\(total) 秒：还没到启动时限，不另掐短的")
            guard stoppedEarly == 0 else { return }
        }
        clock.advance(by: .milliseconds(200))
        var endedReason: String?
        for await event in handle.events {
            if case .ended(let reason) = event { endedReason = reason }
        }
        XCTAssertEqual(endedReason, "session_start_timeout")
        XCTAssertEqual(handle.endingBeforeFirstPicture, .stalledAfterPhoneConnected)
        let timeout = notes.snapshot().last { $0.topic == "carplay.iap2.session_start_timeout" }
        XCTAssertEqual(timeout?.fields.first { $0.name == "accepted" }?.value, "1", "记录里看得出手机连进来过")
    }

    // MARK: - 5. 故障注入：20 秒启动超时与 45 秒控制连接超时（VirtualClock）

    func testActivatorTriggers20SecondStartTimeoutWhenHostStalls() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host(stallBeforeCarPlayAvailable: true)
        let notes = NoteRecorder()

        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "11:22:33:44:55:66",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

        // 拨钟 19.9 s 时仍未超时，再拨 0.2 s 触发 20 s 启动超时。
        clock.advance(by: .milliseconds(19_900))
        let stoppedEarly = await host.stopCount()
        XCTAssertEqual(stoppedEarly, 0)

        clock.advance(by: .milliseconds(200))
        var endedReason: String?
        for await event in handle.events {
            if case .ended(let reason) = event { endedReason = reason }
        }
        XCTAssertEqual(endedReason, "session_start_timeout")
        let stoppedAfter = await host.stopCount()
        XCTAssertEqual(stoppedAfter, 1)
    }

    func testActivatorTriggers45SecondControlConnectTimeout() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "11:22:33:44:55:66",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.receivedStartSession() != nil }
        XCTAssertTrue(requested)

        // 不调用 notifyControlConnected，拨钟过 45 秒触发控制连接超时。
        clock.advance(by: .seconds(45))
        var endedReason: String?
        for await event in handle.events {
            if case .ended(let reason) = event { endedReason = reason }
        }
        XCTAssertEqual(endedReason, "control_connect_timeout")
        let stoppedAfter = await host.stopCount()
        XCTAssertEqual(stoppedAfter, 1)
    }

    func testActivatorLogsCarPlayAvailableTransportStatesAndIdentificationRejectedParamIDs()
        async throws
    {
        // 1. 0x4300 逐项记录各传输状态值（如 states=0=1,1=0）。
        let clock1 = VirtualClock()
        let notes1 = NoteRecorder()
        let host1 = VirtualIAP2Host(carPlayAvailableParams: [
            IAP2ControlParam(id: 0, value: Data([0x01])),
            IAP2ControlParam(id: 1, value: Data([0x00])),
        ])
        let activator1 = IAP2SameDeviceActivator(
            transport: host1, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock1, notes: notes1)
        let handle1 = try await activator1.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))
        clock1.advance(by: .milliseconds(100))
        let requested = await waitUntil {
            await host1.receivedStartSession() != nil
                && notes1.snapshot().contains { $0.topic == "carplay.iap2.carplay_available" }
        }
        XCTAssertTrue(requested)
        let availNote = try XCTUnwrap(
            notes1.snapshot().first { $0.topic == "carplay.iap2.carplay_available" })
        XCTAssertEqual(availNote["transports"], "2")
        XCTAssertEqual(availNote["states"], "0=1,1=0")
        await handle1.deactivate()

        // 2. 0x1D03 识别被拒记录被拒参数号（如 params=0003,0010）。
        let clock2 = VirtualClock()
        let notes2 = NoteRecorder()
        let host2 = VirtualIAP2Host(rejectIdentificationParamIDs: [0x0003, 0x0010])
        let activator2 = IAP2SameDeviceActivator(
            transport: host2, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock2, notes: notes2)
        let handle2 = try await activator2.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))
        clock2.advance(by: .milliseconds(100))
        var endedReason: String?
        for await event in handle2.events {
            if case .ended(let reason) = event { endedReason = reason }
        }
        XCTAssertEqual(endedReason, "id_rejected")
        let failNote = try XCTUnwrap(notes2.snapshot().first { $0.topic == "carplay.iap2.failed" })
        XCTAssertEqual(failNote["reason"], "id_rejected")
        XCTAssertEqual(failNote["params"], "0003,0010")
    }

    func testNotifyControlAcceptedStopsStartSessionRetriesWithoutCanceling45SecondTimeout()
        async throws
    {
        let clock = VirtualClock()
        let notes = NoteRecorder()
        let host = VirtualIAP2Host()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(requested)

        // 控制连接一 accepted 立刻停掉 0x4301 3/6/9 秒重发。
        await handle.notifyControlAccepted()
        XCTAssertTrue(notes.snapshot().contains { $0.topic == "carplay.iap2.retries_stopped" })

        clock.advance(by: .seconds(12))
        let countAfter12s = await host.startSessionCount()
        XCTAssertEqual(countAfter12s, 1, "control accepted 后不得再发 3/6/9 秒重复 0x4301")

        // 但 45 秒控制连接超时仍保留，且触发时诊断带 accepted=1。
        clock.advance(by: .seconds(34))
        var endedReason: String?
        for await event in handle.events {
            if case .ended(let reason) = event { endedReason = reason }
        }
        XCTAssertEqual(endedReason, "control_connect_timeout")
        let timeoutNote = try XCTUnwrap(
            notes.snapshot().first { $0.topic == "carplay.iap2.control_connect_timeout" })
        XCTAssertEqual(timeoutNote["accepted"], "1")
    }

    // MARK: - 5b. 0x4300 每一项的值是一组嵌套参数

    func testCarPlayAvailableReadsTheStateNestedInsideEachGroup() throws {
        let signer = StubAuthSigner()
        var session = try makeIdentifiedSession(signer: signer)
        // 线上的样子：每一项的值是 `[长度 2][编号 2][值]` 的一条 0 号参数，值是一个字节。
        let out = session.receive(
            try makeHostPacket(
                seq: 4, session: 1,
                msg: IAP2ControlMessage(
                    id: 0x4300,
                    parameters: [
                        IAP2ControlParam(id: 0, value: Data([0x00, 0x05, 0x00, 0x00, 0x01])),
                        IAP2ControlParam(id: 1, value: Data([0x00, 0x05, 0x00, 0x00, 0x00])),
                    ])),
            signer: signer)
        XCTAssertTrue(
            out.events.contains(
                .carPlayAvailable(transports: [
                    .init(groupID: 0, state: 1, paramShapes: "0:1"),
                    .init(groupID: 1, state: 0, paramShapes: "0:1"),
                ])),
            "实际：\(out.events)")
        XCTAssertTrue(out.events.contains(.sessionRequested))
    }

    func testCarPlayAvailableStateShapesThatCanAndCannotBeRead() throws {
        let signer = StubAuthSigner()
        let shapes: [(value: [UInt8], state: UInt8?, paramShapes: String, what: String)] = [
            ([0x00, 0x05, 0x00, 0x01, 0x09, 0x00, 0x05, 0x00, 0x00, 0x01], 1, "1:1,0:1", "0 号参数排在别的后面"),
            ([0x00, 0x06, 0x00, 0x00, 0x02, 0x07], 2, "0:2", "0 号参数不止一个字节，取第一个"),
            ([0x01], 1, "", "只有一个字节"),
            ([0x00, 0x05, 0x00, 0x01, 0x01], nil, "1:1", "组里没有 0 号参数"),
            ([0x00, 0x04, 0x00, 0x00], nil, "0:0", "0 号参数是空的"),
            ([], nil, "", "值是空的"),
            ([0x00, 0x05, 0x00], nil, "", "不成一条参数"),
            ([0x00, 0x09, 0x00, 0x00, 0x01], nil, "", "长度写得比实际长"),
        ]
        for shape in shapes {
            var session = try makeIdentifiedSession(signer: signer)
            let out = session.receive(
                try makeHostPacket(
                    seq: 4, session: 1,
                    msg: IAP2ControlMessage(
                        id: 0x4300,
                        parameters: [IAP2ControlParam(id: 1, value: Data(shape.value))])),
                signer: signer)
            XCTAssertTrue(
                out.events.contains(
                    .carPlayAvailable(transports: [
                        .init(groupID: 1, state: shape.state, paramShapes: shape.paramShapes)
                    ])),
                "\(shape.what)，实际：\(out.events)")
            // 读不出状态只少一个诊断字段，照样请手机来连。
            XCTAssertTrue(out.events.contains(.sessionRequested), shape.what)
            XCTAssertEqual(session.phase, .sessionRequested, shape.what)
        }
    }

    func testActivatorNotesTheNestedStatesAndNoneWhenUnreadable() async throws {
        let clock = VirtualClock()
        let notes = NoteRecorder()
        let host = VirtualIAP2Host(carPlayAvailableParams: [
            IAP2ControlParam(id: 0, value: Data([0x00, 0x05, 0x00, 0x00, 0x01])),
            IAP2ControlParam(id: 1, value: Data([0x00, 0x05, 0x00, 0x00, 0x00])),
            IAP2ControlParam(id: 2, value: Data([0x00, 0x05, 0x00, 0x01, 0x01])),
        ])
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: nil, clock: clock, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.receivedStartSession() != nil }
        XCTAssertTrue(requested)
        let note = try XCTUnwrap(
            notes.snapshot().first { $0.topic == "carplay.iap2.carplay_available" })
        XCTAssertEqual(note["transports"], "3")
        XCTAssertEqual(note["states"], "0=1,1=0,2=none")
        XCTAssertEqual(note["shapes"], "0[0:1];1[0:1];2[1:1]")
        await handle.deactivate()
    }

    // MARK: - 5c. 第 3 档 Wi-Fi 参数矩阵与诊断脱敏

    func testSessionRequestedWiFiMatrixAndPrivacyRedaction() async throws {
        let securedWiFi = try IAP2WiFiParameters(
            ssid: "MySecretHomeSSID", password: "SuperSecretPassword123", channel: 36)
        let openWiFi = try IAP2WiFiParameters(ssid: "CafeOpenWiFi", password: "", channel: 36)

        let anyChannelWiFi = try IAP2WiFiParameters(
            ssid: "MySecretHomeSSID", password: "SuperSecretPassword123", channel: 0)

        struct CaseSpec {
            let label: String
            let wifi: IAP2WiFiParameters?
            let hotspot: Bool
            let sendsWiFiInHotspot: Bool
            let localAddress: String
            let expectWiFiGroup: Bool
            let expectedWiFiField: String
            let expectedSecured: String?
            let expectedChannel: String?
            let expectedAddressKind: String
        }

        let cases: [CaseSpec] = [
            .init(
                label: "连 Wi-Fi 且填了有密码凭证 → 带 Wi-Fi 组",
                wifi: securedWiFi, hotspot: false, sendsWiFiInHotspot: false,
                localAddress: "192.168.43.2", expectWiFiGroup: true,
                expectedWiFiField: "1", expectedSecured: "1", expectedChannel: "36",
                expectedAddressKind: "lan"),
            .init(
                label: "连 Wi-Fi 且信道 0 → 带 Wi-Fi 组（channel=0）",
                wifi: anyChannelWiFi, hotspot: false, sendsWiFiInHotspot: false,
                localAddress: "192.168.43.2", expectWiFiGroup: true,
                expectedWiFiField: "1", expectedSecured: "1", expectedChannel: "0",
                expectedAddressKind: "lan"),
            .init(
                label: "连 Wi-Fi 且填了开放网络 → 带 Wi-Fi 组（secured=0）",
                wifi: openWiFi, hotspot: false, sendsWiFiInHotspot: false,
                localAddress: "192.168.43.2", expectWiFiGroup: true,
                expectedWiFiField: "1", expectedSecured: "0", expectedChannel: "36",
                expectedAddressKind: "lan"),
            .init(
                label: "开着热点即使填了 Wi-Fi → 默认不带 Wi-Fi 组",
                wifi: securedWiFi, hotspot: true, sendsWiFiInHotspot: false,
                localAddress: "172.20.10.1", expectWiFiGroup: false,
                expectedWiFiField: "0", expectedSecured: nil, expectedChannel: nil,
                expectedAddressKind: "hotspot"),
            .init(
                label: "开着热点且开启 sendsWiFiInHotspot 调试开关 → 带 Wi-Fi 组（address=hotspot）",
                wifi: securedWiFi, hotspot: true, sendsWiFiInHotspot: true,
                localAddress: "172.20.10.1", expectWiFiGroup: true,
                expectedWiFiField: "1", expectedSecured: "1", expectedChannel: "36",
                expectedAddressKind: "hotspot"),
            .init(
                label: "连 Wi-Fi 但未填凭证 → 不带 Wi-Fi 组",
                wifi: nil, hotspot: false, sendsWiFiInHotspot: false,
                localAddress: "192.168.43.2", expectWiFiGroup: false,
                expectedWiFiField: "0", expectedSecured: nil, expectedChannel: nil,
                expectedAddressKind: "lan"),
        ]

        for spec in cases {
            let clock = VirtualClock()
            let notes = NoteRecorder()
            let host = VirtualIAP2Host()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: spec.localAddress,
                wifi: spec.wifi, clock: clock, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: spec.hotspot,
                    sendsWiFiInHotspot: spec.sendsWiFiInHotspot))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.receivedStartSession() != nil }
            XCTAssertTrue(sent, spec.label)

            let startMsgOpt = await host.receivedStartSession()
            let startMsg = try XCTUnwrap(startMsgOpt)
            XCTAssertEqual(
                startMsg.parameters.contains(where: { $0.id == 1 }), spec.expectWiFiGroup, spec.label)

            // 那一笔记录是那一句「发出去」之后才写的：等到它再看（四路挤着跑时偶尔读早了，红在下面这一句上）。
            let noted = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
            }
            XCTAssertTrue(noted, spec.label)
            let reqNote = try XCTUnwrap(
                notes.snapshot().first { $0.topic == "carplay.iap2.session_requested" }, spec.label)
            XCTAssertEqual(reqNote["wifi"], spec.expectedWiFiField, spec.label)
            XCTAssertEqual(reqNote["secured"], spec.expectedSecured, spec.label)
            XCTAssertEqual(reqNote["channel"], spec.expectedChannel, spec.label)
            XCTAssertEqual(reqNote["address"], spec.expectedAddressKind, spec.label)
            if spec.expectWiFiGroup, let wifi = spec.wifi {
                XCTAssertEqual(
                    reqNote["network"],
                    IAP2SameDeviceActivator.diagnosticNetworkValue(for: wifi.ssid), spec.label)
            } else {
                XCTAssertNil(reqNote["network"], spec.label)
            }

            // 全部诊断中绝不能出现密码原文或 SSID 原文（调试版与发布版一致）。
            let allText = notes.snapshot().flatMap { $0.fields.map { "\($0.name)=\($0.value)" } }
                .joined(separator: " ")
            XCTAssertFalse(allText.contains("SuperSecretPassword123"), spec.label)
            XCTAssertFalse(allText.contains("MySecretHomeSSID"), spec.label)
            XCTAssertFalse(allText.contains("CafeOpenWiFi"), spec.label)

            await handle.deactivate()
        }

        // 核对 address= 类别推断与显式 override。
        XCTAssertEqual(IAP2SameDeviceActivator.LocalAddressKind.inferred(from: "127.0.0.1"), .loopback)
        XCTAssertEqual(IAP2SameDeviceActivator.LocalAddressKind.inferred(from: "172.20.10.1"), .hotspot)
        XCTAssertEqual(IAP2SameDeviceActivator.LocalAddressKind.inferred(from: "192.0.2.132"), .lan)

        let overrideClock = VirtualClock()
        let overrideNotes = NoteRecorder()
        let overrideHost = VirtualIAP2Host()
        let overrideActivator = IAP2SameDeviceActivator(
            transport: overrideHost, signer: StubAuthSigner(), localAddress: "192.0.2.132",
            localAddressKind: .override, wifi: securedWiFi, clock: overrideClock, notes: overrideNotes)
        let overrideHandle = try await overrideActivator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        overrideClock.advance(by: .milliseconds(100))
        let sawOverride = await waitUntil { await overrideHost.receivedStartSession() != nil }
        XCTAssertTrue(sawOverride)
        let overrideNoted = await waitUntil {
            overrideNotes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(overrideNoted)
        let overrideNote = try XCTUnwrap(
            overrideNotes.snapshot().first { $0.topic == "carplay.iap2.session_requested" })
        XCTAssertEqual(overrideNote["address"], "override")
        await overrideHandle.deactivate()

        // 核对 network= 摘要格式（sha256:8位小写十六进制）且调试版与发布版一致输出摘要。
        let digest = IAP2SameDeviceActivator.networkDigest("Home-5G")
        XCTAssertEqual(IAP2SameDeviceActivator.diagnosticNetworkValue(for: "Home-5G"), digest)
        XCTAssertTrue(digest.hasPrefix("sha256:"), digest)
        XCTAssertEqual(digest.count, 15, digest)
        XCTAssertNotEqual(digest, IAP2SameDeviceActivator.networkDigest("CastLinkTest"))
        XCTAssertFalse(ErrorDigest.isSecretKey("network"))
    }

    // MARK: - 5d. 单会话内自动 A→B 重关联

    func testAutoReassociateFlapsOnceAfterDelayAndRefreshesIPOnRejoinAndRetries() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifiIP = AtomicBox<String?>("192.0.2.132")
        let localIP = AtomicBox<String?>("192.0.2.132")
        let realWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)

        let activator = IAP2SameDeviceActivator(
            transport: host,
            signer: StubAuthSigner(),
            localAddress: "192.0.2.132",
            wifi: realWiFi,
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                sessionStartTimeout: .seconds(20),
                controlConnectTimeout: .seconds(45),
                startSessionRetryDelays: [.seconds(3), .seconds(6), .seconds(9)],
                reassociateAfter: .milliseconds(2500),
                reassociateWaitTimeout: .seconds(1),
                reassociatePollInterval: .milliseconds(100)),
            currentWiFiAddress: { wifiIP.get() },
            currentLocalAddress: { localIP.get() },
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

        // 1. 0.1s 发出首次真实 0x4301。
        clock.advance(by: .milliseconds(100))
        let sawInitial = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawInitial)

        // 2. 2.5s 期间 en0 地址一直不变且无控制连接 → 先报 isReconnectingWiFi=true、再等 200ms、
        // 然后步 A 发出随机占位 SSID 与随机密码的 0x4301。
        let beforePre = clock.scheduledCount
        let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
        XCTAssertTrue(watched25)
        let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
        XCTAssertTrue(preDelayArmed)
        let beforeDisassoc = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)
        let messagesAfterA = await host.receivedStartSessions()
        XCTAssertEqual(messagesAfterA.count, 2)
        let placeholderSSID = try extractWiFiSSID(from: messagesAfterA[1])
        let placeholderPass = try extractWiFiPassword(from: messagesAfterA[1])
        XCTAssertTrue(placeholderSSID.hasPrefix("CastLink-"), placeholderSSID)
        XCTAssertEqual(placeholderSSID.count, 17, "CastLink- + 8 位随机十六进制")
        XCTAssertNotEqual(placeholderSSID, "Home-5G")
        XCTAssertEqual(placeholderPass.count, 16, "随机 16 位十六进制占位密码")
        XCTAssertNotEqual(placeholderPass, "00000000")
        XCTAssertNotEqual(placeholderPass, "realpass123")

        // 3. 200 ms 后 en0 地址消失 → 立刻结束等待并执行步 B（真名真密码）。
        let waitPoll1 = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
        XCTAssertTrue(waitPoll1)
        let beforePoll2 = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let waitPoll2 = await waitForNewTimer(.milliseconds(100), on: clock, after: beforePoll2)
        XCTAssertTrue(waitPoll2)
        wifiIP.set(nil)
        localIP.set(nil)
        clock.advance(by: .milliseconds(100))

        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disconnected"
            })

        let messagesAfterB = await host.receivedStartSessions()
        XCTAssertEqual(messagesAfterB.count, 3)
        XCTAssertEqual(try extractWiFiSSID(from: messagesAfterB[2]), "Home-5G")
        XCTAssertEqual(try extractAddress(from: messagesAfterB[2]), "192.0.2.132")

        // 4. 重连后 DHCP 换了新 IP 10.0.0.200 → 3 秒后的重发应携带新 IP，且不会再次触发重关联。
        wifiIP.set("10.0.0.200")
        localIP.set("10.0.0.200")
        clock.advance(by: .seconds(3))
        let sawRetryWithNewIP = await waitUntil { await host.startSessionCount() >= 4 }
        XCTAssertTrue(sawRetryWithNewIP)
        let messagesAfterRetry = await host.receivedStartSessions()
        XCTAssertEqual(try extractWiFiSSID(from: messagesAfterRetry[3]), "Home-5G")
        XCTAssertEqual(try extractAddress(from: messagesAfterRetry[3]), "10.0.0.200")

        clock.advance(by: .seconds(10))
        let disassocNotes = notes.snapshot().filter {
            $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
        }
        XCTAssertEqual(disassocNotes.count, 1, "每通会话最多只触发一次自动重关联")
        await handle.deactivate()
    }

    func testAutoReassociateSkipsWhenControlAcceptedOrNotOnWiFiInitiallyOrNetworkChanging() async throws {
        let realWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            reassociateAfter: .milliseconds(2500))

        // 1. 正常秒连（200ms 内 controlAccepted）：绝不触发重关联。
        let clock1 = VirtualClock()
        let host1 = VirtualIAP2Host()
        let notes1 = NoteRecorder()
        let activator1 = IAP2SameDeviceActivator(
            transport: host1, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: realWiFi, clock: clock1, timings: timings,
            currentWiFiAddress: { "192.0.2.132" }, notes: notes1)
        let handle1 = try await activator1.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock1.advance(by: .milliseconds(100))
        let sent1 = await waitUntil { await host1.startSessionCount() == 1 }
        XCTAssertTrue(sent1)
        await handle1.notifyControlAccepted()
        for _ in 0..<6 {
            clock1.advance(by: .milliseconds(500))
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(notes1.snapshot().contains { $0.topic == "carplay.iap2.reassociate" })
        let count1 = await host1.startSessionCount()
        XCTAssertEqual(count1, 1)
        await handle1.deactivate()

        // 2. 发首帧时没有 Wi-Fi 地址、2 秒时才连上（系统正在自行连网）：绝不误踢。
        let clock2 = VirtualClock()
        let host2 = VirtualIAP2Host()
        let notes2 = NoteRecorder()
        let ip2 = AtomicBox<String?>(nil)
        let activator2 = IAP2SameDeviceActivator(
            transport: host2, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: realWiFi, clock: clock2, timings: timings,
            currentWiFiAddress: { ip2.get() }, notes: notes2)
        let handle2 = try await activator2.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock2.advance(by: .milliseconds(100))
        let sent2 = await waitUntil { await host2.startSessionCount() == 1 }
        XCTAssertTrue(sent2)
        let sawSkippedInitial = await waitUntil {
            notes2.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "skipped"
                    && $0["reason"] == "not_on_wifi_initially"
            }
        }
        XCTAssertTrue(sawSkippedInitial)
        // 2 秒后系统自己连上拿到地址也不得补踢。
        ip2.set("192.0.2.132")
        for _ in 0..<5 {
            clock2.advance(by: .milliseconds(500))
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let msgs2 = await host2.receivedStartSessions()
        XCTAssertEqual(msgs2.count, 1)
        XCTAssertEqual(try extractWiFiSSID(from: msgs2[0]), "Home-5G")
        await handle2.deactivate()

        // 3. 发首帧时有 Wi-Fi 地址，等待中途地址换成另一个非空 IP（系统切网或 DHCP 换址）：跳过踢断且不误判名称错。
        let clock3 = VirtualClock()
        let host3 = VirtualIAP2Host()
        let notes3 = NoteRecorder()
        let ip3 = AtomicBox<String?>("192.0.2.132")
        let activator3 = IAP2SameDeviceActivator(
            transport: host3, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: realWiFi, clock: clock3, timings: timings,
            currentWiFiAddress: { ip3.get() }, notes: notes3)
        let handle3 = try await activator3.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        let beforeFirst3 = clock3.scheduledCount
        clock3.advance(by: .milliseconds(100))
        let sent3 = await waitUntil { await host3.startSessionCount() == 1 }
        XCTAssertTrue(sent3)
        let pollArmed3 = await waitForNewTimer(.milliseconds(100), on: clock3, after: beforeFirst3)
        XCTAssertTrue(pollArmed3)
        let watched5 = await advanceScheduledSteps(
            5, of: .milliseconds(100), on: clock3, waitAfterLast: true)
        XCTAssertTrue(watched5)
        ip3.set("10.0.0.200")
        clock3.advance(by: .milliseconds(100))
        let sawSkippedChanging = await waitUntil {
            notes3.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "skipped"
                    && $0["reason"] == "network_changing"
            }
        }
        XCTAssertTrue(sawSkippedChanging)
        XCTAssertNil(handle3.endingBeforeFirstPicture)
        let msgs3 = await host3.receivedStartSessions()
        XCTAssertEqual(msgs3.count, 1)
        await handle3.deactivate()
    }

    func testAutoReassociateAlwaysSendsRejoinEvenIfControlAcceptedMidFlap() async throws {
        // 步 A 发出后、等断开窗口里若控制连接恰好进来，仍必须发步 B 清占位网，绝不能把手机留在断网态。
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let realWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: realWiFi, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(2500),
                reassociateWaitTimeout: .seconds(5),
                reassociatePollInterval: .milliseconds(500)),
            currentWiFiAddress: { "192.0.2.132" }, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock.advance(by: .milliseconds(100))
        let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawFirst)
        let beforePre1 = clock.scheduledCount
        let watched5a = await advanceScheduledSteps(5, of: .milliseconds(500), on: clock)
        XCTAssertTrue(watched5a)
        let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre1)
        XCTAssertTrue(preDelayArmed)
        let beforeDisassoc = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)

        // 控制口在等断开期间进来 → 唤醒步 A 等待后必须立即补发步 B 真名 0x4301。
        let waitPollArmed = await waitForNewTimer(
            .milliseconds(500), on: clock, after: beforeDisassoc)
        XCTAssertTrue(waitPollArmed)
        await handle.notifyControlAccepted()
        clock.advance(by: .milliseconds(500))
        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin)
        let allMsgs = await host.receivedStartSessions()
        XCTAssertEqual(allMsgs.count, 3)
        XCTAssertEqual(try extractWiFiSSID(from: allMsgs[2]), "Home-5G")
        await handle.deactivate()
    }

    func testAutoReassociateSendsRejoinOnDeactivateDuringFlapWindow() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let realWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: realWiFi, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(2500),
                reassociateWaitTimeout: .seconds(5),
                reassociatePollInterval: .milliseconds(500)),
            currentWiFiAddress: { "192.0.2.132" }, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock.advance(by: .milliseconds(100))
        let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawFirst)
        let beforePre2 = clock.scheduledCount
        let watched5b = await advanceScheduledSteps(5, of: .milliseconds(500), on: clock)
        XCTAssertTrue(watched5b)
        let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre2)
        XCTAssertTrue(preDelayArmed)
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)

        // 在步 A 与步 B 的等待窗口内停投：deactivate 应尽力补发真名 0x4301 清掉占位网。
        await handle.deactivate()
        let allMsgs = await host.receivedStartSessions()
        XCTAssertEqual(allMsgs.count, 3)
        XCTAssertEqual(try extractWiFiSSID(from: allMsgs[2]), "Home-5G")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin_on_stop"
            })
    }

    func testAutoReassociateAnnouncesBeforePreDelayAndResetsOnAbortOrSendFailure() async throws {
        let realWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            reassociateAfter: .milliseconds(500),
            reassociatePreDisassociateDelay: .milliseconds(200),
            reassociateWaitTimeout: .milliseconds(500),
            reassociatePollInterval: .milliseconds(100))

        // 1. 先报 isReconnectingWiFi=true，200 ms 内不发占位名称，满 200 ms 后才发并置 hasReconnectedWiFi=true。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: realWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.0.2.132" }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            let beforePre = clock.scheduledCount
            let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched5)
            let sawAnnounce = await waitUntil {
                activities.latest() == SourceActivity(isReconnectingWiFi: true, hasAskedPhone: true)
            }
            XCTAssertTrue(sawAnnounce, "应先向外部报 isReconnectingWiFi=true")
            let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preDelayArmed, "先报后应挂上 200 ms 等待窗口")
            let countBeforePreDelay = await host.startSessionCount()
            XCTAssertEqual(countBeforePreDelay, 1, "200 ms 窗口未满前不得发出占位名称 0x4301")

            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil { await host.startSessionCount() == 2 }
            XCTAssertTrue(sawDisassoc)
            let sawHasReconnected = await waitUntil {
                activities.latest()
                    == SourceActivity(isReconnectingWiFi: true, hasReconnectedWiFi: true, hasAskedPhone: true)
            }
            XCTAssertTrue(sawHasReconnected)
            await handle.deactivate()
        }

        // 2. 200 ms 窗口内手机提前连入：立刻复位 isReconnectingWiFi=false，不发步 A，也不置 hasReconnectedWiFi。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let activities = ActivityRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: realWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.0.2.132" })
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched5)
            let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preDelayArmed)
            await handle.notifyControlAccepted()
            clock.advance(by: .milliseconds(200))
            let cleared = await waitUntil {
                activities.latest() == SourceActivity(hasAskedPhone: true)
            }
            XCTAssertTrue(cleared, "窗口内手机来连应复位 isReconnectingWiFi=false")
            let finalCount = await host.startSessionCount()
            XCTAssertEqual(finalCount, 1, "窗口内手机来连不得再发步 A 占位名称")
            await handle.deactivate()
        }

        // 3. 200 ms 窗口内网络自己变化：复位 isReconnectingWiFi=false，记 skipped(network_changing)，不发步 A。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let ip = AtomicBox<String?>("192.0.2.132")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: realWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { ip.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched5)
            let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preDelayArmed)
            ip.set(nil)
            clock.advance(by: .milliseconds(200))
            let skipped = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "skipped"
                        && $0["reason"] == "network_changing"
                }
            }
            XCTAssertTrue(skipped)
            let cleared = await waitUntil {
                activities.latest() == SourceActivity(hasAskedPhone: true)
            }
            XCTAssertTrue(cleared, "窗口内换网跳过应复位 isReconnectingWiFi=false")
            let finalCount = await host.startSessionCount()
            XCTAssertEqual(finalCount, 1)
            await handle.deactivate()
        }

        // 4. 200 ms 后发步 A 失败（transport.send 抛错）：必须复位 isReconnectingWiFi=false，绝不卡死在 true。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: realWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.0.2.132" }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched5)
            let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preDelayArmed)
            await host.setFailNextSend(true)
            clock.advance(by: .milliseconds(200))
            let sawSendFailed = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.send_failed" }
            }
            XCTAssertTrue(sawSendFailed)
            let cleared = await waitUntil {
                activities.latest()?.isReconnectingWiFi == false
            }
            XCTAssertTrue(cleared, "发步 A 失败后必须报回 isReconnectingWiFi=false")
        }
    }

    func testControlAcceptedDuringStepASendDoesNotFlipIsReconnectingWiFiBackToTrue() async throws {
        // 步 A sendAll 挂起期间若 notifyControlAccepted 已放行 SinkGate，
        // sendAll 返回后绝不得再把 isReconnectingWiFi 翻回 true，同时步 B 真名 0x4301 仍必须发出。
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activities = ActivityRecorder()
        let realWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "realpass123", channel: 36)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: realWiFi, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(500),
                reassociatePreDisassociateDelay: .milliseconds(200),
                reassociateWaitTimeout: .milliseconds(500),
                reassociatePollInterval: .milliseconds(100)),
            currentWiFiAddress: { "192.0.2.132" }, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        await handle.observeActivity { activities.append($0) }
        clock.advance(by: .milliseconds(100))
        let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawFirst)

        let beforePre = clock.scheduledCount
        let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
        XCTAssertTrue(watched5)
        let preDelayArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
        XCTAssertTrue(preDelayArmed)
        await host.setOnNextSend {
            await handle.notifyControlAccepted()
        }
        clock.advance(by: .milliseconds(200))

        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin, "步 A 发完即使控制口中途进来也必须补发步 B")
        let allMsgs = await host.receivedStartSessions()
        XCTAssertEqual(allMsgs.count, 3)
        XCTAssertEqual(try extractWiFiSSID(from: allMsgs[2]), "Home-5G")

        // 统计 isReconnectingWiFi 的状态跃迁序列（去重相邻重复），绝不能出现 [true, false, true, ...]。
        // 打头的那个 false 是「请手机来连那一句发出去了」（`hasAskedPhone`）的那一下：那时还没开始重新连 Wi‑Fi。
        var transitions: [Bool] = []
        for flag in activities.snapshot().map(\.isReconnectingWiFi) {
            if transitions.last != flag { transitions.append(flag) }
        }
        XCTAssertEqual(
            transitions, [false, true, false],
            "步 A 发送期间已收到 controlAccepted，isReconnectingWiFi 不得二次翻回 true，实际序列: \(transitions)")
        XCTAssertEqual(activities.latest()?.hasReconnectedWiFi, true)
        await handle.deactivate()
    }

    func testDuplicateSYNPureACKAndFreshCarPlayAvailablePreserveAckAndPhaseAndUseCurrentAddress()
        throws
    {
        let signer = StubAuthSigner()
        var session = try makeIdentifiedSession(signer: signer)
        XCTAssertEqual(session.phase, .identified)

        // 1. 收到重复 SYN（如网络重传）：仅重回 ACK，不把已推进的 .identified 倒退回 .linked，不改 sessionID。
        let dupSYN = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn, sequence: 99, acknowledgement: 0x10, session: 0,
            payload: Data([1, 5, 8, 0, 7, 0xD0, 0, 0xFA, 3, 3, 9, 0, 1])
        ).encoded()
        let dupOut = session.receive(dupSYN, signer: signer)
        XCTAssertEqual(session.phase, .identified, "重复 SYN 不得令 phase 倒退")
        XCTAssertTrue(dupOut.events.isEmpty)
        XCTAssertEqual(dupOut.outboundFrames.count, 1)
        var ackDecoder = IAP2LinkDecoder()
        guard case .packet(let dupAckPacket)? = try ackDecoder.append(dupOut.outboundFrames[0]).first
        else { return XCTFail("expected ACK") }
        XCTAssertEqual(dupAckPacket.acknowledgement, 3, "重复 SYN 不应覆盖已确认的 seq=3")

        // 2. 收到空载荷纯 ACK（seq=0）或其他会话的包（session=7, seq=88）：不污染 acknowledgement。
        let emptyAck = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: 0, acknowledgement: 0x12, session: 0
        ).encoded()
        let foreignSession = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: 88, acknowledgement: 0x12, session: 7,
            payload: Data([0x01, 0x02])
        ).encoded()
        XCTAssertTrue(session.receive(emptyAck, signer: signer).outboundFrames.isEmpty)
        XCTAssertTrue(session.receive(foreignSession, signer: signer).outboundFrames.isEmpty)

        // 3. 收到新 0x4300（seq=4）并传入 DHCP 更新后的新本机地址：出站 0x4301 携带新地址且 ack=4。
        let availPacket = try makeHostPacket(
            seq: 4, session: 1, msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable))
        let availOut = session.receive(availPacket, signer: signer, localAddress: "10.0.0.211")
        XCTAssertEqual(session.phase, .sessionRequested)
        XCTAssertEqual(availOut.outboundFrames.count, 2)  // ACK + 0x4301
        var dec2 = IAP2LinkDecoder()
        guard case .packet(let startPacket)? = try dec2.append(availOut.outboundFrames[1]).first
        else { return XCTFail("expected 0x4301 packet") }
        XCTAssertEqual(startPacket.acknowledgement, 4)
        let startMsg = try IAP2ControlMessage.decode(startPacket.payload)
        XCTAssertEqual(startMsg.id, IAP2AccessoryMessages.startCarPlaySession)
        XCTAssertEqual(try extractAddress(from: startMsg), "10.0.0.211")
    }

    func testMarkControlLostReenables0x4300ResendAndRespectsMaxRoundsAndConnectedGuard() async throws {
        // 1. 纯状态机：markControlLost 后再次收到 0x4300 必须重发 0x4301；
        // markControlConnected 后再调 markControlLost 无效。
        let signer = StubAuthSigner()
        var session = try makeIdentifiedSession(signer: signer)
        let avail1 = session.receive(
            try makeHostPacket(
                seq: 4, session: 1,
                msg: IAP2ControlMessage(
                    id: IAP2AccessoryMessages.carPlayAvailable,
                    parameters: [IAP2ControlParam(id: 0, value: Data([0x00, 0x05, 0x00, 0x00, 0x01]))])),
            signer: signer)
        XCTAssertTrue(
            avail1.events.contains { if case .messageSent(id: 0x4301, _) = $0 { true } else { false } })

        session.markControlAccepted()
        let availWhileAccepted = session.receive(
            try makeHostPacket(
                seq: 5, session: 1,
                msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable)),
            signer: signer)
        XCTAssertFalse(
            availWhileAccepted.events.contains {
                if case .messageSent(id: 0x4301, _) = $0 { true } else { false }
            })

        session.markControlLost()
        let availAfterLost = session.receive(
            try makeHostPacket(
                seq: 6, session: 1,
                msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable)),
            signer: signer)
        XCTAssertTrue(
            availAfterLost.events.contains {
                if case .messageSent(id: 0x4301, _) = $0 { true } else { false }
            }, "markControlLost 后再次收到 0x4300 必须恢复重发 0x4301")

        // 2. 激活器（3 轮上限）：最多恢复 3 轮；已起流（notifyControlConnected）后不再恢复。
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                controlLostDebounce: .seconds(1),
                maxControlLostResumes: 3),
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock.advance(by: .milliseconds(100))
        let sawInitial = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawInitial)

        for round in 1...3 {
            await handle.notifyControlAccepted()
            await handle.notifyControlLost()
            clock.advance(by: .seconds(1))
            let expected = 1 + round
            let ok = await waitUntil { await host.startSessionCount() == expected }
            XCTAssertTrue(ok, "第 \(round) 轮早断应恢复重发")
        }
        // 第 4 轮超上限，不再恢复，并记 carplay.iap2.retries_exhausted rounds=3。
        await handle.notifyControlAccepted()
        await handle.notifyControlLost()
        clock.advance(by: .seconds(2))
        try? await Task.sleep(nanoseconds: 15_000_000)
        let countAfterCap = await host.startSessionCount()
        XCTAssertEqual(countAfterCap, 4, "超过 maxControlLostResumes(3) 后不得再恢复重发")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.retries_exhausted" && $0["rounds"] == "3"
            })
        await handle.deactivate()

        // 3. 已起流（notifyControlConnected）后控制口断开：
        // - 成功恢复起流后连续重连轮次清零（可承受多次间隔闪断）；
        // - 连续 3 轮都未恢复起流时，第 4 次断开记 reconnect_exhausted 并立即结束（不等第 4 个 30 秒）。
        let clock2 = VirtualClock()
        let host2 = VirtualIAP2Host()
        let notes2 = NoteRecorder()
        let activator2 = IAP2SameDeviceActivator(
            transport: host2, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            clock: clock2,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                controlLostDebounce: .seconds(1),
                maxControlLostResumes: 3,
                controlReconnectTimeout: .seconds(30)),
            notes: notes2)
        let handle2 = try await activator2.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock2.advance(by: .milliseconds(100))
        let sawInit2 = await waitUntil { await host2.startSessionCount() == 1 }
        XCTAssertTrue(sawInit2)
        await handle2.notifyControlAccepted()
        await handle2.notifyControlConnected()

        // 4 次独立恢复（每次都回连成功 notifyControlConnected → 计数清零，全部记 round=1）。
        for cycle in 1...4 {
            await handle2.notifyControlLost()
            clock2.advance(by: .seconds(1))
            let expected = 1 + cycle
            let ok = await waitUntil { await host2.startSessionCount() == expected }
            XCTAssertTrue(ok, "第 \(cycle) 次独立闪断恢复应清零后重新以 round=1 补发")
            await handle2.notifyControlAccepted()
            await handle2.notifyControlConnected()
        }

        // 连续 3 轮只接入但从未恢复起流（notifyControlConnected 未到）→ 第 4 次断开立即记 exhausted 并结束。
        for round in 1...3 {
            await handle2.notifyControlLost()
            clock2.advance(by: .seconds(1))
            let expected = 5 + round
            let ok = await waitUntil { await host2.startSessionCount() == expected }
            XCTAssertTrue(ok, "连续第 \(round) 轮未出画断开应补发 0x4301")
            await handle2.notifyControlAccepted()
        }
        await handle2.notifyControlLost()
        clock2.advance(by: .seconds(1))
        let sawExhausted = await waitUntil {
            notes2.snapshot().contains {
                $0.topic == "carplay.iap2.reconnect_exhausted" && $0["rounds"] == "3"
            }
        }
        XCTAssertTrue(sawExhausted)
        let countAfterReconnectCap = await host2.startSessionCount()
        XCTAssertEqual(countAfterReconnectCap, 8)
        let endedReason = await { () -> String? in
            for await event in handle2.events {
                if case .ended(let reason) = event { return reason }
            }
            return nil
        }()
        XCTAssertEqual(endedReason, "control_reconnect_timeout")
        await handle2.deactivate()
    }

    private func extractWiFiSSID(from msg: IAP2ControlMessage) throws -> String {
        let group1 = try XCTUnwrap(msg.parameters.first(where: { $0.id == 1 }))
        let sub = try IAP2ControlParam.decodeAll(group1.value)
        let raw = try XCTUnwrap(sub.first(where: { $0.id == 0 })?.value)
        let trimmed = raw.last == 0 ? Data(raw.dropLast()) : raw
        return String(decoding: trimmed, as: UTF8.self)
    }

    private func extractWiFiPassword(from msg: IAP2ControlMessage) throws -> String {
        let group1 = try XCTUnwrap(msg.parameters.first(where: { $0.id == 1 }))
        let sub = try IAP2ControlParam.decodeAll(group1.value)
        let raw = try XCTUnwrap(sub.first(where: { $0.id == 1 })?.value)
        let trimmed = raw.last == 0 ? Data(raw.dropLast()) : raw
        return String(decoding: trimmed, as: UTF8.self)
    }

    private func extractAddress(from msg: IAP2ControlMessage) throws -> String {
        let group0 = try XCTUnwrap(msg.parameters.first(where: { $0.id == 0 }))
        let sub = try IAP2ControlParam.decodeAll(group0.value)
        let raw = try XCTUnwrap(sub.first(where: { $0.id == 0 })?.value)
        let trimmed = raw.last == 0 ? Data(raw.dropLast()) : raw
        return String(decoding: trimmed, as: UTF8.self)
    }

    // MARK: - 6. 端到端集成：IAP2SameDeviceActivator + CarPlaySameDeviceSource + VirtualCarPlayPhone

    func testFullStackIAP2ActivatorWithSameDeviceSourceAndVirtualPhone() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let host = VirtualIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-e2e".utf8)
        let wifi = try IAP2WiFiParameters(ssid: "CarAP", password: "password123", channel: 36)

        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "192.168.43.2",
            wifi: wifi, clock: clock)

        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-E2E",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource(
            identityStore: ReadyIdentityStore(),
            activator: activator,
            config: config)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.receivedStartSession() != nil }
        XCTAssertTrue(requested, "全栈启动后应跑通 iAP2 握手并发出 0x4301")

        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 55)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])

        var videoFrames: [VideoFrame] = []
        for await frame in frames {
            if case .video(let video) = frame {
                videoFrames.append(video)
                if videoFrames.count == 1 { break }
            }
        }
        // 开流时那份参数集不单独成帧；接收端交出的关键帧带着它（下游解码器重建后的第一帧得能从头解）。
        XCTAssertEqual(videoFrames[0].annexB, startCode + sps + startCode + pps + idr)
        XCTAssertTrue(videoFrames[0].keyframe)

        await source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.25, y: 0.75))))
        let gotTouch = await phone.commands.waitForCount(1)
        XCTAssertTrue(gotTouch)

        await source.stop()
        let hostStopped = await host.stopCount()
        XCTAssertEqual(hostStopped, 1)
    }

    func testEndingBeforeFirstPictureCoversAllFiveCasesAndUnknownReturnsNil() async throws {
        // 1. 静态映射矩阵：确保按结束代号归的全部 ContentSourceEnding 都有唯一路径可命中，其余返回 nil。
        let cases: [(String, Bool, Bool, Bool, Bool, Bool, Bool, ContentSourceEnding?)] = [
            ("control_connect_timeout", true, true, true, false, false, false, .phoneDidNotConnect),
            ("control_connect_timeout", true, true, true, false, true, false, .wifiCredentialsFailed),
            ("control_connect_timeout", true, true, true, false, false, true, .phoneDidNotConnectOnHotspot),
            ("control_connect_timeout", true, true, true, true, false, false, .stalledAfterPhoneConnected),
            ("control_connect_timeout", true, true, true, true, true, false, .stalledAfterPhoneConnected),
            ("wifi_name_mismatch", true, true, true, false, true, false, .wifiNameMismatch),
            ("wifi_rejoin_timeout", true, true, true, false, true, false, .wifiCredentialsFailed),
            ("wifi_switch_timeout", true, true, true, false, true, false, .wifiCredentialsFailed),
            ("wifi_rejoin_timeout_on_car_wifi", true, true, true, false, true, false, .wifiRejoinTimedOut),
            (
                "wifi_rejoin_timeout_on_same_car_wifi", true, true, true, false, true, false,
                .wifiRejoinedWithoutConnection
            ),
            ("session_start_timeout", true, true, true, false, false, false, .carPlayNotOffered),
            // 手机的控制连接已经接入过（上一个内容源请来的那一条）：不是「没提供车载界面」。
            ("session_start_timeout", true, true, true, true, false, false, .stalledAfterPhoneConnected),
            ("session_start_timeout", false, false, false, false, false, false, .accessoryLinkNotOpened),
            ("session_start_timeout", true, false, false, false, false, false, .identityRejected),
            ("auth_rejected", true, false, false, false, false, false, .identityRejected),
            ("signer.certificate_chain", true, false, false, false, false, false, .identityRejected),
            ("signer.sign", true, false, false, false, false, false, .identityRejected),
            ("id_rejected", true, true, false, false, false, false, nil),
            ("link_reset", true, true, true, false, false, false, nil),
            ("malformed.link_decode", true, false, false, false, false, false, nil),
            ("transport_closed", true, true, true, false, false, false, nil),
            ("session_start_timeout", true, true, false, false, false, false, nil),
        ]
        var seen = Set<ContentSourceEnding>()
        for (reason, linked, auth, identified, accepted, hasWiFi, hotspot, expected) in cases {
            let got = CarPlaySameDeviceSource.classifyEnding(
                reason: reason, linked: linked, authenticated: auth, identified: identified,
                controlAccepted: accepted, hasWiFiCredentials: hasWiFi, usesPersonalHotspot: hotspot)
            XCTAssertEqual(got, expected, "reason=\(reason)")
            if let got { seen.insert(got) }
        }
        // 另三项（没有本机地址、没有配件身份、配件身份这一刻读不出来）是 `start` 抛错时由那个错误说的，不走
        // 「按结束代号归」这条路（`CarPlaySameDeviceError.endingBeforeFirstPicture`）。
        let saidByStartErrors: Set<ContentSourceEnding> = [
            .phoneHasNoLocalNetwork, .identityMissing, .identityUnreadable,
        ]
        XCTAssertEqual(
            seen, Set(ContentSourceEnding.allCases).subtracting(saidByStartErrors),
            "按结束代号归的全部 ContentSourceEnding 必须都可被翻出")

        // 2. 端到端穿过 any ProjectionSource：45s 控制连接超时（未接控制口）→ 帧流结束前/后与 stop 后均答 phoneDidNotConnect。
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ReadyIdentityStore(),
            transport: host,
            signer: StubAuthSigner(),
            localAddress: "192.168.43.2",
            wifi: nil,
            clock: clock,
            config: CarPlaySameDeviceConfig(deviceName: "CastLink-Ending"))
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        let anySource: any ProjectionSource = source

        let frames = try await anySource.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await host.receivedStartSession() != nil }
        XCTAssertTrue(requested)

        clock.advance(by: .seconds(45))
        for await _ in frames {}

        let beforeStop = await anySource.endingBeforeFirstPicture()
        XCTAssertEqual(beforeStop, .phoneDidNotConnect)
        await anySource.stop()
        let afterStop = await anySource.endingBeforeFirstPicture()
        XCTAssertEqual(afterStop, .phoneDidNotConnect)

        // 3. 识别完成但手机一直不发 0x4300 → 20s 超时答 carPlayNotOffered。
        let stallNotes = NoteRecorder()
        let stallEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: stallNotes)
        let stallHost = VirtualIAP2Host(stallBeforeCarPlayAvailable: true)
        let stallSource = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ReadyIdentityStore(),
            transport: stallHost,
            signer: StubAuthSigner(),
            localAddress: "192.168.43.2",
            wifi: nil,
            clock: clock,
            config: CarPlaySameDeviceConfig(deviceName: "CastLink-CarPlayNotOffered"),
            notes: stallNotes)
        let stallFrames = try await stallSource.start(prefer: .hd1080p30, env: stallEnv)
        clock.advance(by: .milliseconds(100))
        let reachedIdentified = await waitUntil {
            stallNotes.snapshot().contains { $0.topic == "carplay.iap2.identified" }
        }
        XCTAssertTrue(reachedIdentified)
        clock.advance(by: .seconds(20))
        for await _ in stallFrames {}
        let offeredEnding = await stallSource.endingBeforeFirstPicture()
        XCTAssertEqual(offeredEnding, .carPlayNotOffered)
        await stallSource.stop()

        // 4. 手机已连上控制口（accepted=1）但 45s 内未完成验证/出画面 → 答 stalledAfterPhoneConnected。
        let acceptedNotes = NoteRecorder()
        let acceptedFabric = InMemoryFabric()
        let acceptedEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: acceptedFabric, notes: acceptedNotes)
        let acceptedHost = VirtualIAP2Host()
        let acceptedConfig = CarPlaySameDeviceConfig(deviceName: "CastLink-AcceptedStall")
        let acceptedSource = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ReadyIdentityStore(),
            transport: acceptedHost,
            signer: StubAuthSigner(),
            localAddress: "192.168.43.2",
            wifi: nil,
            clock: clock,
            config: acceptedConfig,
            notes: acceptedNotes)
        let acceptedFrames = try await acceptedSource.start(prefer: .hd1080p30, env: acceptedEnv)
        clock.advance(by: .milliseconds(100))
        let acceptedRequested = await waitUntil { await acceptedHost.receivedStartSession() != nil }
        XCTAssertTrue(acceptedRequested)
        let client = try await acceptedFabric.connect(to: acceptedConfig.controlEndpoint)
        let sawRetriesStopped = await waitUntil {
            acceptedNotes.snapshot().contains { $0.topic == "carplay.iap2.retries_stopped" }
        }
        XCTAssertTrue(sawRetriesStopped)
        clock.advance(by: .seconds(45))
        for await _ in acceptedFrames {}
        let stalledEnding = await acceptedSource.endingBeforeFirstPicture()
        XCTAssertEqual(stalledEnding, .stalledAfterPhoneConnected)
        await client.close()
        await acceptedSource.stop()
    }

    func testWiFiNameMismatchTimingAndLegitimateSwitchRecovery() async throws {
        // 1. 名称错位时序：发带 Wi‑Fi 的 0x4301 后 300 ms en0 掉空 → 立刻置 isReconnectingWiFi=true
        // 压住 waitingForLink，满 8 s 仍为 nil 且未接控制口 → 当场报 wifiNameMismatch（不等 45 s）。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.2")
            let wifi = try IAP2WiFiParameters(ssid: "Home-5G", password: "secret123", channel: 36)
            let timings = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(2500),
                reassociatePollInterval: .milliseconds(100),
                wifiMismatchWindow: .milliseconds(1500),
                wifiMismatchConfirmDelay: .seconds(8))
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            // 前 200 ms en0 仍在，第 300 ms 掉空（实测约 317–318 ms）。
            let preDrop = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            let beforeMismatch = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))

            let sawBusy = await waitUntil { activities.latest()?.isReconnectingWiFi == true }
            XCTAssertTrue(sawBusy, "en0 掉空后应立刻置 isReconnectingWiFi=true 压住等待网络提示")
            let mismatchTimerArmed = await waitForNewTimer(
                .seconds(8), on: clock, after: beforeMismatch)
            XCTAssertTrue(mismatchTimerArmed, "应挂上 8 秒复核宽限窗定时器")
            XCTAssertNil(handle.endingBeforeFirstPicture, "宽限窗未满前不得提前判错")

            // 过 4 秒（t=4.3 s）和 6 秒（t=6.3 s）仍未满 8 秒宽限窗：en0 == nil 跳过 3 s / 6 s 空发，保持不判错。
            clock.advance(by: .seconds(4))
            XCTAssertNil(handle.endingBeforeFirstPicture)

            clock.advance(by: .seconds(2))
            XCTAssertNil(handle.endingBeforeFirstPicture)

            // 再过 2 秒（满 8 秒宽限窗，t=8.3 s）仍为 nil → 当场收场报 wifiNameMismatch，且收场前不把 isReconnectingWiFi 翻回 false。
            clock.advance(by: .seconds(2))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiNameMismatch }
            XCTAssertTrue(ended, "满 8 秒宽限窗 en0 仍为空应收场报 wifiNameMismatch")
            XCTAssertEqual(
                activities.latest()?.isReconnectingWiFi, true,
                "收场前不得翻回 false 触发 waitingForLink 闪跳")
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_name_mismatch" && $0["droppedAfterMs"] == "300"
                })
            let msgCount = await host.startSessionCount()
            XCTAssertEqual(msgCount, 1, "en0 == nil 期间仅发首帧（跳过 3s/6s 空发），且不得发步 A 占位网")
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                })
        }

        // 2. 合法 Wi‑Fi A → 可达 Wi‑Fi B 切换：300 ms 掉空，4.6 s 拿到新网 IP → 不误判，
        // 放开 isReconnectingWiFi=false 并允许控制连接正常接上。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.0.2.132")
            let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
            let timings = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(2500),
                reassociatePollInterval: .milliseconds(100),
                wifiMismatchWindow: .milliseconds(1500),
                wifiMismatchConfirmDelay: .seconds(8))
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            let preDrop2 = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop2)
            let beforeMismatch2 = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))

            let sawBusy = await waitUntil { activities.latest()?.isReconnectingWiFi == true }
            XCTAssertTrue(sawBusy)
            let mismatchTimerArmed = await waitForNewTimer(
                .seconds(8), on: clock, after: beforeMismatch2)
            XCTAssertTrue(mismatchTimerArmed)

            // 4.5 秒后连上目标 Wi‑Fi 拿到新 IP，下一个 100 ms 轮询立即可见。
            let beforeReturnAdvance = clock.scheduledCount
            clock.advance(by: .milliseconds(4500))
            let parkedReturn = await waitForNewTimer(
                .milliseconds(100), on: clock, after: beforeReturnAdvance)
            XCTAssertTrue(parkedReturn)
            wifiIP.set("192.168.43.230")
            clock.advance(by: .milliseconds(100))

            let cleared = await waitUntil { activities.latest()?.isReconnectingWiFi == false }
            XCTAssertTrue(cleared, "合法切网拿到新 IP 后应清除 isReconnectingWiFi")
            XCTAssertNil(handle.endingBeforeFirstPicture)
            let sawSkipped = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "skipped"
                        && $0["reason"] == "network_changing"
                }
            }
            XCTAssertTrue(sawSkipped)
            await handle.notifyControlAccepted()
            clock.advance(by: .seconds(20))
            XCTAssertNil(handle.endingBeforeFirstPicture)
            await handle.deactivate()
        }
    }

    func testWiFiRejoinTimeoutAndHotspotEnding() async throws {
        // 1. 密码不对时序：名称对、密码空或错 → 2.5 s 走自动重关联，步 A 400 ms 后 en0 掉空，
        // 步 B 发出后 en0 持续 15 s 不回来 → 全程保持 isReconnectingWiFi=true（过了 5 s 也不翻 false），
        // 满 15 s 当场报 wifiCredentialsFailed（不等 45 s）。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.2")
            let openWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "", channel: 36)
            let timings = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(2500),
                reassociatePreDisassociateDelay: .milliseconds(200),
                reassociateWaitTimeout: .seconds(1),
                reassociatePollInterval: .milliseconds(100),
                reassociateSettleTimeout: .seconds(5),
                reassociateRejoinTimeout: .seconds(15))
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: openWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            // 2.5 s 期间 en0 不变 → 进 pre-delay → 发步 A。
            let beforePre = clock.scheduledCount
            let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched25)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                }
            }
            XCTAssertTrue(sawDisassoc)

            // 400 ms 后 en0 断开 → 发步 B。
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let waited3 = await advanceScheduledSteps(
                3, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(waited3)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)

            // 步 B 后过 6 秒（已超过 5 s settleTimeout）：因 en0 仍空，isReconnectingWiFi 必须仍为 true。
            let rejoinTimerArmed = await waitForNewTimer(
                .seconds(15), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinTimerArmed, "步 B 发出后应挂上 15 秒重连超时")
            clock.advance(by: .seconds(6))
            try? await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertEqual(
                activities.latest()?.isReconnectingWiFi, true,
                "en0 仍未回来时满 5 s 不得复位 isReconnectingWiFi，否则编排器会切去 waitingForLink")
            XCTAssertNil(handle.endingBeforeFirstPicture)

            // 再过 9 秒（满 15 秒）：当场以 wifiCredentialsFailed 收场，且收场前不翻回 false。
            clock.advance(by: .seconds(9))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiCredentialsFailed }
            XCTAssertTrue(ended, "步 B 后 15 s en0 仍不回来应报 wifiCredentialsFailed")
            XCTAssertEqual(activities.latest()?.isReconnectingWiFi, true)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_rejoin_timeout" && $0["wifiBack"] == "0"
                        && $0["secured"] == "0"
                })
        }

        // 2. 名称对、步 B 后 en0 1 秒内回来，但系统始终不来连 → 15 s 同样报 wifiCredentialsFailed（wifiBack=1）。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.2")
            let securedWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "wrongpass1", channel: 36)
            let timings = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(500),
                reassociatePreDisassociateDelay: .milliseconds(200),
                reassociateWaitTimeout: .seconds(1),
                reassociatePollInterval: .milliseconds(100),
                reassociateSettleTimeout: .seconds(5),
                reassociateRejoinTimeout: .seconds(15))
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: securedWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched5)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let discPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisc)
            XCTAssertTrue(discPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)

            let returnPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
            XCTAssertTrue(returnPoll)
            let beforeSettle = clock.scheduledCount
            wifiIP.set("192.168.43.2")
            clock.advance(by: .milliseconds(100))
            let settleArmed = await waitForNewTimer(.seconds(5), on: clock, after: beforeSettle)
            XCTAssertTrue(settleArmed, "en0 回来后应正常挂上 5 s 收口")
            clock.advance(by: .seconds(5))
            let settled = await waitUntil { activities.latest()?.isReconnectingWiFi == false }
            XCTAssertTrue(settled)

            clock.advance(by: .seconds(10))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiCredentialsFailed }
            XCTAssertTrue(ended, "名称对但步 B 后 15 s 系统仍未连入应报 wifiCredentialsFailed")
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_rejoin_timeout" && $0["wifiBack"] == "1"
                        && $0["secured"] == "1"
                })
        }

        // 3. 个人热点模式（wifi=0 address=hotspot）未连入 → 归 phoneDidNotConnectOnHotspot。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "172.20.10.1",
                wifi: nil, clock: clock, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            clock.advance(by: .seconds(45))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .phoneDidNotConnectOnHotspot }
            XCTAssertTrue(ended, "个人热点模式超时应单独归为 phoneDidNotConnectOnHotspot")
        }
    }

    /// 蓝牙一键开投（`joinsWiFiFirst == true`）：关闭 8.5 s 错名与 15 s 重连两条早判，
    /// 「不带凭据、只请手机来连」的那一次试投：`0x4301` 里带的是试投用的那一组（名称是
    /// 固定词、密码空）；发出去的那一下活动里 `hasAskedPhone` 置上（控制器从这一下起给它掐 3 秒）；之后等多久都
    /// 不重新连 Wi‑Fi——重发的也还是同一组，不换真名、不踢网。
    func testAProbeWithoutCredentialsSaysWhenItAskedAndNeverTouchesWiFi() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activities = ActivityRecorder()
        XCTAssertEqual(IAP2WiFiParameters.probeNetworkName, "CastLink")
        let probe = try XCTUnwrap(IAP2WiFiParameters.probe())
        XCTAssertEqual(
            probe, try IAP2WiFiParameters(ssid: "CastLink", password: "", channel: 36, securityType: 0),
            "名称是固定词、密码空、安全类型 0、信道照旧 36")
        XCTAssertEqual(IAP2WiFiParameters.probe(channel: 161)?.channel, 161)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: false, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)
        XCTAssertNil(timings.reassociateAfter, "不自动重关联")
        XCTAssertNil(timings.reassociateAfterOnNetworkChange)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: probe, clock: clock, timings: timings,
            currentWiFiAddress: { "192.168.43.65" }, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        await handle.observeActivity(deliverIdle: true) { activities.append($0) }
        XCTAssertEqual(activities.latest(), .idle, "还没发出去")
        clock.advance(by: .milliseconds(100))
        let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawFirst)
        let asked = await waitUntil { activities.latest() == SourceActivity(hasAskedPhone: true) }
        XCTAssertTrue(asked, "请手机来连的那一句发出去了：活动里说一声")
        // 那一笔记录排在活动那一下之后写：等到它再看。
        let noted = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(noted)
        let requested = notes.snapshot().first { $0.topic == "carplay.iap2.session_requested" }
        XCTAssertEqual(requested?["wifi"], "1")
        XCTAssertEqual(requested?["secured"], "0")
        XCTAssertEqual(requested?["address"], "loopback")

        // 等上 30 秒（一秒一拍）：不重新连 Wi‑Fi。
        for _ in 0..<30 {
            clock.advance(by: .seconds(1))
            for _ in 0..<20 { await Task.yield() }
        }
        XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.reassociate" })
        XCTAssertEqual(
            activities.snapshot().filter { $0.isReconnectingWiFi || $0.hasReconnectedWiFi }, [],
            "活动里从头到尾没说过在重新连 Wi‑Fi")
        let sent = await host.receivedStartSessions()
        XCTAssertFalse(sent.isEmpty)
        for message in sent {
            XCTAssertEqual(try extractWiFiSSID(from: message), "CastLink", "重发的也还是试投那一组")
            XCTAssertEqual(try extractWiFiPassword(from: message), "")
        }
        await handle.deactivate()
    }

    /// 并把 `0x4301` 重发点拉长到 3/6/9/14/20 s；普通投屏（`false`）保持现行默认值一字不变。
    func testBluetoothJoinWiFiFirstTimingsAvoidEarlyCutoffAndKeepRetrying() async throws {
        // 1. 静态契约：四组组合各自落位。
        let normalAuto = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false)
        XCTAssertEqual(normalAuto, IAP2SameDeviceActivator.Timings(reassociateAfter: .milliseconds(2500)))
        let normalNoAuto = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: false, joinsWiFiFirst: false)
        XCTAssertEqual(normalNoAuto, IAP2SameDeviceActivator.Timings(reassociateAfter: nil))

        let bleAuto = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: true)
        XCTAssertEqual(
            bleAuto.startSessionRetryDelays,
            [.seconds(3), .seconds(6), .seconds(9), .seconds(14), .seconds(20)])
        XCTAssertEqual(bleAuto.reassociateAfter, .seconds(8))
        XCTAssertNil(bleAuto.reassociateAfterOnNetworkChange)
        XCTAssertNil(bleAuto.wifiMismatchWindow)
        XCTAssertNil(bleAuto.reassociateRejoinTimeout)

        let bleNoAuto = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: false, joinsWiFiFirst: true)
        XCTAssertEqual(bleNoAuto.startSessionRetryDelays, bleAuto.startSessionRetryDelays)
        XCTAssertNil(bleNoAuto.reassociateAfter)
        XCTAssertNil(bleNoAuto.reassociateAfterOnNetworkChange)
        XCTAssertNil(bleNoAuto.wifiMismatchWindow)
        XCTAssertNil(bleNoAuto.reassociateRejoinTimeout)

        let carWiFi = try IAP2WiFiParameters(ssid: "CarHotspot_6967", password: "carpassword", channel: 36)

        // 2. 蜂窝起步（en0 == nil）：满 15 s 不打 wifi_rejoin_timeout，继续在 14 s / 20 s 补发 0x4301，22 s 连入仍成。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>(nil)
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            // 推进过 3/6/9/14 s 四次重发并在 15.5 s 核实未早判。
            for (step, expectedCount) in [
                (TimeSpan.seconds(3), 2), (.seconds(3), 3), (.seconds(3), 4), (.seconds(5), 5),
            ] {
                clock.advance(by: step)
                let reached = await waitUntil { await host.startSessionCount() == expectedCount }
                XCTAssertTrue(reached, "应按拉长后的时刻表发出第 \(expectedCount) 次 0x4301")
            }
            clock.advance(by: .milliseconds(1500))
            XCTAssertNil(handle.endingBeforeFirstPicture, "蜂窝起步满 15 s 不得早判拆通道")
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_rejoin_timeout" })

            // 第 20 s 发出第 5 次重发（合计 6 份 0x4301），第 22 s 连上车机热点接入控制口。
            clock.advance(by: .milliseconds(4500))
            let sawSixth = await waitUntil { await host.startSessionCount() == 6 }
            XCTAssertTrue(sawSixth, "第 20 s 应补发第 5 次重发 0x4301")
            clock.advance(by: .seconds(2))
            wifiIP.set("192.168.43.2")
            await handle.notifyControlAccepted()
            XCTAssertNil(handle.endingBeforeFirstPicture)
            await handle.deactivate()
        }

        // 3. 家网起步（en0 != nil）且 300 ms 后掉网切去车机热点：满 8.5 s 不打 wifi_name_mismatch、满 15 s 不早判，16 s 连入仍成。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.0.2.132")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            let preDrop = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))

            let sawDeferred = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "deferred"
                        && $0["reason"] == "network_changing"
                }
            }
            XCTAssertTrue(sawDeferred, "关掉错名观察窗后 en0 掉空应直接记 network_changing（等落到新网再说），不进错名早判")

            // 跨过 8.5 s 与 14 s 重发点并推进到 16 s（前面已推进 300 ms），逐点核实补发且全程不误杀。
            for (step, expectedCount) in [
                (TimeSpan.milliseconds(2700), 2), (.seconds(3), 3), (.seconds(3), 4), (.seconds(5), 5),
            ] {
                clock.advance(by: step)
                let reached = await waitUntil { await host.startSessionCount() == expectedCount }
                XCTAssertTrue(reached, "家网切网途中应按时刻表发出第 \(expectedCount) 次 0x4301")
            }
            clock.advance(by: .seconds(2))
            XCTAssertNil(handle.endingBeforeFirstPicture)
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_name_mismatch" })
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_rejoin_timeout" })

            wifiIP.set("192.168.43.230")
            await handle.notifyControlAccepted()
            XCTAssertNil(handle.endingBeforeFirstPicture)
            await handle.deactivate()
        }

        // 4. 起点已在车机热点上（IsCarPlay: N，2.5 s 仍未连入）：触发自动重关联刷新 IsCarPlay: Y，
        // 步 B 后重新排 3/6/9/14/20 s 重发且不挂 15 s rejoin 早判，17 s 连入仍成。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.2")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            // 8 s 期间 en0 停在原车机热点（跨过 3 s / 6 s 重发仍未连入）→ 走兜底自动重关联（步 A → 断网 → 步 B）。
            let beforePre = clock.scheduledCount
            let watched80 = await advanceScheduledSteps(80, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched80)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                }
            }
            XCTAssertTrue(sawDisassoc)

            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)
            let retryArmed = await waitForNewTimer(.seconds(3), on: clock, after: beforeRejoin)
            XCTAssertTrue(retryArmed, "步 B 发出后应重新挂起首轮 3 s 0x4301 重发定时器")

            // 步 B 后 en0 仍未回来、满 15 s 不得打 wifi_rejoin_timeout，且 3/6/9/14 s 四次重发照常发出。
            let countAtRejoin = await host.startSessionCount()
            for (step, added) in [
                (TimeSpan.seconds(3), 1), (.seconds(3), 2), (.seconds(3), 3), (.seconds(5), 4),
            ] {
                clock.advance(by: step)
                let reached = await waitUntil { await host.startSessionCount() == countAtRejoin + added }
                XCTAssertTrue(reached, "步 B 后应按 3/6/9/14 s 补发第 \(added) 次 0x4301")
            }
            clock.advance(by: .seconds(2))
            XCTAssertNil(handle.endingBeforeFirstPicture, "步 B 后满 15 s 不得早判拆通道")
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_rejoin_timeout" })

            // 第 17 s 连回热点并接入控制口，不误杀。
            clock.advance(by: .seconds(1))
            wifiIP.set("192.168.43.2")
            await handle.notifyControlAccepted()
            XCTAssertNil(handle.endingBeforeFirstPicture)
            await handle.deactivate()
        }
    }

    /// 蓝牙一键开投的常态是离线起投：发首帧那一刻手机还没连上车机热点（`en0 == nil`）。这时不踢；可也不能就此
    /// 不踢——手机连上车机热点之后控制连接一直不进来的（真机上见过：连上之后发了三遍 `0x4301` 都没有回应，
    /// 踢了一次才连入），从**连上那一刻**起等满 8 s 走兜底自动重关联（步 A → 断网 → 步 B），和起点已在车机热点
    /// 上的那一种一样。连上之后控制连接自己进来了的不踢。
    func testBluetoothJoinStartingOffWiFiStillFallsBackToReassociateOnceOnTheHotspot() async throws {
        let bleAuto = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: true)
        let carWiFi = try IAP2WiFiParameters(ssid: "CarHotspot_6967", password: "carpassword", channel: 36)
        let reassociate: @Sendable (NoteRecorder, String) -> [DiagnosticNote] = { notes, step in
            notes.snapshot().filter { $0.topic == "carplay.iap2.reassociate" && $0["step"] == step }
        }

        // 1. 连上之后 8 s 控制连接没进来：踢一次。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>(nil)
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let sawDeferred = await waitUntil {
                reassociate(notes, "deferred").contains { $0["reason"] == "not_on_wifi_initially" }
            }
            XCTAssertTrue(sawDeferred, "离线起投：这一下不踢，记成「等连上再说」")
            XCTAssertTrue(reassociate(notes, "skipped").isEmpty, "不是就此不踢")

            // 还没连上的那几秒：不踢。
            let offline = await advanceScheduledSteps(
                30, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline)
            XCTAssertTrue(reassociate(notes, "disassociate").isEmpty, "没连上车机热点之前不踢")

            // 手机连上车机热点；之后 8 s 控制连接没进来。
            wifiIP.set("192.168.43.2")
            let beforePre = clock.scheduledCount
            let watched = await advanceScheduledSteps(81, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed, "连上满 8 s：走兜底自动重关联")
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil { !reassociate(notes, "disassociate").isEmpty }
            XCTAssertTrue(sawDisassoc)
            XCTAssertEqual(reassociate(notes, "disassociate").count, 1)
            await handle.deactivate()
        }

        // 2. 连上之后 2 s 控制连接进来了：不踢。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>(nil)
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let sawDeferred = await waitUntil { !reassociate(notes, "deferred").isEmpty }
            XCTAssertTrue(sawDeferred)
            let offline = await advanceScheduledSteps(
                10, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline)
            wifiIP.set("192.168.43.2")
            let joined = await advanceScheduledSteps(
                20, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(joined)
            await handle.notifyControlAccepted()
            for _ in 0..<100 {
                clock.advance(by: .milliseconds(100))
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(reassociate(notes, "disassociate").isEmpty, "控制连接自己进来了：不踢")
            XCTAssertNil(handle.endingBeforeFirstPicture)
            await handle.deactivate()
        }

        // 3. 起头时手机连着别的 Wi‑Fi（家里的网），随后换到车机热点上：换网的那一下不踢、也不就此不踢，从落到
        //    车机热点的那一刻起等满 8 s 控制连接还没进来才踢。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.0.2.132")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let preDrop = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawDeferred = await waitUntil {
                reassociate(notes, "deferred").contains { $0["reason"] == "network_changing" }
            }
            XCTAssertTrue(sawDeferred)
            XCTAssertTrue(reassociate(notes, "skipped").isEmpty, "不是就此不踢")
            let between = await advanceScheduledSteps(
                20, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(between)
            XCTAssertTrue(reassociate(notes, "disassociate").isEmpty, "两张网之间的那几秒不踢")

            wifiIP.set("192.168.43.2")
            let beforePre = clock.scheduledCount
            let watched = await advanceScheduledSteps(81, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed, "落到车机热点满 8 s：走兜底自动重关联")
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil { !reassociate(notes, "disassociate").isEmpty }
            XCTAssertTrue(sawDisassoc)
            await handle.deactivate()
        }

        // 4. 还没连上就收场了（用户点了停止、连网到点）：之后手机才连上那张网的不踢——那一次已经不在了。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>(nil)
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let sawDeferred = await waitUntil { !reassociate(notes, "deferred").isEmpty }
            XCTAssertTrue(sawDeferred)
            await handle.deactivate()
            wifiIP.set("192.168.43.2")
            for _ in 0..<100 {
                clock.advance(by: .milliseconds(100))
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(reassociate(notes, "disassociate").isEmpty, "收场之后不踢")
            let sent = await host.startSessionCount()
            XCTAssertEqual(sent, 1, "收场之后也不再发 0x4301")
        }

        // 5. 普通投屏（不是蓝牙一键开投）离线起投：照旧就此不踢。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>(nil)
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock,
                timings: .forSameDevice(autoReassociate: true, joinsWiFiFirst: false),
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let sawSkipped = await waitUntil {
                reassociate(notes, "skipped").contains { $0["reason"] == "not_on_wifi_initially" }
            }
            XCTAssertTrue(sawSkipped)
            XCTAssertTrue(reassociate(notes, "deferred").isEmpty)
            await handle.deactivate()
        }

        // 6. 起头时手机已经在一张 Wi‑Fi 上，掉了一下又落回同一个地址（没换成网、或者本来就在车机热点上闪了
        //    一下）：照样从落回的那一刻起等满 8 s，控制连接还没进来就踢——不是等一个「不一样的地址」等到头。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.2")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: bleAuto,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let preDrop = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawDeferred = await waitUntil {
                reassociate(notes, "deferred").contains { $0["reason"] == "network_changing" }
            }
            XCTAssertTrue(sawDeferred)
            let between = await advanceScheduledSteps(
                10, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(between)

            wifiIP.set("192.168.43.2")
            let beforePre = clock.scheduledCount
            let watched = await advanceScheduledSteps(81, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed, "落回原来那张网满 8 s：走兜底自动重关联")
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil { !reassociate(notes, "disassociate").isEmpty }
            XCTAssertTrue(sawDisassoc)
            await handle.deactivate()
        }
    }

    /// 上一遍在家网 `Home-5G` 投过、这一次手机已在
    /// 车机热点 `Car-AP`（`receiverIsOnCurrentWiFi == true`）——不做开投前 `prehold` 与 1.5 s 抢踢；2.5 s 无控制接入后
    /// 主动踢断重连，踢后等满 55 s 不在 15 s 早判：37.8 s 回网即补发 `0x4301`（`reassoc=returned`）并连入成功；
    /// 真满 55 s 未回网则报 `wifiRejoinTimedOut`（与密码错分开）；1.5 s 错名观察窗照旧。
    func testOnReceiversWiFiWaitsAcrossRetriesBeforeFallbackReassociate() async throws {
        let kv = InMemoryKeyValueStore()
        let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
        lastWiFi.remember(ssid: "Home-5G")
        let carWiFi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)

        XCTAssertEqual(timings.controlConnectTimeout, .seconds(65))
        XCTAssertEqual(timings.reassociateAfter, .milliseconds(2500))
        XCTAssertNil(timings.reassociateAfterOnNetworkChange)
        XCTAssertEqual(timings.wifiMismatchWindow, .milliseconds(1500))
        XCTAssertEqual(timings.reassociateRejoinTimeout, .seconds(55))
        XCTAssertTrue(timings.wasOnReceiversWiFi)

        // 1. 长断网完整时序：无 prehold、1.5 s 不抢踢 → 2.5 s 踢断 → en0 离线 37.8 s 跨越 15 s 与 30 s 均不早判 →
        // +37.8 s 回网立即补发 reassoc=returned 0x4301 → 手机接入成功。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.65")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            XCTAssertFalse(
                activator.expectsWiFiReassociateAtStart,
                "已在目标车机子网时不得触发开投前 cast.sink.prehold")
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            // 推进 1.5 s（原 mode=fast 时刻）：既不记 scheduled mode=fast，也不触发 disassociate。
            let watched15 = await advanceScheduledSteps(15, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched15)
            XCTAssertFalse(
                notes.snapshot().contains { $0.topic == "carplay.iap2.reassociate" },
                "1.5 s 时不得走 mode=fast 抢踢")

            // 满 2.5 s → 挂 200 ms pre-delay → 发步 A 占位断开 → 400 ms en0 掉空 → 发步 B rejoin。
            let beforePre = clock.scheduledCount
            let watched10 = await advanceScheduledSteps(10, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched10)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                }
            }
            XCTAssertTrue(sawDisassoc)

            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let waited3 = await advanceScheduledSteps(
                3, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(waited3)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)
            let rejoinTimerArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinTimerArmed, "已在车机子网踢断后重连超时应挂满 55 s")

            // 推进 37.7 s（跨越旧的 15 s 与 30 s 均不判失败，且全程保持 isReconnectingWiFi=true）。
            // 每次 100 ms 步进模拟 en0 持续断开，到 37.8 s 连回 Car-AP。
            // 最后一拍之后等轮询那只闹钟续上再往下走（`waitAfterLast`）：下面改了地址只拨一拍，闹钟还没续上
            // 的话那一拍就落空了（四路挤着跑时偶尔红在「久等后回网应立即补发」上）。
            let offlineSteps = await advanceScheduledSteps(
                377, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offlineSteps)
            XCTAssertNil(handle.endingBeforeFirstPicture, "踢断后 37.7 s 未回网不得提前判失败")
            XCTAssertEqual(activities.latest()?.isReconnectingWiFi, true)
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_rejoin_timeout" })

            // 第 37.8 s：en0 回到 Car-AP → 立即补发一包 reassoc=returned 0x4301 → 手机 0.3 s 后连入控制口。
            wifiIP.set("192.168.43.65")
            clock.advance(by: .milliseconds(100))
            let sawReturnedSend = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
                }
            }
            XCTAssertTrue(sawReturnedSend, "久等后回网应立即补发一包 0x4301 促手机连入")

            clock.advance(by: .milliseconds(300))
            await handle.notifyControlAccepted()
            XCTAssertNil(handle.endingBeforeFirstPicture)
            await handle.deactivate()
        }

        // 2. 踢断后满 55 s 仍未回网（en0 == nil，密码非空）：收场归 wifiRejoinTimedOut（与密码错分开），
        // 且收场前不把 isReconnectingWiFi 翻回 false。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.65")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            let beforePre = clock.scheduledCount
            let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched25)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let rejoinTimerArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinTimerArmed)

            // 满 40 s 不得收场；满 55 s 才以 wifiRejoinTimedOut 收场，且收场前全程不翻回 isReconnectingWiFi=false。
            clock.advance(by: .seconds(40))
            XCTAssertNil(handle.endingBeforeFirstPicture)
            clock.advance(by: .seconds(15))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiRejoinTimedOut }
            XCTAssertTrue(ended, "已在车机热点上主动踢断后满 55 s 未回网应报 wifiRejoinTimedOut 而非密码错")
            XCTAssertEqual(
                activities.latest()?.isReconnectingWiFi, true,
                "55 s 重连超时收场前不得把 isReconnectingWiFi 翻回 false（防首页闪出等待网络连接）")
        }

        // 2b. 车机热点踢断后已回到同一 /24 网段（wifiBack=1 carWiFi=1 sameSubnet=1），满 55 s 仍未连入：
        // 密码显然没错且手机已经回到热点上，应归 wifiRejoinedWithoutConnection（独立文案不支用户去系统设置重连热点），
        // 且收场不闪回 false。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.65")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched25)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let rejoinArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinArmed)

            // 53 s 后回到同一车机 /24 网段（192.168.43.70），但手机未在剩余 2 s 内连入。
            clock.advance(by: .seconds(53))
            wifiIP.set("192.168.43.70")
            clock.advance(by: .seconds(2))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiRejoinedWithoutConnection }
            XCTAssertTrue(ended, "已回到同一车机 /24 网段仍超时应归 wifiRejoinedWithoutConnection")
            XCTAssertEqual(activities.latest()?.isReconnectingWiFi, true)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_rejoin_timeout" && $0["wifiBack"] == "1"
                        && $0["carWiFi"] == "1" && $0["sameSubnet"] == "1"
                })
        }

        // 2c. 车机热点踢断后退回到不同 /24 网段（如家里网 sameSubnet=0），满 55 s 仍归 wifiCredentialsFailed。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.65")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched25)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let rejoinArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinArmed)

            clock.advance(by: .seconds(53))
            wifiIP.set("10.0.0.50")
            clock.advance(by: .seconds(2))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiCredentialsFailed }
            XCTAssertTrue(ended, "退回不同网段时仍应归 wifiCredentialsFailed")
        }

        // 2d. 踢断后 en0 晚于 1 秒（wait_timeout 后 0.3 s）才掉、38 s 回到同一车机热点：
        // watchAfterRejoin 在 5 s 收口窗内看到 en0 掉空必须转入等回网分支，5 s 不放开 isReconnectingWiFi，
        // 38 s 回网后立即补发 reassoc=returned 0x4301（总数 3 → 4）。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.65")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)
            let beforePre = clock.scheduledCount
            let watched25 = await advanceScheduledSteps(25, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched25)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)

            // 1.0 s 轮询期 en0 一直未掉 → 记 wait_timeout 并发步 B（此时 0x4301 共 3 包）。
            let beforeRejoin = clock.scheduledCount
            let waited10 = await advanceScheduledSteps(10, of: .milliseconds(100), on: clock)
            XCTAssertTrue(waited10)
            let sawWaitTimeoutAndRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "wait_timeout"
                }
                    && notes.snapshot().contains {
                        $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                    }
            }
            XCTAssertTrue(sawWaitTimeoutAndRejoin)
            let rejoinArmed = await waitForNewTimer(.seconds(55), on: clock, after: beforeRejoin)
            XCTAssertTrue(rejoinArmed)
            let countAtRejoin = await host.startSessionCount()
            XCTAssertEqual(countAtRejoin, 3)

            // 步 B 后 0.3 s en0 才掉空 → 必须转入等回网分支：6 s 后（超过 5 s settleTimeout）isReconnectingWiFi 仍为 true。
            let waited3 = await advanceScheduledSteps(3, of: .milliseconds(100), on: clock)
            XCTAssertTrue(waited3)
            wifiIP.set(nil)
            let waited60 = await advanceScheduledSteps(60, of: .milliseconds(100), on: clock)
            XCTAssertTrue(waited60)
            XCTAssertEqual(
                activities.latest()?.isReconnectingWiFi, true,
                "收口窗内看到 en0 晚掉后必须转入等回网，过 5 s 不得放开 isReconnectingWiFi")
            let countWhileOffline = await host.startSessionCount()
            XCTAssertEqual(countWhileOffline, 3, "离线期不空发 0x4301")

            // 离线满 38 s 后回到车机热点 → 立即补发 reassoc=returned 0x4301。
            let waited320 = await advanceScheduledSteps(
                320, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(waited320)
            wifiIP.set("192.168.43.65")
            clock.advance(by: .milliseconds(100))
            let sawReturned = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
                }
            }
            XCTAssertTrue(sawReturned, "en0 晚掉后久等回网仍须补发 reassoc=returned 0x4301")
            let countAfterReturn = await host.startSessionCount()
            XCTAssertEqual(countAfterReturn, 4)
            await handle.deactivate()
        }

        // 3. 同子网但名称真填错（300 ms en0 掉空）：1.5 s 错名观察窗仍照常判成 wifiNameMismatch、不发占位断开。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.65")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawFirst = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawFirst)

            let preDrop = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            let beforeMismatch = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let mismatchArmed = await waitForNewTimer(.seconds(8), on: clock, after: beforeMismatch)
            XCTAssertTrue(mismatchArmed)
            clock.advance(by: .seconds(8))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiNameMismatch }
            XCTAssertTrue(ended)
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                })
        }
    }

    func testFastAutoReassociateOnNetworkChangeAndNormalOnSameNetwork() async throws {
        let kv = InMemoryKeyValueStore()
        let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
        let homeWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "homepassword", channel: 36)
        let carAP = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let typo = try IAP2WiFiParameters(ssid: "Car-AP-Typo", password: "carpassword1", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            reassociateAfter: .milliseconds(2500),
            reassociateAfterOnNetworkChange: .milliseconds(1500),
            reassociatePreDisassociateDelay: .milliseconds(200),
            reassociatePollInterval: .milliseconds(100))

        // 1. 首次记录为空（first_network）：不短于 1500 ms 错名观察窗即触发重关联（不等 2500 ms）；控制接入后记 SHA-256 摘要，不存明文。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.0.2.132" }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)

            let beforePre = clock.scheduledCount
            let watched15 = await advanceScheduledSteps(15, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched15)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed, "首次报网应在 1500 ms 进入重关联预延迟，而非空等 2500 ms")
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                }
            }
            XCTAssertTrue(sawDisassoc)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "scheduled"
                        && $0["mode"] == "fast" && $0["reason"] == "first_network"
                        && $0["delayMs"] == "1500"
                })
            XCTAssertNil(lastWiFi.lastDigest(), "手机真正连入前不得提前写入已报网络摘要")
            await handle.notifyControlAccepted()
            XCTAssertTrue(lastWiFi.matches(ssid: "Home-5G"))
            let storedRaw = kv.data(forKey: CarPlayLastReportedWiFiStore.defaultKey)
                .flatMap { String(data: $0, encoding: .utf8) }
            XCTAssertNotNil(storedRaw)
            XCTAssertFalse(storedRaw?.contains("Home-5G") == true, "持久化只存 SHA-256 摘要，绝不落明文 SSID")
            await handle.deactivate()
        }

        // 2. 同一网络再投（Home-5G → Home-5G）：沿用常规 2500 ms 等待，1800 ms 时不得提前踢断。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.0.2.132" }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)

            let watched18 = await advanceScheduledSteps(18, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched18)
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                },
                "同网络 1800 ms 时不得触发重关联")
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["mode"] == "fast"
                })
            await handle.deactivate()
        }

        // 3. 换网首遍（Home-5G → Car-AP）：1500 ms 触发重关联并记 reason=network_changed，接入后刷新为 Car-AP。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carAP, clock: clock, timings: timings,
                currentWiFiAddress: { "192.168.43.230" }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)

            let beforePre = clock.scheduledCount
            let watched15 = await advanceScheduledSteps(15, of: .milliseconds(100), on: clock)
            XCTAssertTrue(watched15)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed, "换网首遍应在 1500 ms 触发重关联")
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                }
            }
            XCTAssertTrue(sawDisassoc)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "scheduled"
                        && $0["mode"] == "fast" && $0["reason"] == "network_changed"
                        && $0["delayMs"] == "1500"
                })
            await handle.notifyControlAccepted()
            XCTAssertTrue(lastWiFi.matches(ssid: "Car-AP"))
            await handle.deactivate()
        }

        // 4. 换网但名称写错（Car-AP → Car-AP-Typo）：即便调用方把快重关联设为 600 ms，也绝不截断 1500 ms 错名观察窗；
        // 分别验证掉线发生在 700 ms 与 1400 ms 时均判成 wifiNameMismatch（不抢跑步 A、不误报密码不对、不污染已记网络）。
        let shorterFastTimings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            reassociateAfter: .milliseconds(2500),
            reassociateAfterOnNetworkChange: .milliseconds(600),
            reassociatePreDisassociateDelay: .milliseconds(200),
            reassociatePollInterval: .milliseconds(100),
            wifiMismatchWindow: .milliseconds(1500))
        for dropAfterMs in [700, 1400] {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: typo, clock: clock, timings: shorterFastTimings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)

            let stepsBeforeDrop = (dropAfterMs / 100) - 1
            let preDrop = await advanceScheduledSteps(
                stepsBeforeDrop, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(preDrop)
            let beforeMismatch = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))

            let mismatchArmed = await waitForNewTimer(.seconds(8), on: clock, after: beforeMismatch)
            XCTAssertTrue(
                mismatchArmed,
                "换网名称写错在 \(dropAfterMs) ms 掉 en0 仍应进入 wifiNameMismatch，而非抢跑重关联误报密码不对")
            clock.advance(by: .seconds(8))
            let ended = await waitUntil { handle.endingBeforeFirstPicture == .wifiNameMismatch }
            XCTAssertTrue(ended)
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                },
                "\(dropAfterMs) ms 掉线时不得发出重关联步 A")
            XCTAssertTrue(lastWiFi.matches(ssid: "Car-AP"), "失败不得污染上一次成功连入的网络摘要")
        }

        // 5. 关闭自动重关联（reassociateAfter == nil）时，换网也不得触发重关联。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let disabled = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: nil,
                reassociateAfterOnNetworkChange: .milliseconds(600))
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: disabled,
                currentWiFiAddress: { "192.0.2.132" }, lastReportedWiFi: lastWiFi, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            let beforeLoop = clock.scheduledCount
            for step in 0..<15 {
                let parked = await waitUntil {
                    (step == 0 || clock.scheduledCount > beforeLoop)
                        && clock.pendingDelays.contains(.milliseconds(100))
                }
                if !parked { break }
                clock.advance(by: .milliseconds(100))
            }
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                })
            await handle.deactivate()
        }
    }

    func testAuditErrorPathsLeaveZeroPendingTimersAndReleaseListeners() async throws {
        // 1. 45s 超时、三种 Wi‑Fi 原因、热点带 Wi‑Fi 调试参数：收场后虚拟时钟必须 0 残留定时器、
        // transport.stop 被调用、且控制监听口已完全释放可立刻重绑。
        enum ErrorPath: String, CaseIterable {
            case timeout45s
            case wifiNameMismatch
            case wifiCredentialsFailed
            case hotspot
            case hotspotWithWiFi
        }

        for path in ErrorPath.allCases {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let notes = NoteRecorder()
            let host = VirtualIAP2Host()
            let wifiIP = AtomicBox<String?>(
                (path == .hotspot || path == .hotspotWithWiFi) ? nil : "192.168.43.2")
            let wifi: IAP2WiFiParameters?
            switch path {
            case .timeout45s, .hotspot:
                wifi = nil
            case .wifiNameMismatch:
                wifi = try IAP2WiFiParameters(ssid: "wrongName", password: "password123", channel: 36)
            case .wifiCredentialsFailed:
                wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "", channel: 36)
            case .hotspotWithWiFi:
                wifi = try IAP2WiFiParameters(ssid: "MyHotspot", password: "password123", channel: 36)
            }
            let timings = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                reassociateAfter: .milliseconds(500),
                reassociatePreDisassociateDelay: .milliseconds(200),
                reassociateWaitTimeout: .seconds(1),
                reassociatePollInterval: .milliseconds(100),
                reassociateSettleTimeout: .seconds(5),
                wifiMismatchWindow: .milliseconds(1500),
                wifiMismatchConfirmDelay: .seconds(8),
                reassociateRejoinTimeout: .seconds(15))
            var config = CarPlaySameDeviceConfig(deviceName: "Audit-\(path.rawValue)")
            config.usesPersonalHotspot = (path == .hotspot || path == .hotspotWithWiFi)
            config.sendsWiFiInHotspot = (path == .hotspotWithWiFi)
            let localAddress = (path == .hotspot || path == .hotspotWithWiFi) ? "172.20.10.1" : "127.0.0.1"

            let source = CarPlaySameDeviceSource.liveIAP2(
                identityStore: ReadyIdentityStore(),
                transport: host,
                signer: StubAuthSigner(),
                localAddress: localAddress,
                wifi: wifi,
                clock: clock,
                timings: timings,
                currentWiFiAddress: { wifiIP.get() },
                config: config,
                notes: notes)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let frames = try await source.start(prefer: .hd1080p30, env: env)

            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent, path.rawValue)

            switch path {
            case .timeout45s, .hotspot:
                clock.advance(by: .seconds(45))
            case .wifiNameMismatch:
                let poll = await waitUntil {
                    clock.scheduledCount > 0 && clock.pendingDelays.contains(.milliseconds(100))
                }
                XCTAssertTrue(poll, path.rawValue)
                let beforeMismatch = clock.scheduledCount
                wifiIP.set(nil)
                clock.advance(by: .milliseconds(100))
                let armed = await waitForNewTimer(.seconds(8), on: clock, after: beforeMismatch)
                XCTAssertTrue(armed, path.rawValue)
                clock.advance(by: .seconds(8))
            case .wifiCredentialsFailed:
                let beforePre = clock.scheduledCount
                let watched5 = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
                XCTAssertTrue(watched5, path.rawValue)
                let pre = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
                XCTAssertTrue(pre, path.rawValue)
                let beforeDisc = clock.scheduledCount
                clock.advance(by: .milliseconds(200))
                let disc = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisc)
                XCTAssertTrue(disc, path.rawValue)
                let beforeRejoin = clock.scheduledCount
                wifiIP.set(nil)
                clock.advance(by: .milliseconds(100))
                let rejoin = await waitForNewTimer(.seconds(15), on: clock, after: beforeRejoin)
                XCTAssertTrue(rejoin, path.rawValue)
                clock.advance(by: .seconds(15))
            case .hotspotWithWiFi:
                let rejoin = await waitUntil {
                    clock.scheduledCount > 0 && clock.pendingDelays.contains(.seconds(15))
                }
                XCTAssertTrue(rejoin, path.rawValue)
                clock.advance(by: .seconds(15))
            }

            for await _ in frames {}
            let stoppedTransport = await waitUntil { await host.stopCount() == 1 }
            XCTAssertTrue(stoppedTransport, "\(path.rawValue) 收场后必须停止 iAP2 transport")
            let timersDrained = await waitUntil { clock.pendingDelays.isEmpty }
            XCTAssertTrue(
                timersDrained,
                "\(path.rawValue) 收场后不得残留定时器，实际残留: \(clock.pendingDelays)")
            // 控制端口必须已经释放，可立刻重新监听。
            let rebound = try fabric.listen(on: config.controlEndpoint)
            await rebound.close()
        }
    }

    func testAuditActivatorStreamEOFWithoutEndedEventTearsDownSourceAndReleasesPorts() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = NoteRecorder()
        let eofActivator = SilentEOFActivator()
        let config = CarPlaySameDeviceConfig(deviceName: "Audit-SilentEOF")
        let source = CarPlaySameDeviceSource(
            identityStore: ReadyIdentityStore(), activator: eofActivator, config: config)
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        await eofActivator.closeStreamWithoutEndedEvent()

        // 帧流必须因 activator 流关闭而结束，且端口与句柄全部回收。
        for await _ in frames {}
        let deactivated = await waitUntil { await eofActivator.deactivatedCount() == 1 }
        XCTAssertTrue(deactivated, "activator.events 无 .ended 直接 EOF 时也必须收尾回收资源")
        let rebound = try fabric.listen(on: config.controlEndpoint)
        await rebound.close()
    }

    func testAuditUDPAudioReceiverRepeatedStartIsIdempotent() async throws {
        let network = InMemoryDatagramNetwork()
        let datagrams = network.host("127.0.0.1")
        let format = try CarPlayAudioFormat(bits: 32768)
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: datagrams,
            sharedSecret: Data(repeating: 0x11, count: 32),
            peerHost: "127.0.0.1",
            streamType: 102,
            audioType: "media",
            connectionID: 1,
            format: format)
        let first = await receiver.start()
        let second = await receiver.start()

        // 第二次 start 必须立刻结束而不覆盖第一次的读取任务与续体。
        var secondCount = 0
        for await _ in second { secondCount += 1 }
        XCTAssertEqual(secondCount, 0)

        await receiver.stop()
        var firstCount = 0
        for await _ in first { firstCount += 1 }
        XCTAssertEqual(firstCount, 0)
    }

    func testPostConnectRecallCanReassociateWithCooldownAndLimit() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifiIP = AtomicBox<String?>("192.168.43.230")
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            reassociateAfter: .milliseconds(500),
            reassociatePreDisassociateDelay: .milliseconds(200),
            reassociateWaitTimeout: .seconds(1),
            reassociatePollInterval: .milliseconds(100),
            reassociateSettleTimeout: .seconds(5),
            controlLostDebounce: .milliseconds(500),
            controlReconnectTimeout: .seconds(30),
            reconnectReassociateDelay: .milliseconds(400),
            reconnectReassociateCooldown: .seconds(60),
            maxReconnectReassociates: 2)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: wifi, clock: clock, timings: timings,
            currentWiFiAddress: { wifiIP.get() }, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        let isReconnecting = AtomicBox<Bool>(false)
        await handle.observeActivity { act in isReconnecting.set(act.isReconnectingWiFi) }

        // 0. 正常建链并起流（everControlConnected = true）。
        clock.advance(by: .milliseconds(100))
        let sawInitial = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sawInitial)
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 1. 出画后 Wi‑Fi 闪断：前 300 ms en0 为 nil 不得误踢；回来并稳定满 400 ms → 触发第 1 次重请重关联。
        wifiIP.set(nil)
        let beforeDebounce1 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounceArmed = await waitForNewTimer(
            .milliseconds(500), on: clock, after: beforeDebounce1)
        XCTAssertTrue(debounceArmed)
        clock.advance(by: .milliseconds(500))
        let sawRecall1 = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reconnect_started" && $0["round"] == "1"
            }
        }
        XCTAssertTrue(sawRecall1)

        // en0 仍断开期间（300 ms）不得触发步 A；等第 3 拍醒来读完 nil 并重新停在 100 ms 睡眠上再切回非空 IP。
        let offlineSteps = await advanceScheduledSteps(
            3, of: .milliseconds(100), on: clock, waitAfterLast: true)
        XCTAssertTrue(offlineSteps)
        XCTAssertFalse(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["reason"] == "reconnect"
            },
            "en0 尚为空时不得触发占位重关联")

        // en0 恢复后稳定 400 ms（第 1 拍发现新址重置，后续 4 拍稳定满 400 ms）→ 进 200 ms 预延迟 → 发步 A 与步 B。
        wifiIP.set("192.168.43.230")
        let stableSteps = await advanceScheduledSteps(5, of: .milliseconds(100), on: clock)
        XCTAssertTrue(stableSteps)
        let preArmed1 = await waitUntil {
            isReconnecting.get() && clock.pendingDelays.contains(.milliseconds(200))
        }
        XCTAssertTrue(preArmed1, "en0 稳定满 reconnectReassociateDelay 后应进入步 A 预延迟")
        let beforeDisassoc1 = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc1 = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                    && $0["reason"] == "reconnect" && $0["count"] == "1"
            }
        }
        XCTAssertTrue(sawDisassoc1)
        let waitDisc1 = await waitForNewTimer(
            .milliseconds(100), on: clock, after: beforeDisassoc1)
        XCTAssertTrue(waitDisc1)
        wifiIP.set(nil)
        clock.advance(by: .milliseconds(100))
        let sawRejoin1 = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin1)
        // 出画后重请步 B 不得挂 wifi_rejoin_timeout（15 s），由 30 s controlReconnectTimeout 管辖。
        XCTAssertFalse(clock.pendingDelays.contains(.seconds(15)))
        wifiIP.set("192.168.43.230")
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 2. 10 秒后再次闪断（冷却 60 秒未满）：记 skipped(reconnect_cooldown)，不得再踢。
        clock.advance(by: .seconds(10))
        let beforeDebounce2 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce2 = await waitForNewTimer(
            .milliseconds(500), on: clock, after: beforeDebounce2)
        XCTAssertTrue(debounce2)
        clock.advance(by: .milliseconds(500))
        let sawCooldown = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "skipped"
                    && $0["reason"] == "reconnect_cooldown"
            }
        }
        XCTAssertTrue(sawCooldown, "冷却未满时不得再次重关联")
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 3. 满 60 秒冷却后再断：触发第 2 次重请重关联（count=2）。
        clock.advance(by: .seconds(60))
        let beforeDebounce3 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce3 = await waitForNewTimer(
            .milliseconds(500), on: clock, after: beforeDebounce3)
        XCTAssertTrue(debounce3)
        clock.advance(by: .milliseconds(500))
        let steps4 = await advanceScheduledSteps(4, of: .milliseconds(100), on: clock)
        XCTAssertTrue(steps4)
        let preArmed2 = await waitUntil {
            isReconnecting.get() && clock.pendingDelays.contains(.milliseconds(200))
        }
        XCTAssertTrue(preArmed2)
        let beforeDisassoc2 = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc2 = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                    && $0["reason"] == "reconnect" && $0["count"] == "2"
            }
        }
        XCTAssertTrue(sawDisassoc2)
        let waitDisc2 = await waitForNewTimer(
            .milliseconds(100), on: clock, after: beforeDisassoc2)
        XCTAssertTrue(waitDisc2)
        wifiIP.set(nil)
        clock.advance(by: .milliseconds(100))
        let sawRejoin2 = await waitUntil {
            notes.snapshot().filter {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }.count == 2
        }
        XCTAssertTrue(sawRejoin2)
        wifiIP.set("192.168.43.230")
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 4. 冷却后再断（已达 maxReconnectReassociates = 2 上限）：记 reconnect_limit_reached，不再踢。
        clock.advance(by: .seconds(65))
        let beforeDebounce4 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce4 = await waitForNewTimer(
            .milliseconds(500), on: clock, after: beforeDebounce4)
        XCTAssertTrue(debounce4)
        clock.advance(by: .milliseconds(500))
        let sawLimit = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "skipped"
                    && $0["reason"] == "reconnect_limit_reached" && $0["count"] == "2"
            }
        }
        XCTAssertTrue(sawLimit, "达到次数上限后不得再触发重请重关联")
        await handle.deactivate()
    }

    /// 出画后重踢 Wi‑Fi（`forReconnect`）踢断后若离线 ≥3 s（例：25 s）
    /// 才回网，回到投屏同一 `/24` 网段时立即补发一包 `reassoc=returned` `0x4301` 并重排重发；
    /// 若回到了别的 `/24` 网段（如家里网），不替用户换网、绝不补发。
    func testPostConnectReconnectReassociateResendsAfter25sOfflineOnSameSubnetOnly() async throws {
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            startSessionRetryDelays: [.seconds(3), .seconds(6)],
            reassociateAfter: .milliseconds(500),
            reassociatePreDisassociateDelay: .milliseconds(200),
            reassociateWaitTimeout: .seconds(1),
            reassociatePollInterval: .milliseconds(100),
            reassociateSettleTimeout: .seconds(5),
            controlLostDebounce: .milliseconds(500),
            controlReconnectTimeout: .seconds(30),
            reconnectReassociateDelay: .milliseconds(400),
            reconnectReassociateCooldown: .seconds(60),
            maxReconnectReassociates: 1)

        // A. 重踢后离线 25 秒回到同一车机 /24 网段（192.168.43.235）：当场补发 reassoc=returned 并重排重发。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawInitial = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawInitial)
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()

            // 出画后控制口断开 → 稳定 400 ms → 触发重踢步 A + 步 B。
            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            let debounceArmed = await waitForNewTimer(
                .milliseconds(500), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounceArmed)
            clock.advance(by: .milliseconds(500))
            let sawRecall = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reconnect_started" && $0["round"] == "1"
                }
            }
            XCTAssertTrue(sawRecall)

            let beforePre = clock.scheduledCount
            let stableSteps = await advanceScheduledSteps(
                4, of: .milliseconds(100), on: clock, waitAfterLast: false)
            XCTAssertTrue(stableSteps)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                        && $0["reason"] == "reconnect"
                }
            }
            XCTAssertTrue(sawDisassoc)
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)
            let watchArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
            XCTAssertTrue(watchArmed)

            let countBeforeReturn = await host.startSessionCount()
            // 离线满 25 s（250 × 100 ms），末拍等下一只 100 ms 轮询挂稳再切回同网段 IP。
            let offline25 = await advanceScheduledSteps(
                250, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline25)
            let countDuringOffline = await host.startSessionCount()
            XCTAssertEqual(countDuringOffline, countBeforeReturn, "离线期间不空发 0x4301")

            wifiIP.set("192.168.43.235")
            clock.advance(by: .milliseconds(100))
            let sawReturned = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
                }
            }
            XCTAssertTrue(sawReturned, "重踢后离线 25 s 回到同网段应立即补发 reassoc=returned 0x4301")
            let countAfterReturn = await host.startSessionCount()
            XCTAssertEqual(countAfterReturn, countBeforeReturn + 1, "回网当场多发 1 包 0x4301")
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "returned"
                        && $0["sameSubnet"] == "1"
                })
            await handle.deactivate()
        }

        // B. 重踢后离线 25 秒回到不同 /24 网段（192.168.1.50）：不替用户换网，绝不补发 0x4301。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

            clock.advance(by: .milliseconds(100))
            let sawInitial = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawInitial)
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()

            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            let debounceArmed = await waitForNewTimer(
                .milliseconds(500), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounceArmed)
            clock.advance(by: .milliseconds(500))
            let sawRecall = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reconnect_started" && $0["round"] == "1"
                }
            }
            XCTAssertTrue(sawRecall)

            let beforePre = clock.scheduledCount
            let stableSteps = await advanceScheduledSteps(
                4, of: .milliseconds(100), on: clock, waitAfterLast: false)
            XCTAssertTrue(stableSteps)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                        && $0["reason"] == "reconnect"
                }
            }
            XCTAssertTrue(sawDisassoc)
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)
            let watchArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
            XCTAssertTrue(watchArmed)

            let countBeforeReturn = await host.startSessionCount()
            let offline25 = await advanceScheduledSteps(
                250, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline25)

            let beforeSettle = clock.scheduledCount
            wifiIP.set("192.168.1.50")
            clock.advance(by: .milliseconds(100))
            let settleArmed = await waitForNewTimer(.seconds(5), on: clock, after: beforeSettle)
            XCTAssertTrue(settleArmed, "回到不同网段后仍应正常挂上 5 s 收口定时器")
            XCTAssertFalse(
                notes.snapshot().contains { $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned" },
                "回到不同 /24 网段时不得补发 0x4301")
            let countAfterReturn = await host.startSessionCount()
            XCTAssertEqual(countAfterReturn, countBeforeReturn)
            await handle.deactivate()
        }

        // C. 重踢后离线超过 30 秒（35 秒）才回到同一车机 /24 网段，
        // watchAfterRejoin 不提前在 30 秒退出：回网当场补发 reassoc=returned 0x4301 并重排重发，
        // 5 秒收口窗过后 isReconnectingWiFi 正常放开为 false。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let sawInitial = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sawInitial)
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()

            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            let debounceArmed = await waitForNewTimer(
                .milliseconds(500), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounceArmed)
            clock.advance(by: .milliseconds(500))
            let sawRecall = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reconnect_started" && $0["round"] == "1"
                }
            }
            XCTAssertTrue(sawRecall)

            let beforePre = clock.scheduledCount
            let stableSteps = await advanceScheduledSteps(
                4, of: .milliseconds(100), on: clock, waitAfterLast: false)
            XCTAssertTrue(stableSteps)
            let preArmed = await waitForNewTimer(.milliseconds(200), on: clock, after: beforePre)
            XCTAssertTrue(preArmed)
            let beforeDisassoc = clock.scheduledCount
            clock.advance(by: .milliseconds(200))
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                        && $0["reason"] == "reconnect"
                }
            }
            XCTAssertTrue(sawDisassoc)
            let firstPoll = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDisassoc)
            XCTAssertTrue(firstPoll)
            let beforeRejoin = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawRejoin = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
                }
            }
            XCTAssertTrue(sawRejoin)
            let watchArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeRejoin)
            XCTAssertTrue(watchArmed)

            let countBeforeReturn = await host.startSessionCount()
            // 离线 35 s（超过 30 s controlReconnectTimeout），期间仍保持 isReconnectingWiFi=true 且不空发。
            let offline35 = await advanceScheduledSteps(
                350, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline35)
            XCTAssertEqual(activities.latest()?.isReconnectingWiFi, true)
            let countDuringOffline = await host.startSessionCount()
            XCTAssertEqual(countDuringOffline, countBeforeReturn)

            // 第 35 s 回到同一车机 /24 网段 → 立即补发 reassoc=returned、挂 5 s 收口并重排 3 s 重发。
            let beforeReturn = clock.scheduledCount
            wifiIP.set("192.168.43.238")
            clock.advance(by: .milliseconds(100))
            let sawReturned = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
                }
            }
            XCTAssertTrue(sawReturned, "离线 35 s 回同网段仍须立即补发 reassoc=returned 0x4301")
            let countAfterReturn = await host.startSessionCount()
            XCTAssertEqual(countAfterReturn, countBeforeReturn + 1)

            // 5 s 收口定时器到点后 isReconnectingWiFi 正常放开（同时 3 s 重发已触发）。
            let settleArmed = await waitForNewTimer(.seconds(5), on: clock, after: beforeReturn)
            XCTAssertTrue(settleArmed)
            clock.advance(by: .seconds(5))
            let settled = await waitUntil { activities.latest()?.isReconnectingWiFi == false }
            XCTAssertTrue(settled, "回网满 5 s 收口窗后 isReconnectingWiFi 须放开，不得永远挂着")
            let countAfterRetry = await host.startSessionCount()
            XCTAssertGreaterThanOrEqual(countAfterRetry, countAfterReturn + 1, "回网后应重排并触发 3 s 重发")
            await handle.deactivate()
        }
    }

    /// 出画后断连重请的 30 秒时限不计入本机 Wi‑Fi 断开的时间；
    /// 断网 60 秒不会提前超时，网回来后补发 0x4301 才开始数 30 秒（网回后可恢复；网回后仍不回满 30 秒才超时）。
    func testPostConnectReconnectTimeoutPausesWhileWiFiIsOfflineAndResumesWhenWiFiReturns() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifiIP = AtomicBox<String?>("192.168.43.230")
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            startSessionRetryDelays: [.seconds(3)],
            reassociateAfter: nil,
            controlLostDebounce: .seconds(1),
            maxControlLostResumes: 3,
            controlReconnectTimeout: .seconds(30),
            reconnectReassociateDelay: nil)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: wifi, clock: clock, timings: timings,
            currentWiFiAddress: { wifiIP.get() },
            currentLocalAddress: { wifiIP.get() },
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock.advance(by: .milliseconds(100))
        let sent = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sent)
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 1. 熄火断网 60 秒：en0 掉空 + 控制断开 → 满 60 秒期间不得触发 30 秒超时。
        wifiIP.set(nil)
        let beforeDebounce1 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce1 = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce1)
        XCTAssertTrue(debounce1)
        clock.advance(by: .seconds(1))
        let sawReconnect1 = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
        }
        XCTAssertTrue(sawReconnect1)

        let offline60 = await advanceScheduledSteps(
            60, of: .seconds(1), on: clock, waitAfterLast: true)
        XCTAssertTrue(offline60)
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" },
            "本机 Wi‑Fi 断开 60 秒期间不得计入 30 秒重连时限")

        // 2. 第 60 秒网回来：离线末拍已停在 1 s 睡眠上，切回 IP 后拨 1 s 补发 0x4301。
        let countBeforeReturn = await host.startSessionCount()
        wifiIP.set("192.168.43.230")
        clock.advance(by: .seconds(1))
        let resentOnReturn = await waitUntil { await host.startSessionCount() > countBeforeReturn }
        XCTAssertTrue(resentOnReturn, "Wi‑Fi 回来后应补发 0x4301 请手机重连")
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 3. 再次断网 40 秒后网回来但手机一直不回：网回前不计时，网回后满 30 秒在线时长才超时收场。
        wifiIP.set(nil)
        let beforeDebounce2 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce2 = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce2)
        XCTAssertTrue(debounce2)
        clock.advance(by: .seconds(1))
        let sawReconnect2 = await waitUntil {
            notes.snapshot().filter { $0.topic == "carplay.iap2.reconnect_started" }.count == 2
        }
        XCTAssertTrue(sawReconnect2)
        let offline40 = await advanceScheduledSteps(
            40, of: .seconds(1), on: clock, waitAfterLast: true)
        XCTAssertTrue(offline40)
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" },
            "第二次断网 40 秒仍不得超时")

        // 网回来：离线第 40 拍已停在 1 s 睡眠上，切回 IP 拨 1 s 触发补发与 3 s 重试。
        let countBeforeReturn2 = await host.startSessionCount()
        let beforeReturn2 = clock.scheduledCount
        wifiIP.set("192.168.43.230")
        clock.advance(by: .seconds(1))
        let resentOnReturn2 = await waitUntil {
            await host.startSessionCount() > countBeforeReturn2
                && clock.scheduledCount >= beforeReturn2 + 2
                && clock.pendingDelays.contains(.seconds(3))
                && clock.pendingDelays.contains(.seconds(1))
        }
        XCTAssertTrue(resentOnReturn2)

        // 满 29 秒在线仍不超时（每拍由 scheduledCount 确认 watchReconnectTimeout 实际重新挂表），第 30 秒超时。
        let online29 = await advanceScheduledSteps(
            29, of: .seconds(1), on: clock, waitAfterLast: true)
        XCTAssertTrue(online29)
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" },
            "网回后满 29 秒在线时长时尚未到 30 秒上限")
        clock.advance(by: .seconds(1))
        let timedOut = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" }
        }
        XCTAssertTrue(timedOut, "网回后累计在线满 30 秒仍无手机回连应干净超时")
        await handle.deactivate()
    }

    // MARK: - 被系统暂停、醒来之后的那一轮重请

    /// 一台起过流的台子：激活器、假的 iAP2 对端、脚本化的钟、本机 Wi‑Fi 地址。
    private struct FreezeRecallRig {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifiIP = AtomicBox<String?>("192.168.43.230")
        let handle: IAP2ActivationHandle

        /// - Parameter reassociates: 重请期间手机在网上稳稳待满 4 秒还没来，就让它重新连一次 Wi‑Fi（真机上的
        ///   配法）。平常的用例关着，免得多出一串不相干的闹钟。
        /// - Parameter hotspot: 手机开着个人热点、投屏走热点的那一种：不带 Wi‑Fi 参数，告诉手机的是热点地址；
        ///   组合根照常给的 `currentWiFiAddress` 只认 Wi‑Fi 那块网卡，这时一直答 nil。
        init(limit: TimeSpan? = .seconds(3), reassociates: Bool = false, hotspot: Bool = false) async throws {
            let wifi =
                hotspot ? nil : try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
            let timings = IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                startSessionRetryDelays: [],
                reassociateAfter: reassociates ? .milliseconds(2500) : nil,
                reassociatePollInterval: .seconds(1),
                controlLostDebounce: .seconds(1),
                maxControlLostResumes: 3,
                controlReconnectTimeout: .seconds(30),
                reconnectReassociateDelay: reassociates ? .seconds(4) : nil,
                freezeRecallTimeout: limit)
            let hotspotAddress = "172.20.10.1"
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(),
                localAddress: hotspot ? hotspotAddress : "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { [wifiIP] in hotspot ? nil : wifiIP.get() },
                currentLocalAddress: { [wifiIP] in hotspot ? hotspotAddress : wifiIP.get() },
                notes: notes)
            handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: hotspot))
            clock.advance(by: .milliseconds(100))
            for _ in 0..<400 where await host.startSessionCount() != 1 {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()
        }

        func noted(_ topic: String) -> [DiagnosticNote] { notes.snapshot().filter { $0.topic == topic } }

        /// 手机的控制连接没了：过 1 秒去抖，那一句重请发出去。`afterFreeze` 是内容源先说过「刚被暂停过」。
        func losePhone(afterFreeze: Bool) async -> Bool {
            let rounds = noted("carplay.iap2.reconnect_started").count
            let sentBefore = await host.startSessionCount()
            if afterFreeze { await handle.noteRecallAfterFreeze() }
            let before = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            guard await clock.newTimer(since: before, lasting: .seconds(1)) else { return false }
            let beforeRecall = clock.scheduledCount
            clock.advance(by: .seconds(1))
            for _ in 0..<400 {
                let sent = await host.startSessionCount()
                if noted("carplay.iap2.reconnect_started").count == rounds + 1, sent > sentBefore {
                    // 等时限的那只 1 秒的钟挂上了再往下拨。
                    return await clock.newTimer(since: beforeRecall, lasting: .seconds(1))
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return false
        }

        /// 往前拨 `seconds` 个一秒（每一拍都等那只钟重新挂上）。返回这当中有没有以「手机没有来」收场。
        func pass(seconds: Int) async -> Bool {
            for _ in 0..<seconds {
                if !noted("carplay.iap2.no_return_after_freeze").isEmpty { return true }
                let before = clock.scheduledCount
                clock.advance(by: .seconds(1))
                for _ in 0..<200 {
                    if clock.scheduledCount > before
                        || !noted("carplay.iap2.no_return_after_freeze").isEmpty
                        || !noted("carplay.iap2.control_reconnect_timeout").isEmpty
                    {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
            return !noted("carplay.iap2.no_return_after_freeze").isEmpty
        }

        /// 我们的进程又被冻了 `seconds` 秒才醒：钟先一口气走过去，等时限的那只 1 秒的闹钟晚了这么久才响
        /// （`suspendAndWake`；`advance` 是一只一只正点拨过去的，摆不出「晚响」）。等它重新挂上再返回。
        func oversleep(seconds: Int64) async {
            let before = clock.scheduledCount
            clock.suspendAndWake(for: .seconds(seconds))
            for _ in 0..<200 {
                if clock.scheduledCount > before
                    || !noted("carplay.iap2.no_return_after_freeze").isEmpty
                    || !noted("carplay.iap2.control_reconnect_timeout").isEmpty
                {
                    break
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        /// 收场那一笔记了之后，激活器说它是为什么完的。那一笔没记就给 nil——不去读事件流：没人收场的话那条流
        /// 不会完，用例会挂住而不是红。
        func endedReason() async -> String? {
            guard
                !noted("carplay.iap2.no_return_after_freeze").isEmpty
                    || !noted("carplay.iap2.control_reconnect_timeout").isEmpty
            else { return nil }
            for await event in handle.events {
                if case .ended(let reason) = event { return reason }
            }
            return nil
        }
    }

    /// 被系统暂停、醒来之后请手机重连：手机没来连，本机在网上、接收端又连着的时间累计满 3 秒就收场
    /// （`no_return_after_freeze`），不等满 30 秒。真机上暂停 107 秒之后在旧链路上请了 33 秒它没来，而从头另起
    /// 6 秒就连上了——早点收场，上层才能早点另起。
    ///
    /// 这台假手机和真的一样，在链路层对每一句请求回一个确认（`VirtualIAP2Host.acknowledge`）：链路上有字节
    /// 不是手机的回音，照样收场。
    func testAfterAFreezeAPhoneThatDoesNotComeIsGivenUpOnInSecondsNotHalfAMinute() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)

        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early, "还不到 3 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "满 3 秒：手机没有来，收场")
        let note = try XCTUnwrap(rig.noted("carplay.iap2.no_return_after_freeze").first)
        XCTAssertEqual(note["waitedMs"], "3000")
        XCTAssertTrue(rig.noted("carplay.iap2.control_reconnect_timeout").isEmpty, "不是那个 30 秒的时限")
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "no_return_after_freeze")
    }

    /// 个人热点那一种也一样：被暂停之后请手机重连它没来，满 3 秒收场。组合根给的 `currentWiFiAddress` 这时一直
    /// 答 nil（它只认 Wi‑Fi 那块网卡），不能因此一拍都不数、一直停在恢复中。
    func testAfterAFreezeOnThePersonalHotspotAPhoneThatDoesNotComeIsAlsoGivenUpOnInSeconds() async throws {
        let rig = try await FreezeRecallRig(hotspot: true)
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)

        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early, "还不到 3 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "满 3 秒：手机没有来，收场")
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "no_return_after_freeze")
    }

    /// 平常的「手机走了」（没被暂停过：网络闪了一下、系统自己收了会话）不走这个短时限：照旧等满 30 秒。
    func testAnOrdinaryControlLossStillWaitsTheFullHalfMinute() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(recalled)

        let early = await rig.pass(seconds: 29)
        XCTAssertFalse(early)
        XCTAssertTrue(rig.noted("carplay.iap2.control_reconnect_timeout").isEmpty, "29 秒：还在等")
        _ = await rig.pass(seconds: 1)
        XCTAssertEqual(rig.noted("carplay.iap2.control_reconnect_timeout").count, 1)
        XCTAssertTrue(rig.noted("carplay.iap2.no_return_after_freeze").isEmpty)
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "control_reconnect_timeout")
    }

    /// 那 3 秒只数「本机在网上、接收端又连着」的时间：接收端没连着（刚醒来还在重连、车机不在了）的那一段
    /// 不数——那时候从头另起也没有哪一台可投；本机不在网上的那一段也不数。两样都有了才接着数。
    func testTheShortLimitOnlyCountsWhileTheReceiverIsConnectedAndThePhoneIsOnline() async throws {
        let rig = try await FreezeRecallRig()
        await rig.handle.setReceiverConnected(false)
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)

        let whileReceiverGone = await rig.pass(seconds: 10)
        XCTAssertFalse(whileReceiverGone, "接收端没连着：不数")
        await rig.handle.setReceiverConnected(true)
        let twoMore = await rig.pass(seconds: 2)
        XCTAssertFalse(twoMore, "连上之后才数了 2 秒")

        rig.wifiIP.set(nil)
        let offline = await rig.pass(seconds: 10)
        XCTAssertFalse(offline, "本机不在网上：不数")
        let sentBeforeReturning = await rig.host.startSessionCount()
        rig.wifiIP.set("192.168.43.230")
        // 网回来的那一拍补发那一句、不计时；从补发的这一句起重新数满 3 秒（手机不在网上的时候来不了，之前
        // 那 2 秒说明不了这一句有没有人听）。
        let returning = await rig.pass(seconds: 1)
        XCTAssertFalse(returning)
        let sentOnReturning = await rig.host.startSessionCount()
        XCTAssertEqual(sentOnReturning, sentBeforeReturning + 1, "前提：网回来补发了一句")
        let twoAfterReturning = await rig.pass(seconds: 2)
        XCTAssertFalse(twoAfterReturning, "补发之后才 2 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "两样都有了，补发之后数满 3 秒")
        XCTAssertEqual(rig.noted("carplay.iap2.no_return_after_freeze").first?["waitedMs"], "3000")
    }

    /// 被暂停之后醒来时本机在别的网上（那一句重请没发——不替用户换网），后来回到投屏的那个网上才补发：从补发
    /// 的那一句起数，3 秒手机没来照样收场，不等满 30 秒。
    func testARecallFirstSentWhenThePhoneCameBackToTheCastNetworkIsJudgedFromThen() async throws {
        let rig = try await FreezeRecallRig()
        rig.wifiIP.set("10.9.8.7")
        await rig.handle.noteRecallAfterFreeze()
        let sentBefore = await rig.host.startSessionCount()
        let beforeLoss = rig.clock.scheduledCount
        await rig.handle.notifyControlLost(stillGone: { true })
        let debouncing = await rig.clock.newTimer(since: beforeLoss, lasting: .seconds(1))
        XCTAssertTrue(debouncing)
        let beforeRound = rig.clock.scheduledCount
        rig.clock.advance(by: .seconds(1))
        for _ in 0..<400 where rig.noted("carplay.iap2.reconnect_started").isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = await rig.clock.newTimer(since: beforeRound, lasting: .seconds(1))
        XCTAssertTrue(waiting, "前提：等时限的那只钟挂上了")
        let sentOnOtherNetwork = await rig.host.startSessionCount()
        XCTAssertEqual(sentOnOtherNetwork, sentBefore, "前提：在别的网上没发那一句")

        let onOtherNetwork = await rig.pass(seconds: 5)
        XCTAssertFalse(onOtherNetwork, "那一句还没发过：没有什么可判的")
        rig.wifiIP.set(nil)
        let offline = await rig.pass(seconds: 1)
        XCTAssertFalse(offline)
        rig.wifiIP.set("192.168.43.230")
        let returning = await rig.pass(seconds: 1)
        XCTAssertFalse(returning)
        let sentOnReturning = await rig.host.startSessionCount()
        XCTAssertEqual(sentOnReturning, sentBefore + 1, "前提：回到投屏的网上补发了一句")

        let twoAfterReturning = await rig.pass(seconds: 2)
        XCTAssertFalse(twoAfterReturning, "补发之后才 2 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "补发之后 3 秒手机没来")
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "no_return_after_freeze")
    }

    /// 手机回来只说了「起流了」、没先说「连进来了」（两句平常是一前一后，这里只来后一句）：照样算回来了，
    /// 之后再走掉的是平常的那一种。
    func testAPhoneThatOnlyReportsStreamingAgainAlsoEndsTheFreezeRound() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        _ = await rig.pass(seconds: 1)
        await rig.handle.notifyControlConnected()

        let lostAgain = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(lostAgain)
        let ordinary = await rig.pass(seconds: 10)
        XCTAssertFalse(ordinary, "这一回没被暂停过：不走短时限")
        await rig.handle.deactivate()
    }

    /// 手机在那 3 秒里回来了：不收场；这之后再走掉的是平常的那一种，照旧 30 秒——「刚被暂停过」只管那一轮。
    func testAPhoneThatReturnsInTimeEndsNothingAndTheNextLossIsAnOrdinaryOne() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        _ = await rig.pass(seconds: 1)
        await rig.handle.notifyControlAccepted()
        await rig.handle.notifyControlConnected()
        let afterReturn = await rig.pass(seconds: 5)
        XCTAssertFalse(afterReturn, "回来了：不收场")

        let lostAgain = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(lostAgain)
        let ordinary = await rig.pass(seconds: 10)
        XCTAssertFalse(ordinary, "这一回没被暂停过：不走短时限")
        await rig.handle.deactivate()
    }

    /// 手机先走了、那一轮重请已经在等，这时候我们的进程才被暂停、又醒来（内容源说「刚被暂停过」时没有新的
    /// 一句重请可发）：从说的那一刻起数，3 秒手机没来照样收场。
    func testAFreezeThatComesWhileARecallIsAlreadyWaitingStartsTheShortLimitFromThen() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(recalled)
        let ordinary = await rig.pass(seconds: 5)
        XCTAssertFalse(ordinary, "平常的那一种：5 秒不收")

        await rig.handle.noteRecallAfterFreeze()
        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early, "从说的那一刻起才数了 2 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "满 3 秒")
        XCTAssertEqual(rig.noted("carplay.iap2.no_return_after_freeze").first?["waitedMs"], "3000")
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "no_return_after_freeze")
    }

    /// 被暂停之后那一轮还在数手机多久没来的时候，不去让手机重新连 Wi‑Fi：它不来不是因为网，重连 Wi‑Fi 帮不上，
    /// 只会把接收端那条连接也带断一次（真机上那一遍车机因此多断了 6.9 秒）。接收端慢慢才连回来的那种，「在网上
    /// 稳稳待满 4 秒」会先到——照样不动；接收端连上、数满 3 秒就收场。
    func testWhileTheFreezeRoundIsUndecidedThePhoneIsNotMadeToRejoinWiFi() async throws {
        let rig = try await FreezeRecallRig(reassociates: true)
        await rig.handle.setReceiverConnected(false)
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)

        let whileUndecided = await rig.pass(seconds: 8)
        XCTAssertFalse(whileUndecided, "接收端没连着：还没有结论")
        XCTAssertTrue(
            rig.noted("carplay.iap2.reassociate").filter { $0["step"] == "disassociate" }.isEmpty,
            "没有结论之前不让手机重连 Wi‑Fi")

        await rig.handle.setReceiverConnected(true)
        let ended = await rig.pass(seconds: 3)
        XCTAssertTrue(ended, "接收端连着满 3 秒：手机没有来，收场")
        XCTAssertTrue(rig.noted("carplay.iap2.reassociate").filter { $0["step"] == "disassociate" }.isEmpty)
    }

    /// 手机的连接已经进来了、还在建那一通（没到出画面）：不再数——它来了。真机上从连进来到出画面
    /// 要将近 1 秒，连进来的那一下正落在第 3 秒前后的话，不能把它当成没来、当场收掉。
    func testAPhoneWhoseConnectionHasComeInIsNotGivenUpOnWhileTheCallIsBeingSetUp() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early)

        await rig.handle.notifyControlAccepted()
        let whileSettingUp = await rig.pass(seconds: 5)
        XCTAssertFalse(whileSettingUp, "连接进来了：不收场")
        await rig.handle.deactivate()
    }

    /// 以「手机没有来」收场的那一下，「正在请手机重连」的状态留着不放——上层紧接着重新开始，这当中的几十
    /// 毫秒里界面不该闪回「正在投屏」。
    func testEndingBecauseThePhoneDidNotComeKeepsSayingItIsBeingAskedBack() async throws {
        let rig = try await FreezeRecallRig()
        let activities = ActivityRecorder()
        await rig.handle.observeActivity { activities.append($0) }
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        XCTAssertEqual(activities.latest()?.isRecallingPhone, true, "前提：正在请手机重连")

        let ended = await rig.pass(seconds: 3)
        XCTAssertTrue(ended)
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "no_return_after_freeze")
        let said = activities.snapshot()
        let firstRecalling = try XCTUnwrap(said.firstIndex { $0.isRecallingPhone })
        XCTAssertTrue(
            said[firstRecalling...].allSatisfy(\.isRecallingPhone),
            "收场的过程里不该放开「正在请手机重连」：\(said.map(\.isRecallingPhone))")
    }

    /// 平常的「手机走了」照旧：在网上稳稳待满 4 秒还没来，让手机重新连一次 Wi‑Fi。
    func testAnOrdinaryControlLossStillMakesThePhoneRejoinWiFiAfterFourSeconds() async throws {
        let rig = try await FreezeRecallRig(reassociates: true)
        let recalled = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(recalled)
        _ = await rig.pass(seconds: 6)
        for _ in 0..<200 where rig.noted("carplay.iap2.reassociate").isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(
            rig.noted("carplay.iap2.reassociate").filter { $0["step"] == "disassociate" }.isEmpty,
            "平常的那一种照旧重连 Wi‑Fi")
        await rig.handle.deactivate()
    }

    /// 短时限关着（`freezeRecallTimeout` 为 nil）的时候，被暂停之后的那一轮和平常的一样：在网上稳稳待满 4 秒
    /// 还没来，照旧让手机重新连一次 Wi‑Fi。「这期间不让手机重连 Wi‑Fi」是为了让短时限先下结论，短时限不判就
    /// 不该再挡着。
    func testWithTheShortLimitOffAFreezeRoundStillMakesThePhoneRejoinWiFiAfterFourSeconds() async throws {
        let rig = try await FreezeRecallRig(limit: nil, reassociates: true)
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        _ = await rig.pass(seconds: 6)
        for _ in 0..<200 where rig.noted("carplay.iap2.reassociate").isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(
            rig.noted("carplay.iap2.reassociate").filter { $0["step"] == "disassociate" }.isEmpty,
            "短时限关着：照平常那样重连 Wi‑Fi")
        XCTAssertTrue(rig.noted("carplay.iap2.no_return_after_freeze").isEmpty)
        await rig.handle.deactivate()
    }

    /// 数到一半进程又被冻住、醒来（等时限的那只闹钟晚了才响）：醒来的那一下不判——冻着的那一段里链路上来的
    /// 手机连进来的那一声还排在这只闹钟旁边没轮到；从醒来重新数满 3 秒。
    func testAnAlarmThatRingsLateBecauseWeWereFrozenAgainDoesNotJudgeAndStartsTheCountOver() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early, "数了 2 秒")

        await rig.oversleep(seconds: 60)
        XCTAssertTrue(rig.noted("carplay.iap2.no_return_after_freeze").isEmpty, "醒来的那一下不判")
        let twoAfterWaking = await rig.pass(seconds: 2)
        XCTAssertFalse(twoAfterWaking, "从醒来重新数：才 2 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "醒来之后满 3 秒")
        XCTAssertEqual(rig.noted("carplay.iap2.no_return_after_freeze").first?["waitedMs"], "3000")
    }

    /// 数了 2 秒之后内容源又说了一声「刚被暂停过」：这一回从零数起，不把上一回的 2 秒算进来。
    func testAFreshFreezeNoteInTheMiddleOfTheCountStartsItOver() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early, "数了 2 秒")

        await rig.handle.noteRecallAfterFreeze()
        let twoMore = await rig.pass(seconds: 2)
        XCTAssertFalse(twoMore, "这一回才数了 2 秒")
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "这一回满 3 秒")
        XCTAssertEqual(rig.noted("carplay.iap2.no_return_after_freeze").first?["waitedMs"], "3000")
    }

    /// 那一句请求发出去之后，链路上接着又来字节（手机在链路层的确认；真机上每一句都有）：不是手机的回音，
    /// 3 秒它没来连照样收场。真机上暂停 107 秒的那一回，醒来之后 9 句请求收到了 9 个确认，手机始终没来——把链路上有
    /// 字节当成「它还活着、再等等」的话，那一回照旧要等满 30 秒、以失败收场。
    func testBytesOnTheLinkAreNotAnAnswerFromThePhone() async throws {
        let rig = try await FreezeRecallRig()
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        for second in 1...2 {
            try await rig.host.sayCarPlayIsAvailable()
            for _ in 0..<200 where rig.noted("carplay.iap2.carplay_available").count < 1 + second {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let early = await rig.pass(seconds: 1)
            XCTAssertFalse(early, "第 \(second) 秒")
        }
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "链路上一直有字节，可手机没来连：满 3 秒收场")
        let reason = await rig.endedReason()
        XCTAssertEqual(reason, "no_return_after_freeze")
    }

    /// 「刚被暂停过」只管醒来之后紧接着的那一轮：说了之后手机好好地连着、过了十几秒才走的（没开「恢复后重新
    /// 连接」的那一遍，醒来不挂断手机，它多半还在），是平常的那一种，照旧等满 30 秒。
    func testAFreezeNoteGoesStaleWhenThePhoneOnlyLeavesMuchLater() async throws {
        let rig = try await FreezeRecallRig()
        await rig.handle.noteRecallAfterFreeze()
        rig.clock.advance(by: .seconds(15))

        let lost = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(lost)
        let early = await rig.pass(seconds: 10)
        XCTAssertFalse(early, "那一声是十几秒之前的事了：不走短时限")
        await rig.handle.deactivate()
    }

    /// 说了之后几秒之内手机就走了：还是「被暂停之后」的那一轮，短时限照办。
    func testAFreezeNoteStillCountsWhenThePhoneLeavesWithinSeconds() async throws {
        let rig = try await FreezeRecallRig()
        await rig.handle.noteRecallAfterFreeze()
        rig.clock.advance(by: .seconds(5))

        let lost = await rig.losePhone(afterFreeze: false)
        XCTAssertTrue(lost)
        let early = await rig.pass(seconds: 2)
        XCTAssertFalse(early)
        let ended = await rig.pass(seconds: 1)
        XCTAssertTrue(ended, "3 秒手机没来：收场")
    }

    /// 把这几样事乱着先后摆（一秒一秒地过、接收端连上断开、本机上网掉网、链路上来字节、又被暂停一回、闹钟
    /// 晚响），照着一份写在这里的规矩算「该不该已经收场」，和激活器实际做的逐拍对。规矩：
    /// - 只有「被暂停之后」的那一轮才数；
    /// - 只数本机在网上（上一拍也在）、接收端又连着的那几拍，数满 3 拍收场；
    /// - 又被暂停一回（内容源说了一声、或者闹钟自己晚了才响）从零数起，晚响的那一拍不数；
    /// - 网回来的那一拍补发那一句，从这一句起重新数；
    /// - 链路上来不来字节不改变什么（手机在链路层照样确认每一句，可就是不来）。
    func testEveryOrderOfEventsKeepsToTheRulesOfTheShortLimit() async throws {
        var seed: UInt64 = 0x00C0_FFEE
        func next(_ bound: Int) -> Int {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(bound))
        }
        for scenario in 0..<120 {
            let rig = try await FreezeRecallRig()
            var online = true
            var wasOnline = true
            var receiver = true
            // 激活器该是什么样（照上面的规矩）。
            var watching = next(2) == 0
            var silent = 0
            var ended = false
            var trace = ["#\(scenario) 手机走了（被暂停之后：\(watching)）"]
            let recalled = await rig.losePhone(afterFreeze: watching)
            XCTAssertTrue(recalled, trace.joined(separator: " → "))
            for _ in 0..<(8 + next(9)) where !ended {
                // 过一秒占一半；上网掉网多给一些（掉了再回来、回来之后再数的那几种先后才摆得出来）。
                let roll = next(20)
                switch roll < 2 ? 0 : roll < 6 ? 1 : roll < 8 ? 2 : roll < 9 ? 3 : roll < 10 ? 4 : 5 {
                case 0:
                    receiver.toggle()
                    await rig.handle.setReceiverConnected(receiver)
                    trace.append("接收端连着：\(receiver)")
                case 1:
                    online.toggle()
                    rig.wifiIP.set(online ? "192.168.43.230" : nil)
                    trace.append("本机在网上：\(online)")
                case 2:
                    let before = rig.noted("carplay.iap2.carplay_available").count
                    try await rig.host.sayCarPlayIsAvailable()
                    for _ in 0..<400 where rig.noted("carplay.iap2.carplay_available").count == before {
                        try? await Task.sleep(nanoseconds: 5_000_000)
                    }
                    trace.append("链路上来了字节")
                case 3:
                    await rig.handle.noteRecallAfterFreeze()
                    watching = true
                    silent = 0
                    trace.append("又被暂停了一回")
                case 4:
                    await rig.oversleep(seconds: 20)
                    if online, watching { silent = 0 }
                    wasOnline = online
                    trace.append("闹钟晚了 20 秒才响")
                    let judgedOnWaking = !rig.noted("carplay.iap2.no_return_after_freeze").isEmpty
                    XCTAssertFalse(judgedOnWaking, trace.joined(separator: " → "))
                default:
                    let did = await rig.pass(seconds: 1)
                    if online, wasOnline {
                        if watching, receiver {
                            silent += 1
                            ended = silent >= 3
                        }
                    } else if online, watching {
                        // 网回来的那一拍补发那一句：从这一句起重新数。
                        silent = 0
                    }
                    wasOnline = online
                    trace.append("过一秒")
                    XCTAssertEqual(did, ended, trace.joined(separator: " → "))
                    if did != ended { ended = true }
                }
            }
            await rig.handle.deactivate()
        }
    }

    /// 那个短时限关着（`nil`）：被暂停过也照旧等满 30 秒。
    func testWithTheShortLimitOffAFreezeRecallWaitsTheFullHalfMinute() async throws {
        let rig = try await FreezeRecallRig(limit: nil)
        let recalled = await rig.losePhone(afterFreeze: true)
        XCTAssertTrue(recalled)
        let early = await rig.pass(seconds: 29)
        XCTAssertFalse(early)
        _ = await rig.pass(seconds: 1)
        XCTAssertEqual(rig.noted("carplay.iap2.control_reconnect_timeout").count, 1)
    }

    /// 开投即明知会走换网快重关联时，`expectsWiFiReassociateAtStart` /
    /// `holdsSinkUntilWiFiReady` 为 true 且一起步就报 `isReconnectingWiFi = true`；
    /// 暖连免换、网络自行切换、激活失败、手机一直不来（45 s 超时）均保证释放回 false，绝不卡死在等放行。
    func testPreHoldWiFiOnNetworkChangeReleasesOnWarmConnectNetworkChangeFailureAndTimeout()
        async throws
    {
        let kv = InMemoryKeyValueStore()
        let lastWiFi = CarPlayLastReportedWiFiStore(store: kv)
        let carAP = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let homeWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "homepassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            controlConnectTimeout: .seconds(45),
            reassociateAfter: .milliseconds(2500),
            reassociateAfterOnNetworkChange: .milliseconds(1500),
            reassociatePollInterval: .milliseconds(100),
            reassociateSettleTimeout: .seconds(5),
            wifiMismatchWindow: .milliseconds(1500))

        // 1. 首次记录为空 + 当前在 Wi‑Fi 上 → expectsWiFiReassociateAtStart == true；
        // 激活即报 isReconnectingWiFi=true；暖连成功立刻释放为 false。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carAP, clock: clock, timings: timings,
                currentWiFiAddress: { "192.168.43.230" }, lastReportedWiFi: lastWiFi)
            XCTAssertTrue(activator.expectsWiFiReassociateAtStart)
            let source = CarPlaySameDeviceSource(
                identityStore: ReadyIdentityStore(), activator: activator,
                config: CarPlaySameDeviceConfig(advertisesAirPlayService: false))
            XCTAssertTrue(source.holdsSinkUntilWiFiReady)
            let hotspotSource = CarPlaySameDeviceSource(
                identityStore: ReadyIdentityStore(), activator: activator,
                config: CarPlaySameDeviceConfig(
                    usesPersonalHotspot: true, advertisesAirPlayService: false))
            XCTAssertFalse(hotspotSource.holdsSinkUntilWiFiReady, "个人热点不带 Wi‑Fi 时不提前挂起")

            let activities = AtomicBox<[SourceActivity]>([])
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { act in
                activities.set(activities.get() + [act])
            }
            XCTAssertEqual(
                activities.get().last?.isReconnectingWiFi, true,
                "激活一起步即应报 isReconnectingWiFi=true")
            await handle.notifyControlAccepted()
            let released = await waitUntil { activities.get().last?.isReconnectingWiFi == false }
            XCTAssertTrue(released, "手机暖连接入后应立刻放行（isReconnectingWiFi=false）")
            await handle.deactivate()
        }

        // 2. 同一网络再投（Car-AP → Car-AP）：expectsWiFiReassociateAtStart == false，不得提前挂起。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: carAP, clock: clock, timings: timings,
                currentWiFiAddress: { "192.168.43.230" }, lastReportedWiFi: lastWiFi)
            XCTAssertFalse(activator.expectsWiFiReassociateAtStart)
            let activities = AtomicBox<[SourceActivity]>([])
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { act in
                activities.set(activities.get() + [act])
            }
            XCTAssertTrue(activities.get().isEmpty, "同网再投起步保持 .idle，不提前挂起接收端")
            await handle.deactivate()
        }

        // 3. 离线无网态（en0 == nil）：expectsWiFiReassociateAtStart == false，交由 waitForLink 处理。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { nil }, lastReportedWiFi: lastWiFi)
            XCTAssertFalse(activator.expectsWiFiReassociateAtStart)
        }

        // 4. 换网起步后观察到系统自己切到新 IP（network_changing）：必须放行（isReconnectingWiFi=false）。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi)
            XCTAssertTrue(activator.expectsWiFiReassociateAtStart)
            let activities = AtomicBox<[SourceActivity]>([])
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { act in
                activities.set(activities.get() + [act])
            }
            XCTAssertEqual(activities.get().last?.isReconnectingWiFi, true)
            let beforeWatch = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            let parked = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeWatch)
            XCTAssertTrue(parked)
            wifiIP.set("192.0.2.132")
            clock.advance(by: .milliseconds(100))
            let released = await waitUntil { activities.get().last?.isReconnectingWiFi == false }
            XCTAssertTrue(released, "检测到 network_changing 跳过重关联时必须释放 isReconnectingWiFi")
            await handle.deactivate()
        }

        // 5. 换网起步但内容源激活失败（transport.start 抛错）：必须把 activity 归回 .idle，不得卡在等放行。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let activator = IAP2SameDeviceActivator(
                transport: PreHoldFailingStartTransport(), signer: StubAuthSigner(),
                localAddress: "127.0.0.1", wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.168.43.230" }, lastReportedWiFi: lastWiFi)
            let source = CarPlaySameDeviceSource(
                identityStore: ReadyIdentityStore(), activator: activator,
                config: CarPlaySameDeviceConfig(advertisesAirPlayService: false))
            let activities = AtomicBox<[SourceActivity]>([])
            source.observeActivity { act in activities.set(activities.get() + [act]) }
            do {
                _ = try await source.start(
                    prefer: .hd1080p30,
                    env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
                XCTFail("transport.start 失败时 start() 应抛错")
            } catch {
                XCTAssertEqual(activities.get().first?.isReconnectingWiFi, true)
                XCTAssertEqual(
                    activities.get().last?.isReconnectingWiFi, false,
                    "启动失败必须立即复位 isReconnectingWiFi=false")
            }
        }

        // 6. 换网起步且已发出 0x4301，但手机一直不回（45 s control_connect_timeout）：
        // 到点照常归 phoneDidNotConnect，且必须释放 isReconnectingWiFi=false。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi)
            let activities = AtomicBox<[SourceActivity]>([])
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { act in activities.set(activities.get() + [act]) }
            XCTAssertEqual(activities.get().last?.isReconnectingWiFi, true)
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            clock.advance(by: .seconds(45))
            // finishWithReason 先写 endingBox 再 await deactivateInternal 释放 isReconnectingWiFi，
            // 需等到两项均落地再断言，避免在两步之间读到旧的 true。
            let ended = await waitUntil {
                handle.endingBeforeFirstPicture == .wifiCredentialsFailed
                    && activities.get().last?.isReconnectingWiFi == false
            }
            XCTAssertTrue(ended, "带 Wi‑Fi 凭据且手机一直不来时 45 秒应收场归 wifiCredentialsFailed 并释放 isReconnectingWiFi")
            XCTAssertEqual(handle.endingBeforeFirstPicture, .wifiCredentialsFailed)
            XCTAssertEqual(
                activities.get().last?.isReconnectingWiFi, false,
                "超时收场必须释放 isReconnectingWiFi")
        }

        // 7. 复现竞态：start 入口时 en0 在线置 isReconnectingWiFi=true，
        // 但在进入 activateIAP2 时 en0 恰好变空导致 handle 初值为 .idle；注册 observeActivity 必须无条件回推 .idle 复位。
        do {
            let clock = VirtualClock()
            let fabric = InMemoryFabric()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let dropOnStart = DropWiFiOnStartTransport(inner: VirtualIAP2Host()) {
                wifiIP.set(nil)
            }
            let activator = IAP2SameDeviceActivator(
                transport: dropOnStart, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: homeWiFi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: lastWiFi)
            // 先在 start 前验证 expectsWiFiReassociateAtStart == true，随后在 activateIAP2 前一瞬掉空 en0。
            let source = CarPlaySameDeviceSource(
                identityStore: ReadyIdentityStore(), activator: activator,
                config: CarPlaySameDeviceConfig(advertisesAirPlayService: false))
            XCTAssertTrue(source.holdsSinkUntilWiFiReady)
            let activities = AtomicBox<[SourceActivity]>([])
            source.observeActivity { act in activities.set(activities.get() + [act]) }
            // 在 loopback.start 后、activateIAP2 前把 en0 置 nil（通过 custom ServiceAdvertiser 回调模拟竞态）。
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric,
                serviceAdvertiser: DropWiFiOnAdvertise { wifiIP.set(nil) })
            let sourceWithAdv = CarPlaySameDeviceSource(
                identityStore: ReadyIdentityStore(), activator: activator,
                config: CarPlaySameDeviceConfig(advertisesAirPlayService: true))
            let advActivities = AtomicBox<[SourceActivity]>([])
            sourceWithAdv.observeActivity { act in advActivities.set(advActivities.get() + [act]) }
            _ = try await sourceWithAdv.start(prefer: .hd1080p30, env: env)
            let cleared = await waitUntil { advActivities.get().last?.isReconnectingWiFi == false }
            XCTAssertEqual(advActivities.get().first?.isReconnectingWiFi, true)
            XCTAssertTrue(cleared, "activateIAP2 初值为 .idle 时 observeActivity 必须把 activityBox 复位回 false")
            await sourceWithAdv.stop()
        }
    }

    /// 熄火后手机走进家门连上不同网段 Wi‑Fi（192.168.43.x → 192.0.2.x）时，
    /// 不补发 0x4301、不触发 3/6/9 s 重试与 4 s 出画后重关联，安静按 30 s 在线时限收场；
    /// 回到同一 `/24` 网段（192.168.43.231）时照常补发 0x4301 并恢复。
    func testPostConnectRecallDoesNotSendStartSessionOrReassociateOnDifferentSubnet() async throws {
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            synDelay: .milliseconds(100),
            startSessionRetryDelays: [.seconds(3), .seconds(6)],
            reassociateAfter: .milliseconds(2500),
            reassociatePollInterval: .milliseconds(100),
            controlLostDebounce: .seconds(1),
            maxControlLostResumes: 3,
            controlReconnectTimeout: .seconds(30),
            reconnectReassociateDelay: .seconds(4),
            reconnectReassociateCooldown: .seconds(60),
            maxReconnectReassociates: 3)

        // 1. 熄火断网后连上家里 Wi‑Fi（192.0.2.132，不同 /24）：一句 0x4301 不发、不踢重关联，30 s 安静收场。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() },
                currentLocalAddress: { wifiIP.get() },
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()

            wifiIP.set(nil)
            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            let debounce = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounce)
            clock.advance(by: .seconds(1))
            let sawRecall = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
            }
            XCTAssertTrue(sawRecall)

            // 离线 1 秒后走进家门连上 192.0.2.132：记录此刻已发包数，后续 35 秒一句都不许再发。
            clock.advance(by: .seconds(1))
            let countBeforeHomeWiFi = await host.startSessionCount()
            wifiIP.set("192.0.2.132")
            for _ in 0..<35 {
                if notes.snapshot().contains(where: {
                    $0.topic == "carplay.iap2.control_reconnect_timeout"
                }) {
                    break
                }
                clock.advance(by: .seconds(1))
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let timedOut = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" }
            }
            XCTAssertTrue(timedOut, "连上家网后应照常按 30 s 在线时限安静收场")
            let countAfterHomeWiFi = await host.startSessionCount()
            XCTAssertEqual(
                countAfterHomeWiFi, countBeforeHomeWiFi,
                "手机已切到家里不同 /24 网段时不得再发任何 0x4301（含补发与 3/6 s 重试）")
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                },
                "不同网段时 4 秒出画后重关联不得触发")
            await handle.deactivate()
        }

        // 2. 熄火断网后回到同一 /24 网段（192.168.43.231）：照常补发 0x4301 并接上。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() },
                currentLocalAddress: { wifiIP.get() },
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()

            wifiIP.set(nil)
            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            let debounce = await waitForNewTimer(.seconds(1), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounce)
            let beforeRecall = clock.scheduledCount
            clock.advance(by: .seconds(1))
            let sawRecall = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
            }
            XCTAssertTrue(sawRecall)
            let watchArmed = await clock.newTimer(since: beforeRecall, lasting: .seconds(1))
            XCTAssertTrue(watchArmed, "进入重连后应先挂上 watchReconnectTimeout 首拍 1 秒定时")

            let offline10 = await advanceScheduledSteps(
                10, of: .seconds(1), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline10)
            let countBeforeCarReturn = await host.startSessionCount()
            wifiIP.set("192.168.43.231")
            clock.advance(by: .seconds(1))
            let resent = await waitUntil { await host.startSessionCount() > countBeforeCarReturn }
            XCTAssertTrue(resent, "回到同一 /24 网段应照常补发 0x4301")
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()
            await handle.deactivate()
        }
    }

    /// `0x4301` 3/6/9 秒重发改为单链调度（前一只到点后再挂下一只）。
    /// - 进程挂起 ≥10 秒再醒来：同一毫秒只发 1 条（不并发连灌 3 条），后续仍隔 3 秒逐条发；
    /// - 正常未挂起时：触发时刻与 3 / 6 / 9 秒一字不差；
    /// - 非等距间隔（如 2 / 7 秒）按差值 2 s → 5 s 链式推进；
    /// - 链中收到控制连接（`notifyControlAccepted`）立刻取消后续重试。
    func testStartSessionRetriesAreChainedAcrossSuspendAndPreserveExactUninterruptedSchedule()
        async throws
    {
        // 1. 默认 3 / 6 / 9 s 遭遇进程挂起 10 秒再醒来：醒来瞬间只能发 1 条（retry=1），
        // retry=2 与 retry=3 必须从醒来时刻起各隔 3 秒发出。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: nil, clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    sessionStartTimeout: .seconds(20),
                    controlConnectTimeout: .seconds(45),
                    startSessionRetryDelays: [.seconds(3), .seconds(6), .seconds(9)]),
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:11:22:33:44:55",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

            let beforeFirst = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let firstSent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(firstSent)
            let retry1Armed = await clock.newTimer(since: beforeFirst, lasting: .seconds(3))
            XCTAssertTrue(retry1Armed, "首条 0x4301 发出后应挂上首只 3 秒重试定时")

            // 模拟进程挂起 10 秒醒来：原三只独立闹钟会同时到期连发 3 条（总数变 4）；链式只发 1 条（总数变 2）。
            let beforeWake = clock.scheduledCount
            clock.suspendAndWake(for: .seconds(10))
            let retry1Sent = await waitUntil { await host.startSessionCount() >= 2 }
            XCTAssertTrue(retry1Sent)
            try? await Task.sleep(nanoseconds: 25_000_000)
            let countOnWake = await host.startSessionCount()
            XCTAssertEqual(countOnWake, 2, "进程挂起 10 秒醒来同毫秒最多发 1 条重试，不得并发连发 3 条")
            let retriesOnWake = notes.snapshot().compactMap { note -> String? in
                guard note.topic == "carplay.iap2.msg", note["id"] == "0x4301" else { return nil }
                return note["retry"]
            }
            XCTAssertEqual(retriesOnWake, ["1"], "醒来瞬间只能记录 retry=1")

            let retry2Armed = await clock.newTimer(since: beforeWake, lasting: .seconds(3))
            XCTAssertTrue(retry2Armed, "retry=1 触发后应从醒来时刻起续挂 3 秒后的 retry=2")

            let beforeRetry2 = clock.scheduledCount
            clock.advance(by: .seconds(3))
            let retry2Sent = await waitUntil { await host.startSessionCount() == 3 }
            XCTAssertTrue(retry2Sent, "醒来后满 3 秒应发 retry=2")
            let retry3Armed = await clock.newTimer(since: beforeRetry2, lasting: .seconds(3))
            XCTAssertTrue(retry3Armed, "retry=2 触发后应续挂 3 秒后的 retry=3")

            clock.advance(by: .seconds(3))
            let retry3Sent = await waitUntil { await host.startSessionCount() == 4 }
            XCTAssertTrue(retry3Sent, "醒来后满 6 秒应发 retry=3")

            clock.advance(by: .seconds(10))
            try? await Task.sleep(nanoseconds: 20_000_000)
            let countAfterAll = await host.startSessionCount()
            XCTAssertEqual(countAfterAll, 4, "3 条重发完成后不得再发第 4 条")
            await handle.deactivate()
        }

        // 2. 无挂起常规流逝：触发时刻必须与 3 / 6 / 9 秒一字不差（差 1 ms 不发、满 1 ms 立刻发）。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: nil, clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    startSessionRetryDelays: [.seconds(3), .seconds(6), .seconds(9)]))
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:11:22:33:44:56",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

            let beforeFirst = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let firstSent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(firstSent)
            let armed1 = await clock.newTimer(since: beforeFirst, lasting: .seconds(3))
            XCTAssertTrue(armed1)

            for step in 1...3 {
                clock.advance(by: .milliseconds(2999))
                try? await Task.sleep(nanoseconds: 10_000_000)
                let beforeTick = await host.startSessionCount()
                XCTAssertEqual(beforeTick, step, "第 \(step) 次重试前 1 ms 不得提前发")
                clock.advance(by: .milliseconds(1))
                let fired = await waitUntil { await host.startSessionCount() == step + 1 }
                XCTAssertTrue(fired, "第 \(step) 次重试应在恰好满 \(step * 3) 秒时发出")
            }
            await handle.deactivate()
        }

        // 3. 非等距表 [2s, 7s]（差值 2s → 5s）+ 链中接入控制口取消后续重试。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: nil, clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    startSessionRetryDelays: [.seconds(2), .seconds(7)]))
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:11:22:33:44:57",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

            let beforeFirst = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let firstSent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(firstSent)
            let armed1 = await clock.newTimer(since: beforeFirst, lasting: .seconds(2))
            XCTAssertTrue(armed1)

            let beforeWake = clock.scheduledCount
            clock.suspendAndWake(for: .seconds(10))
            let retry1 = await waitUntil { await host.startSessionCount() == 2 }
            XCTAssertTrue(retry1)
            let armed2 = await clock.newTimer(since: beforeWake, lasting: .seconds(5))
            XCTAssertTrue(armed2, "[2s, 7s] 在 retry=1 触发后应续挂差值 5 秒的 retry=2")

            // 链中途控制连接接入 → 立刻取消尚未到点的 5 秒重试。
            await handle.notifyControlAccepted()
            clock.advance(by: .seconds(10))
            try? await Task.sleep(nanoseconds: 20_000_000)
            let countAfterAccepted = await host.startSessionCount()
            XCTAssertEqual(countAfterAccepted, 2, "控制口接入后应撤掉链上未到点的后续重试")
            await handle.deactivate()
        }
    }

    /// 个人热点（无 `currentWiFiAddress`）出画后 30 s 重连时限统一走 1 秒步进：
    /// - 锁屏长通话（进程挂起 60 s）醒来只计 1 步，不当场秒杀重连，手机回来仍能恢复；
    /// - 手机真不回来时，满 30 秒活跃步进后正常以 `control_reconnect_timeout` 收场。
    func testHotspotReconnectTimeoutStepsByOneSecondAndDoesNotKillCastOnSuspendWake() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "172.20.10.1",
            wifi: nil, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                startSessionRetryDelays: [],
                reassociateAfter: nil,
                controlLostDebounce: .seconds(1),
                maxControlLostResumes: 3,
                controlReconnectTimeout: .seconds(30),
                reconnectReassociateDelay: nil),
            currentWiFiAddress: nil,
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:11:22:33:44:58",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

        clock.advance(by: .milliseconds(100))
        let firstSent = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(firstSent)
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 1. 出画后断连 → 去抖 1 秒进入重连 → 模拟锁屏通话进程挂起 60 秒再醒来：
        // 不得在醒来瞬间秒杀判超时，应仅计 1 步并允许手机回连恢复。
        let beforeDebounce1 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce1 = await clock.newTimer(since: beforeDebounce1, lasting: .seconds(1))
        XCTAssertTrue(debounce1)
        let beforeReconnect1 = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawReconnect1 = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
        }
        XCTAssertTrue(sawReconnect1)
        let firstStepArmed = await clock.newTimer(since: beforeReconnect1, lasting: .seconds(1))
        XCTAssertTrue(firstStepArmed, "个人热点重连也应按 1 秒步进挂表，而不是单次 30 秒闹钟")

        let beforeWake = clock.scheduledCount
        clock.suspendAndWake(for: .seconds(60))
        let nextStepArmed = await clock.newTimer(since: beforeWake, lasting: .seconds(1))
        XCTAssertTrue(nextStepArmed, "进程挂起 60 秒醒来后应续挂下一拍 1 秒步进")
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" },
            "进程挂起 60 秒醒来不得秒杀重连超时")

        // 手机随即回连成功 → 恢复投屏。
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 2. 再次断开且手机真不回来：满 29 拍活跃步进仍不超时，第 30 拍超时收场。
        let beforeDebounce2 = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce2 = await clock.newTimer(since: beforeDebounce2, lasting: .seconds(1))
        XCTAssertTrue(debounce2)
        let beforeReconnect2 = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawReconnect2 = await waitUntil {
            notes.snapshot().filter { $0.topic == "carplay.iap2.reconnect_started" }.count == 2
        }
        XCTAssertTrue(sawReconnect2)
        let step1Armed = await clock.newTimer(since: beforeReconnect2, lasting: .seconds(1))
        XCTAssertTrue(step1Armed)

        for step in 1...29 {
            let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed, "第 \(step) 拍后应继续挂下一拍 1 秒步进")
            if !rearmed { break }
        }
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" },
            "未满 30 秒不得提前超时")

        clock.advance(by: .seconds(1))
        let timedOut = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" }
        }
        XCTAssertTrue(timedOut, "满 30 拍活跃步进后应触发 control_reconnect_timeout")
        await handle.deactivate()
    }

    /// 个人热点、组合根照常给了 `currentWiFiAddress`（App 里一直给）：这个回调只认 Wi‑Fi 那块网卡，手机开着
    /// 个人热点、没连别的 Wi‑Fi 时一直答 nil。投屏用的网络是热点，不是 Wi‑Fi——重连时限照样要数：手机不回来，
    /// 满 30 拍以 `control_reconnect_timeout` 收场，不能因为「Wi‑Fi 没连着」一拍都不数、一直停在恢复中。
    func testHotspotReconnectTimeoutStillCountsWhenTheWiFiProbeAlwaysSaysOffline() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "172.20.10.1",
            wifi: nil, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                startSessionRetryDelays: [],
                reassociateAfter: nil,
                controlLostDebounce: .seconds(1),
                maxControlLostResumes: 3,
                controlReconnectTimeout: .seconds(30),
                reconnectReassociateDelay: nil),
            currentWiFiAddress: { nil },
            currentLocalAddress: { "172.20.10.1" },
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:11:22:33:44:59",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))

        clock.advance(by: .milliseconds(100))
        let firstSent = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(firstSent)
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        let beforeDebounce = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounce = await clock.newTimer(since: beforeDebounce, lasting: .seconds(1))
        XCTAssertTrue(debounce)
        let beforeReconnect = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawReconnect = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
        }
        XCTAssertTrue(sawReconnect)
        let firstStepArmed = await clock.newTimer(since: beforeReconnect, lasting: .seconds(1))
        XCTAssertTrue(firstStepArmed)

        for step in 1...29 {
            let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed, "第 \(step) 拍后应继续挂下一拍 1 秒步进")
            if !rearmed { break }
        }
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" },
            "未满 30 秒不得提前超时")

        clock.advance(by: .seconds(1))
        let timedOut = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" }
        }
        XCTAssertTrue(timedOut, "个人热点下满 30 拍应触发 control_reconnect_timeout")
        await handle.deactivate()
    }

    // MARK: - 手机没等我们请就自己连进来的那种
    //
    // 上一次投屏请过手机、它还在连，这一次的口一开它就进来了（App 重开后自动开投就是这样）：`0x4300` 到的时候
    // 控制口已经接入，这一遍我们一条 `0x4301` 都没发过。投屏途中若 Wi‑Fi 短断导致控制口断开，
    // 若只记「再请手机」而不实际补发 `0x4301`、也不复位连接态，画面就会一直停在最后一幅上。

    func testAPhoneThatConnectedUnaskedCanBeAskedBackAfterItDrops() throws {
        let signer = StubAuthSigner()
        var session = try makeIdentifiedSession(signer: signer)
        session.markControlAccepted()
        let available = session.receive(
            try makeHostPacket(
                seq: 4, session: 1, msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable)),
            signer: signer)
        XCTAssertFalse(Self.asksThePhone(available), "控制口已经接入，用不着请")
        XCTAssertFalse(session.hasRequestedSession)
        session.markControlConnected()
        XCTAssertTrue(session.makeResendStartSession().outboundFrames.isEmpty, "连着的时候不请")

        session.markControlDisconnectedForReconnect()

        XCTAssertFalse(session.isControlConnected, "断了还当它连着的话，等它回来的时限、重发都不动")
        XCTAssertFalse(session.isControlAccepted)
        XCTAssertEqual(session.phase, .identified, "还没请过：回到「识别过了」那一步")
        let asked = session.makeResendStartSession()
        let message = try decodeSingleControlMessage(from: try XCTUnwrap(asked.outboundFrames.first))
        XCTAssertEqual(message.id, IAP2AccessoryMessages.startCarPlaySession)
        XCTAssertTrue(session.hasRequestedSession, "这是头一回真的请它")
        XCTAssertEqual(session.phase, .sessionRequested)
    }

    /// 还没出画面就断了的也一样：接入的时候 `0x4300` 已经到过，断了以后不会再来一条，得我们自己请。
    func testAPhoneThatConnectedUnaskedAndLeftBeforeThePictureCanBeAsked() throws {
        let signer = StubAuthSigner()
        var session = try makeIdentifiedSession(signer: signer)
        session.markControlAccepted()
        let available = session.receive(
            try makeHostPacket(
                seq: 4, session: 1, msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable)),
            signer: signer)
        XCTAssertFalse(Self.asksThePhone(available), "控制口已经接入，用不着请")

        session.markControlLost()

        XCTAssertTrue(Self.asksThePhone(session.makeResendStartSession()))
        XCTAssertTrue(session.hasRequestedSession)
    }

    /// 手机还没说过「车载界面可用」就不能请它（发了它也不认）；断了以后状态照样要复位，它一说就请。
    func testAPhoneThatNeverSaidCarPlayIsAvailableIsAskedOnceItSaysSo() throws {
        let signer = StubAuthSigner()
        var session = try makeIdentifiedSession(signer: signer)
        session.markControlAccepted()
        session.markControlConnected()

        session.markControlDisconnectedForReconnect()

        XCTAssertFalse(session.isControlConnected)
        XCTAssertTrue(session.makeResendStartSession().outboundFrames.isEmpty, "它还没说可用")
        XCTAssertFalse(session.hasRequestedSession)
        let available = session.receive(
            try makeHostPacket(
                seq: 4, session: 1, msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable)),
            signer: signer)
        XCTAssertTrue(Self.asksThePhone(available))
        XCTAssertTrue(available.events.contains(.sessionRequested))
    }

    func testAPhoneThatConnectedUnaskedIsAskedBackWhenItDropsAfterThePictureAndTheWaitEndsAtTheLimit()
        async throws
    {
        let rig = try await PhoneThatConnectedUnasked.start()
        let askedAtTheStart = await rig.host.startSessionCount()
        XCTAssertEqual(askedAtTheStart, 0, "前提：这一遍开头没请过手机")

        let stepArmed = await rig.dropAfterThePicture()
        XCTAssertTrue(stepArmed, "等它回来的时限要走起来（每秒一拍）")
        let asked = await waitUntil { await rig.host.startSessionCount() == 1 }
        XCTAssertTrue(asked, "断了要请它回来")
        // 那一笔记录是那一包发出去之后才写的：等到它（四路挤着跑时偶尔读早了）。
        let notes = rig.notes
        let noted = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.msg" && $0["dir"] == "out" && $0["id"] == "0x4301"
                    && $0["reconnect"] == "1"
            }
        }
        XCTAssertTrue(noted)

        for step in 1...29 {
            let rearmed = await rig.clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed, "第 \(step) 拍后接着挂下一拍")
            if !rearmed { break }
        }
        XCTAssertFalse(rig.notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" })
        rig.clock.advance(by: .seconds(1))
        let ended = await rig.endedAtTheLimit()
        XCTAssertEqual(ended, "control_reconnect_timeout", "它不回来，等满时限就收场，不停在最后一幅上")
        await rig.handle.deactivate()
    }

    func testAPhoneThatConnectedUnaskedAndComesBackWhenAskedCarriesOn() async throws {
        let rig = try await PhoneThatConnectedUnasked.start()
        let recalling = AtomicBox<Bool>(false)
        await rig.handle.observeActivity { recalling.set($0.isRecallingPhone) }

        let stepArmed = await rig.dropAfterThePicture()
        XCTAssertTrue(stepArmed)
        let asked = await waitUntil { await rig.host.startSessionCount() == 1 }
        XCTAssertTrue(asked)
        XCTAssertTrue(recalling.get())

        await rig.handle.notifyControlAccepted()
        await rig.handle.notifyControlConnected()

        XCTAssertFalse(recalling.get())

        // 再断一次：时限重新走起来（上一回的撤干净了才挂得上新的），照样请它。
        let again = await rig.dropAfterThePicture()
        XCTAssertTrue(again)
        let askedAgain = await waitUntil { await rig.host.startSessionCount() == 2 }
        XCTAssertTrue(askedAgain)
        XCTAssertTrue(recalling.get())
        await rig.handle.deactivate()
    }

    /// 配件连接那一头还没说「车载界面可用」手机就连进来、出了画面：断了以后请不了它，可是等它回来的时限照样
    /// 要走，等的时候它说了可用就当场请。
    func testAPhoneThatDropsBeforeCarPlayWasAnnouncedStillHasItsWaitLimitedAndIsAskedWhenAnnounced()
        async throws
    {
        let rig = try await PhoneThatConnectedUnasked.start(announcesCarPlay: false)

        let stepArmed = await rig.dropAfterThePicture()
        XCTAssertTrue(stepArmed, "请不了它，时限也要走起来")
        let nothingSent = await rig.host.startSessionCount()
        XCTAssertEqual(nothingSent, 0)

        try await rig.host.sayCarPlayIsAvailable()
        let asked = await waitUntil { await rig.host.startSessionCount() == 1 }
        XCTAssertTrue(asked, "它一说可用就请")

        for step in 1...29 {
            let rearmed = await rig.clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed, "第 \(step) 拍后接着挂下一拍")
            if !rearmed { break }
        }
        rig.clock.advance(by: .seconds(1))
        let ended = await rig.endedAtTheLimit()
        XCTAssertEqual(ended, "control_reconnect_timeout")
        await rig.handle.deactivate()
    }

    func testAPhoneThatConnectedUnaskedAndLeftBeforeThePictureIsAsked() async throws {
        let rig = try await PhoneThatConnectedUnasked.start(reachesThePicture: false)

        let beforeDebounce = rig.clock.scheduledCount
        await rig.handle.notifyControlLost(stillGone: { true })
        let debounce = await rig.clock.newTimer(since: beforeDebounce, lasting: .seconds(1))
        XCTAssertTrue(debounce)
        rig.clock.advance(by: .seconds(1))

        let asked = await waitUntil { await rig.host.startSessionCount() == 1 }
        XCTAssertTrue(asked, "它走了以后不会再来一条 0x4300，得我们请")
        await rig.handle.deactivate()
    }

    private static func asksThePhone(_ output: IAP2AccessorySession.StepOutput) -> Bool {
        output.events.contains { if case .messageSent(id: 0x4301, _) = $0 { true } else { false } }
    }

    /// 手机先自己连进控制口、配件连接后握手、出了画面的一次投屏（个人热点那种接法：不看本机 Wi‑Fi 地址，
    /// 不重发、不重新关联，只剩「请一次、等满时限」）。
    private struct PhoneThatConnectedUnasked {
        let clock: VirtualClock
        let host: VirtualIAP2Host
        let notes: NoteRecorder
        let handle: IAP2ActivationHandle

        static func start(
            announcesCarPlay: Bool = true, reachesThePicture: Bool = true
        ) async throws -> PhoneThatConnectedUnasked {
            let clock = VirtualClock()
            let host = VirtualIAP2Host(stallBeforeCarPlayAvailable: !announcesCarPlay)
            let notes = NoteRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "172.20.10.1",
                wifi: nil, clock: clock,
                timings: IAP2SameDeviceActivator.Timings(
                    synDelay: .milliseconds(100),
                    startSessionRetryDelays: [],
                    reassociateAfter: nil,
                    controlLostDebounce: .seconds(1),
                    maxControlLostResumes: 3,
                    controlReconnectTimeout: .seconds(30),
                    reconnectReassociateDelay: nil),
                currentWiFiAddress: nil,
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:11:22:33:44:59",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: true))
            let rig = PhoneThatConnectedUnasked(clock: clock, host: host, notes: notes, handle: handle)
            // 手机先进来：配件连接这时还没开始握手。
            await handle.notifyControlAccepted()
            clock.advance(by: .milliseconds(100))
            let settled = await rig.until {
                notes.snapshot().contains {
                    $0.topic
                        == (announcesCarPlay ? "carplay.iap2.carplay_available" : "carplay.iap2.identified")
                }
            }
            XCTAssertTrue(settled, "配件连接没握完手")
            if reachesThePicture { await handle.notifyControlConnected() }
            return rig
        }

        /// 出了画面之后控制口断了，过完去抖那一秒。给出「等它回来的时限」头一拍挂上了没有。
        func dropAfterThePicture() async -> Bool {
            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            guard await clock.newTimer(since: beforeDebounce, lasting: .seconds(1)) else { return false }
            let beforeRecall = clock.scheduledCount
            let recalls = notes.snapshot().filter { $0.topic == "carplay.iap2.reconnect_started" }.count
            clock.advance(by: .seconds(1))
            let recalled = await until {
                notes.snapshot().filter { $0.topic == "carplay.iap2.reconnect_started" }.count == recalls + 1
            }
            guard recalled else { return false }
            return await clock.newTimer(since: beforeRecall, lasting: .seconds(1))
        }

        /// 到时限那一笔记了之后，激活器说它是为什么完的。那一笔没等到就给 nil——不去读事件流：没人收场的话
        /// 那条流不会完，用例会挂住而不是红。
        func endedAtTheLimit() async -> String? {
            let noted = await until {
                notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" }
            }
            guard noted else { return nil }
            for await event in handle.events {
                if case .ended(let reason) = event { return reason }
            }
            return nil
        }

        private func until(_ condition: @Sendable () -> Bool) async -> Bool {
            for _ in 0..<400 {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return false
        }
    }

    // MARK: - Helpers

    private func makeLinkedSession(signer: any CarPlayAuthSigner) throws -> IAP2AccessorySession {
        var session = IAP2AccessorySession(
            parameters: IAP2AccessorySession.Parameters(
                accessoryName: "CastLink", deviceID: "11:22:33:44:55:66",
                localAddress: "192.168.43.2", controlPort: 7000, wifi: nil))
        _ = session.begin()
        let hostSYN = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn, sequence: 1, acknowledgement: 0x10,
            session: 0, payload: IAP2AccessoryMessages.initialSYNPayload
        ).encoded()
        _ = session.receive(hostSYN, signer: signer)
        return session
    }

    /// 链路、认证、识别都过了，只差 `0x4300`；下一条主机包用 `seq: 4`。
    private func makeIdentifiedSession(signer: any CarPlayAuthSigner) throws -> IAP2AccessorySession {
        var session = try makeLinkedSession(signer: signer)
        _ = session.receive(
            try makeHostPacket(seq: 2, session: 1, msg: IAP2ControlMessage(id: 0xAA05)), signer: signer)
        _ = session.receive(
            try makeHostPacket(seq: 3, session: 1, msg: IAP2ControlMessage(id: 0x1D02)), signer: signer)
        XCTAssertEqual(session.phase, .identified)
        return session
    }

    private func makeHostPacket(seq: UInt8, session: UInt8, msg: IAP2ControlMessage) throws -> Data {
        try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: seq, acknowledgement: 0x10,
            session: session, payload: try msg.encoded()
        ).encoded()
    }

    private func decodeSingleControlMessage(from linkFrame: Data) throws -> IAP2ControlMessage {
        var decoder = IAP2LinkDecoder()
        let events = try decoder.append(linkFrame)
        guard case .packet(let packet) = events.first else {
            throw ProtocolError.malformed("expected link packet")
        }
        return try IAP2ControlMessage.decode(packet.payload)
    }

    /// 改用 `VirtualClock.advance(by:thenAwaitTimer:)` 按同一只定时器的 `ordinal > mark && remaining == step` 判新挂表，
    /// 彻底杜绝 3 s 重试余数 1 s 与另一起定时并发递增 `scheduledCount` 互相误放行。
    private func advanceScheduledSteps(
        _ count: Int, of step: TimeSpan, on clock: VirtualClock,
        waitAfterLast: Bool = false
    ) async -> Bool {
        for index in 0..<count {
            if index == 0 {
                guard await clock.newTimer(since: 0, lasting: step) else {
                    return false
                }
            }
            if index + 1 < count || waitAfterLast {
                guard await clock.advance(by: step, thenAwaitTimer: step) else {
                    return false
                }
            } else {
                clock.advance(by: step)
            }
        }
        return true
    }

    /// 浏览器模式手动开投（`allowsWiFiSwitch == true`）下：
    /// 1a. 已知保存网段与当前不同：不拦 `wifi_subnet_mismatch`，照发 `0x4301`、置 `isSwitchingWiFi=true`、
    /// 记 `carplay.iap2.wifi_switch trigger=subnet_mismatch`，30 s 内连入清状态，满 30 s 归 `wifiCredentialsFailed`；
    /// 1b. 首次发后 1.5 s 内 `en0` 掉网：不报 `wifiNameMismatch`，转入 30 s 换网等待并在回网时补发 `reassoc=returned`；
    /// 2. 自动连接（`allowsWiFiSwitch == false`）：照旧拦 `wifi_subnet_mismatch`（0 发 `0x4301`）；
    /// 3. 配置 Wi‑Fi 与当前一致：不置 `isSwitchingWiFi`，秒连与原行为一致；
    /// 4. 起投时手机无 Wi‑Fi（`en0 == nil`）：置 `isSwitchingWiFi=true`、记 `trigger=no_wifi`、照常按 3/6/9/14/20 s 重发并满 30 s 收场。
    func testBrowserWiFiSwitchAllowsDifferentSubnetDroppedAndNoWiFiWhileAutoStillBlocks() async throws {
        let targetWiFi = try IAP2WiFiParameters(ssid: "OtherCarNet", password: "secretpassword", channel: 36)
        let switchTimings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: false,
            allowsWiFiSwitch: true)
        let autoTimings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: false,
            allowsWiFiSwitch: false)

        // 1a. 已知网段不一致（192.0.2.x != 192.168.43.0/24）：allowsWiFiSwitch=true 不拦，30 s 超时归 wifiCredentialsFailed；
        // allowsWiFiSwitch=false（自动连）立刻以 wifiNameMismatch 拦截、0 发 0x4301。
        do {
            let store = CarPlayLastReportedWiFiStore(store: InMemoryKeyValueStore())
            store.remember(ssid: "OtherCarNet")
            store.rememberSubnet("192.168.43", for: "OtherCarNet")

            // 自动连（allowsWiFiSwitch == false）：照旧拦，0 发 0x4301。
            let autoClock = VirtualClock()
            let autoHost = VirtualIAP2Host()
            let autoNotes = NoteRecorder()
            let autoActivator = IAP2SameDeviceActivator(
                transport: autoHost, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: targetWiFi, clock: autoClock, timings: autoTimings,
                currentWiFiAddress: { "192.0.2.132" }, lastReportedWiFi: store, notes: autoNotes)
            let autoHandle = try await autoActivator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            XCTAssertEqual(autoHandle.endingBeforeFirstPicture, .wifiNameMismatch)
            let autoCount = await autoHost.startSessionCount()
            XCTAssertEqual(autoCount, 0, "自动连接不得替用户换网")
            XCTAssertTrue(autoNotes.snapshot().contains { $0.topic == "carplay.iap2.wifi_subnet_mismatch" })

            // 手动开投（allowsWiFiSwitch == true）：不拦，记 trigger=subnet_mismatch，满 30 s 归 wifiCredentialsFailed。
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.0.2.132")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: targetWiFi, clock: clock, timings: switchTimings,
                currentWiFiAddress: { wifiIP.get() }, lastReportedWiFi: store, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            XCTAssertEqual(activities.latest()?.isSwitchingWiFi, true, "已知网段不同时起手即置 isSwitchingWiFi")

            let beforeSend = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent, "手动开投允许换网时应照发 0x4301")
            let switchTimerArmed = await waitForNewTimer(.seconds(30), on: clock, after: beforeSend)
            XCTAssertTrue(switchTimerArmed, "应挂上 30 秒换网超时定时器")
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_switch" && $0["trigger"] == "subnet_mismatch"
                })
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_subnet_mismatch" })

            // 满 25 s 不收场；满 30 s 以 wifiCredentialsFailed 收场且保留 isSwitchingWiFi=true。
            clock.advance(by: .seconds(25))
            try? await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertNil(handle.endingBeforeFirstPicture)
            clock.advance(by: .seconds(5))
            let timedOut = await waitUntil { handle.endingBeforeFirstPicture == .wifiCredentialsFailed }
            XCTAssertTrue(timedOut, "满 30 秒未连上目标 Wi‑Fi 应以 wifiCredentialsFailed 收场")
            XCTAssertEqual(activities.latest()?.isSwitchingWiFi, true, "超时收场前保留 isSwitchingWiFi 不闪回")
            XCTAssertTrue(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_switch_timeout" })
        }

        // 1b. 首次发后 0.3 s en0 掉网（未记过网段）：allowsWiFiSwitch=true 转 30 s 换网等待（不在 8.5 s 报 wifiNameMismatch），
        // 第 10 s 切到新网段 IP 后立即补发 reassoc=returned 并连入成功、清 isSwitchingWiFi=false。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.0.2.132")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: targetWiFi, clock: clock, timings: switchTimings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            let beforeFirst = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            let pollArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeFirst)
            XCTAssertTrue(pollArmed)
            let watched2 = await advanceScheduledSteps(
                2, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(watched2)

            let beforeDrop = clock.scheduledCount
            wifiIP.set(nil)
            clock.advance(by: .milliseconds(100))
            let sawSwitch = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_switch" && $0["trigger"] == "dropped"
                }
            }
            XCTAssertTrue(sawSwitch, "1.5 s 内 en0 掉网应转入换网等待而非报名称错")
            XCTAssertEqual(activities.latest()?.isSwitchingWiFi, true)
            let switchPollArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeDrop)
            XCTAssertTrue(switchPollArmed)

            // 跨越旧的 8.5 s 错名确认窗（推进 10 s）仍不报失败。
            let offline100 = await advanceScheduledSteps(
                100, of: .milliseconds(100), on: clock, waitAfterLast: true)
            XCTAssertTrue(offline100)
            XCTAssertNil(handle.endingBeforeFirstPicture, "允许换网时 10 s 内不得误报 wifiNameMismatch")
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_name_mismatch" })

            // 第 10.3 s 手机加入目标 Wi‑Fi 拿到新网段 IP → 当场补发 reassoc=returned → 手机连入清状态。
            wifiIP.set("192.168.43.88")
            clock.advance(by: .milliseconds(100))
            let sawReturned = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
                }
            }
            XCTAssertTrue(sawReturned, "换网入网后应立即补发 reassoc=returned 0x4301")
            await handle.notifyControlAccepted()
            XCTAssertEqual(activities.latest()?.isSwitchingWiFi, false, "连入控制口后清 isSwitchingWiFi")
            await handle.deactivate()
        }

        // 3. 配的 Wi‑Fi 与当前一致（无网段失配、未掉网）：不置 isSwitchingWiFi，秒连行为与现状完全一致。
        do {
            let store = CarPlayLastReportedWiFiStore(store: InMemoryKeyValueStore())
            store.remember(ssid: "OtherCarNet")
            store.rememberSubnet("10.0.0", for: "OtherCarNet")
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: targetWiFi, clock: clock, timings: switchTimings,
                currentWiFiAddress: { "10.0.0.42" }, lastReportedWiFi: store, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            await handle.notifyControlAccepted()
            XCTAssertFalse(activities.snapshot().contains { $0.isSwitchingWiFi }, "同网秒连不得置 isSwitchingWiFi")
            XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.wifi_switch" })
            await handle.deactivate()
        }

        // 4. 起投时手机无 Wi‑Fi（en0 == nil）：置 isSwitchingWiFi=true、记 trigger=no_wifi、
        // 离线期间仍按 3/6/9 s 重发 0x4301，满 30 s 未连入以 wifiCredentialsFailed 收场。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: targetWiFi, clock: clock, timings: switchTimings,
                currentWiFiAddress: { nil }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            XCTAssertEqual(activities.latest()?.isSwitchingWiFi, true, "无 Wi‑Fi 起投应置 isSwitchingWiFi")

            let beforeSend = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            let timer30Armed = await waitForNewTimer(.seconds(30), on: clock, after: beforeSend)
            XCTAssertTrue(timer30Armed)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_switch" && $0["trigger"] == "no_wifi"
                })

            // 无 Wi‑Fi 期间重发不得被跳过（与 allowsWiFiSwitch=false 区分）。
            let retry1Armed = await waitForNewTimer(.seconds(3), on: clock, after: beforeSend)
            XCTAssertTrue(retry1Armed)
            clock.advance(by: .seconds(3))
            let resent = await waitUntil { await host.startSessionCount() == 2 }
            XCTAssertTrue(resent, "无 Wi‑Fi 换网等待期间 3 s 重发应照常发出")

            clock.advance(by: .seconds(27))
            let timedOut = await waitUntil { handle.endingBeforeFirstPicture == .wifiCredentialsFailed }
            XCTAssertTrue(timedOut, "无 Wi‑Fi 满 30 s 未连上应以 wifiCredentialsFailed 收场")
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_switch_timeout" && $0["wifiBack"] == "0"
                })
        }

        // 5. 起投瞬间本机仍有 Wi‑Fi 地址，但在发出首包 0x4301 前已掉空：
        // watchWiFiAndReassociate 读到 initialWiFiAddress == nil 时仍须进入换网等待（30 s），
        // 不得退回 15 s 的 not_on_wifi_initially 路径。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let wifiIP = AtomicBox<String?>("192.0.2.10")
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: targetWiFi, clock: clock, timings: switchTimings,
                currentWiFiAddress: { wifiIP.get() }, notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }
            XCTAssertFalse(activities.latest()?.isSwitchingWiFi ?? false, "起投时有网，尚未进入换网")

            // 首包发出前本机 Wi‑Fi 掉空。
            wifiIP.set(nil)
            let beforeSend = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            let timer30Armed = await waitForNewTimer(.seconds(30), on: clock, after: beforeSend)
            XCTAssertTrue(timer30Armed, "发首包时发现无网仍应挂满 30 s 换网超时")
            XCTAssertEqual(activities.latest()?.isSwitchingWiFi, true)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_switch" && $0["trigger"] == "no_wifi"
                })
            XCTAssertFalse(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["reason"] == "not_on_wifi_initially"
                })

            clock.advance(by: .seconds(30))
            let timedOut = await waitUntil { handle.endingBeforeFirstPicture == .wifiCredentialsFailed }
            XCTAssertTrue(timedOut)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.wifi_switch_timeout" && $0["wifiBack"] == "0"
                })
        }
    }

    /// 出画后控制口断开、手机已切到其他网段时，记 `reconnect_started` 后应明记跳过原因，且不补发 0x4301。
    func testReconnectSkippedOnDifferentSubnetRecordsNoteWithoutSendingStartSession() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifiIP = AtomicBox<String?>("192.168.43.230")
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings(
            controlLostDebounce: .milliseconds(500),
            reconnectReassociateDelay: .milliseconds(400),
            maxReconnectReassociates: 2)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: wifi, clock: clock, timings: timings,
            currentWiFiAddress: { wifiIP.get() },
            currentLocalAddress: { wifiIP.get() },
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

        clock.advance(by: .milliseconds(100))
        let sent = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sent)
        await handle.notifyControlAccepted()
        await handle.notifyControlConnected()

        // 切到不同 /24 网段后触发控制口断开：去抖后记 reconnect_started，随后明记 skipped 并不发新 0x4301。
        wifiIP.set("192.0.2.132")
        let beforeDebounce = clock.scheduledCount
        await handle.notifyControlLost(stillGone: { true })
        let debounceArmed = await waitForNewTimer(.milliseconds(500), on: clock, after: beforeDebounce)
        XCTAssertTrue(debounceArmed)
        clock.advance(by: .milliseconds(500))

        let sawSkipped = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate"
                    && $0["step"] == "skipped"
                    && $0["reason"] == "reconnect_network_changed"
                    && $0["count"] == "1"
            }
        }
        XCTAssertTrue(sawSkipped, "异网段跳过重连补发与重踢时必须记 carplay.iap2.reassociate skipped")
        let countAfterSkip = await host.startSessionCount()
        XCTAssertEqual(countAfterSkip, 1, "异网段跳过后不得再补发 0x4301")
        await handle.deactivate()
    }

    /// 自动重关联步 A 与步 B 遇到构造出的出站帧为空时，均须记明 `aborted_empty_frame` 原因并清回状态。
    func testAutoReassociateRecordsAbortedEmptyFrameForStepAAndStepB() async throws {
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword1", channel: 36)

        // 1. 步 A：未曾收到 0x4300 时触发重连重关联，makeCustomStartSession 返回空帧，应记 step_a 中止。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host(stallBeforeCarPlayAvailable: true)
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let timings = IAP2SameDeviceActivator.Timings(
                reassociateAfter: .milliseconds(500),
                reassociatePreDisassociateDelay: .milliseconds(0),
                controlLostDebounce: .milliseconds(500),
                reconnectReassociateDelay: .milliseconds(400),
                maxReconnectReassociates: 2)
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { "192.168.43.230" },
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            clock.advance(by: .milliseconds(100))
            let identified = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.identified" }
            }
            XCTAssertTrue(identified)
            await handle.notifyControlAccepted()
            await handle.notifyControlConnected()

            let beforeDebounce = clock.scheduledCount
            await handle.notifyControlLost(stillGone: { true })
            let debounceArmed = await waitForNewTimer(.milliseconds(500), on: clock, after: beforeDebounce)
            XCTAssertTrue(debounceArmed)
            clock.advance(by: .milliseconds(500))
            let sawRecall = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.iap2.reconnect_started" }
            }
            XCTAssertTrue(sawRecall)

            let stableSteps = await advanceScheduledSteps(
                4, of: .milliseconds(100), on: clock, waitAfterLast: false)
            XCTAssertTrue(stableSteps)
            let sawStepAAborted = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate"
                        && $0["step"] == "aborted_empty_frame"
                        && $0["reason"] == "step_a"
                }
            }
            XCTAssertTrue(sawStepAAborted, "步 A 空帧退出必须记 aborted_empty_frame reason=step_a")
            XCTAssertEqual(activities.latest()?.isReconnectingWiFi, false)
            await handle.deactivate()
        }

        // 2. 步 B：步 A 发出后，步 B 读到的本机地址超长无法编码导致返回空帧，应记 step_b 中止并清状态。
        do {
            let clock = VirtualClock()
            let host = VirtualIAP2Host()
            let notes = NoteRecorder()
            let activities = ActivityRecorder()
            let localAddress = AtomicBox<String?>("127.0.0.1")
            let wifiIP = AtomicBox<String?>("192.168.43.230")
            let timings = IAP2SameDeviceActivator.Timings(
                reassociateAfter: .milliseconds(500),
                reassociatePreDisassociateDelay: .milliseconds(0),
                reassociateWaitTimeout: .milliseconds(200),
                reassociatePollInterval: .milliseconds(100))
            let activator = IAP2SameDeviceActivator(
                transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
                wifi: wifi, clock: clock, timings: timings,
                currentWiFiAddress: { wifiIP.get() },
                currentLocalAddress: { localAddress.get() },
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                    controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
            await handle.observeActivity { activities.append($0) }

            let beforeFirst = clock.scheduledCount
            clock.advance(by: .milliseconds(100))
            let sent = await waitUntil { await host.startSessionCount() == 1 }
            XCTAssertTrue(sent)
            let pollArmed = await waitForNewTimer(.milliseconds(100), on: clock, after: beforeFirst)
            XCTAssertTrue(pollArmed)

            // 步 A 触发前把 currentLocalAddress 切换为超长不可编码串（步 A 不读它，步 B 读它）。
            localAddress.set(String(repeating: "a", count: 70_000))
            let watchSteps = await advanceScheduledSteps(
                5, of: .milliseconds(100), on: clock, waitAfterLast: false)
            XCTAssertTrue(watchSteps)
            let sawDisassoc = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
                }
            }
            XCTAssertTrue(sawDisassoc)

            wifiIP.set(nil)
            let sawStepBAborted = await waitUntil {
                clock.advance(by: .milliseconds(100))
                return notes.snapshot().contains {
                    $0.topic == "carplay.iap2.reassociate"
                        && $0["step"] == "aborted_empty_frame"
                        && $0["reason"] == "step_b"
                }
            }
            XCTAssertTrue(sawStepBAborted, "步 B 空帧退出必须记 aborted_empty_frame reason=step_b")
            XCTAssertEqual(activities.latest()?.isReconnectingWiFi, false)
            await handle.deactivate()
        }
    }

    /// 调试版与发布版均不得在 `carplay.iap2.session_requested` 或其他诊断记录中写入明文 SSID。
    func testSessionRequestedNetworkFieldAlwaysUsesDigestAndNeverLogsPlaintextSSID() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let secretSSID = "PlaintextHomeSSID-9988"
        let wifi = try IAP2WiFiParameters(ssid: secretSSID, password: "SecretPassword9988", channel: 36)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: wifi, clock: clock, notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))

        clock.advance(by: .milliseconds(100))
        let noted = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(noted)
        let reqNote = try XCTUnwrap(
            notes.snapshot().first { $0.topic == "carplay.iap2.session_requested" })
        XCTAssertEqual(reqNote["network"], IAP2SameDeviceActivator.networkDigest(secretSSID))
        XCTAssertTrue(reqNote["network"]?.hasPrefix("sha256:") == true)
        let allFields = notes.snapshot().flatMap { $0.fields.map { "\($0.name)=\($0.value)" } }
            .joined(separator: " ")
        XCTAssertFalse(allFields.contains(secretSSID), "诊断记录中绝不得出现明文 Wi‑Fi 名称")
        XCTAssertFalse(allFields.contains("SecretPassword9988"), "诊断记录中绝不得出现明文密码")
        await handle.deactivate()
    }

    func testStartSessionSkipReasonCoversNotReadyAlreadyConnectedAndFailed() throws {
        var session = IAP2AccessorySession(
            parameters: .init(
                accessoryName: "CastLink", deviceID: "02:43:4C:53:44:01",
                localAddress: "127.0.0.1", controlPort: 7000, wifi: nil))
        XCTAssertEqual(session.phaseDiagnosticName, "idle")
        XCTAssertEqual(session.startSessionSkipReason(), "not_ready")

        let signer = StubAuthSigner()
        session = try makeIdentifiedSession(signer: signer)
        _ = session.receive(
            try makeHostPacket(
                seq: 4, session: 1,
                msg: IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable)),
            signer: signer)
        XCTAssertEqual(session.phaseDiagnosticName, "session_requested")
        session.markControlConnected()
        XCTAssertEqual(session.phaseDiagnosticName, "control_connected")
        XCTAssertEqual(session.startSessionSkipReason(), "already_connected")
        XCTAssertTrue(session.makeResendStartSession().outboundFrames.isEmpty)

        _ = session.receive(
            try IAP2LinkPacket(
                control: IAP2LinkPacket.Control.rst, sequence: 5, acknowledgement: 0, session: 1,
                payload: Data()
            ).encoded(), signer: signer)
        XCTAssertEqual(session.phaseDiagnosticName, "failed")
        XCTAssertEqual(session.startSessionSkipReason(), "failed")
    }

    func testWiFiSwitchPollSkippedIsNotedWhenWiFiProbeMissing() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "password12", channel: 36)
        let store = CarPlayLastReportedWiFiStore(store: InMemoryKeyValueStore())
        store.rememberSubnet("192.168.43.1", for: "Car-AP")
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: wifi, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                startSessionRetryDelays: [],
                reassociateAfter: nil,
                allowsWiFiSwitch: true,
                wifiSwitchTimeout: .seconds(0)),
            currentWiFiAddress: { "10.0.1.5" },
            lastReportedWiFi: store,
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        clock.advance(by: .milliseconds(100))
        let sawSkipped = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.wifi_switch_poll_skipped" && $0["reason"] == "no_time_left"
            }
        }
        XCTAssertTrue(sawSkipped, "换网轮询因无剩余时长跳过时应留诊断记录")
        await handle.deactivate()
    }

    func testResendSkippedOfflineIsNotedOnceAcrossConsecutiveRetries() async throws {
        let clock = VirtualClock()
        let host = VirtualIAP2Host()
        let notes = NoteRecorder()
        let ip = AtomicBox<String?>("192.168.43.2")
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "password12", channel: 36)
        let activator = IAP2SameDeviceActivator(
            transport: host, signer: StubAuthSigner(), localAddress: "127.0.0.1",
            wifi: wifi, clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(100),
                startSessionRetryDelays: [.seconds(3), .seconds(6)],
                reassociateAfter: nil),
            currentWiFiAddress: { ip.get() },
            notes: notes)
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "02:43:4C:53:44:01",
                controlPort: 7000, prefer: .hd1080p30, usesPersonalHotspot: false))
        let beforeFirst = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let sentFirst = await waitUntil { await host.startSessionCount() == 1 }
        XCTAssertTrue(sentFirst)
        let armed1 = await waitForNewTimer(.seconds(3), on: clock, after: beforeFirst)
        XCTAssertTrue(armed1)

        // Wi‑Fi 离线后触发第 1、2 次重发均应跳过，且连续同因跳过只记 1 笔防刷屏。
        ip.set(nil)
        let beforeRetry2 = clock.scheduledCount
        clock.advance(by: .seconds(3))
        let armed2 = await waitForNewTimer(.seconds(3), on: clock, after: beforeRetry2)
        XCTAssertTrue(armed2)
        clock.advance(by: .seconds(3))
        let sawSkipped = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.resend_skipped" && $0["reason"] == "offline"
            }
        }
        XCTAssertTrue(sawSkipped, "离线跳过重试时应记录 carplay.iap2.resend_skipped")
        try? await Task.sleep(nanoseconds: 25_000_000)
        let offlineSkips = notes.snapshot().filter {
            $0.topic == "carplay.iap2.resend_skipped" && $0["reason"] == "offline"
        }
        XCTAssertEqual(offlineSkips.count, 1, "连续同因离线跳过应去重只记 1 笔")
        await handle.deactivate()
    }

    private func waitForNewTimer(
        _ delay: TimeSpan, on clock: VirtualClock, after before: Int
    ) async -> Bool {
        await clock.newTimer(since: before, lasting: delay)
    }

    private func waitUntil(
        attempts: Int = 200, condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }
}

// MARK: - Test Doubles

private struct ReadyIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct PreHoldFailingStartTransport: IAP2ByteTransport {
    struct StartFailure: Error {}
    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        throw StartFailure()
    }
    func send(_ data: Data) async throws {}
    func stop() async {}
}

private struct DropWiFiOnStartTransport: IAP2ByteTransport {
    let inner: VirtualIAP2Host
    let onStart: @Sendable () -> Void

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        onStart()
        return try await inner.start(identifier: identifier, transportType: transportType)
    }

    func send(_ data: Data) async throws { try await inner.send(data) }
    func stop() async { await inner.stop() }
}

private struct DropWiFiOnAdvertise: ServiceAdvertiser {
    let onAdvertise: @Sendable () -> Void

    func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        onAdvertise()
        return NoopRegistration()
    }

    private struct NoopRegistration: ServiceRegistration {
        func update(txt: [String: String]) async throws {}
        func cancel() async {}
    }
}

private struct StubAuthSigner: CarPlayAuthSigner {
    let fakeChain = Data([0xDE, 0xAD, 0xBE, 0xEF])

    func certificateChain() throws -> Data { fakeChain }

    func sign(challenge: Data) throws -> Data {
        Data([0x53, 0x49, 0x47]) + challenge
    }
}

private struct FailingAuthSigner: CarPlayAuthSigner {
    struct SignerError: Error {}
    func certificateChain() throws -> Data { throw SignerError() }
    func sign(challenge: Data) throws -> Data { throw SignerError() }
}

private final class NoteRecorder: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) {
        lock.withLock { entries.append(note) }
    }

    func snapshot() -> [DiagnosticNote] {
        lock.withLock { entries }
    }
}

private final class ActivityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SourceActivity] = []

    func append(_ value: SourceActivity) {
        lock.withLock { values.append(value) }
    }

    func latest() -> SourceActivity? {
        lock.withLock { values.last }
    }

    func snapshot() -> [SourceActivity] {
        lock.withLock { values }
    }
}

private final class AtomicBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { value = initial }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}

/// 仿真本机 iOS iAP2 对端：自动完成 Presence → SYN → 认证 → 识别 → 0x4300 → 收取 0x4301。
private actor VirtualIAP2Host: IAP2ByteTransport {
    private let stallBeforeCarPlayAvailable: Bool
    private let carPlayAvailableParams: [IAP2ControlParam]
    private let rejectIdentificationParamIDs: [UInt16]?
    private var decoder = IAP2LinkDecoder()
    private var continuation: AsyncStream<Data>.Continuation?
    private var hostSeq: UInt8 = 1
    private var stops = 0
    private var startedTransportType: UInt8?
    private var startSessionMessage: IAP2ControlMessage?
    private var startSessionMessages: [IAP2ControlMessage] = []
    private var startSessionMessagesCount = 0
    private var failNextSend = false
    private var onNextSend: (@Sendable () async -> Void)?

    init(
        stallBeforeCarPlayAvailable: Bool = false,
        carPlayAvailableParams: [IAP2ControlParam] = [],
        rejectIdentificationParamIDs: [UInt16]? = nil
    ) {
        self.stallBeforeCarPlayAvailable = stallBeforeCarPlayAvailable
        self.carPlayAvailableParams = carPlayAvailableParams
        self.rejectIdentificationParamIDs = rejectIdentificationParamIDs
    }

    func setFailNextSend(_ fail: Bool) {
        failNextSend = fail
    }

    func setOnNextSend(_ hook: (@Sendable () async -> Void)?) {
        onNextSend = hook
    }

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        startedTransportType = transportType
        let (stream, cont) = AsyncStream<Data>.makeStream()
        continuation = cont
        return stream
    }

    func lastTransportType() -> UInt8? { startedTransportType }

    func send(_ data: Data) async throws {
        if let hook = onNextSend {
            onNextSend = nil
            await hook()
        }
        if failNextSend {
            failNextSend = false
            throw TransportError.closed
        }
        for event in try decoder.append(data) {
            switch event {
            case .presence:
                continuation?.yield(IAP2LinkPacket.presence)
            case .packet(let packet):
                if (packet.control & IAP2LinkPacket.Control.syn) != 0 {
                    let syn = try IAP2LinkPacket(
                        control: IAP2LinkPacket.Control.syn, sequence: nextSeq(),
                        acknowledgement: packet.sequence, session: 0,
                        payload: IAP2AccessoryMessages.initialSYNPayload
                    ).encoded()
                    continuation?.yield(syn)
                    try sendHostMessage(IAP2ControlMessage(id: IAP2AccessoryMessages.requestCertificate))
                } else if !packet.payload.isEmpty {
                    let msg = try IAP2ControlMessage.decode(packet.payload)
                    switch msg.id {
                    case IAP2AccessoryMessages.certificateResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(
                                id: IAP2AccessoryMessages.requestChallenge,
                                parameters: [IAP2ControlParam(id: 0, value: Data([9, 8, 7, 6]))]))
                    case IAP2AccessoryMessages.challengeResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded))
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification))
                    case IAP2AccessoryMessages.identificationInformation:
                        if let rejected = rejectIdentificationParamIDs {
                            try sendHostMessage(
                                IAP2ControlMessage(
                                    id: IAP2AccessoryMessages.identificationRejected,
                                    parameters: rejected.map {
                                        IAP2ControlParam(id: $0, value: Data())
                                    }))
                        } else {
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.identificationAccepted))
                            if !stallBeforeCarPlayAvailable {
                                try sendHostMessage(
                                    IAP2ControlMessage(
                                        id: IAP2AccessoryMessages.carPlayAvailable,
                                        parameters: carPlayAvailableParams))
                            }
                        }
                    case IAP2AccessoryMessages.startCarPlaySession:
                        startSessionMessage = msg
                        startSessionMessages.append(msg)
                        startSessionMessagesCount += 1
                        try acknowledge(packet)
                    default:
                        break
                    }
                }
            }
        }
    }

    func stop() async {
        stops += 1
        continuation?.finish()
        continuation = nil
    }

    /// `stallBeforeCarPlayAvailable` 的主机到这时才报「车载界面可用」。
    func sayCarPlayIsAvailable() throws {
        try sendHostMessage(
            IAP2ControlMessage(
                id: IAP2AccessoryMessages.carPlayAvailable, parameters: carPlayAvailableParams))
    }

    func stopCount() -> Int { stops }
    func receivedStartSession() -> IAP2ControlMessage? { startSessionMessage }
    func receivedStartSessions() -> [IAP2ControlMessage] { startSessionMessages }
    func startSessionCount() -> Int { startSessionMessagesCount }

    private func nextSeq() -> UInt8 {
        defer { hostSeq &+= 1 }
        return hostSeq
    }

    private func sendHostMessage(_ message: IAP2ControlMessage) throws {
        let frame = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: nextSeq(),
            acknowledgement: 0x10, session: 1, payload: try message.encoded()
        ).encoded()
        continuation?.yield(frame)
    }

    /// 真手机在链路层对每一句 `0x4301` 都单独回一个确认（只有 9 字节包头、不带消息）。真机记录里 60 条会话有
    /// 57 条收到的字节数正好是握手的 230 字节加上每发一句 9 字节（另外 3 条少一个确认：没等到就收场了）——连
    /// 暂停 107 秒之后请不回来的那一回也是：链路那一层照应不误，只是手机不来连。假手机照这个样子回，用例才
    /// 不会把「链路上有字节」当成手机有了回音。
    private func acknowledge(_ packet: IAP2LinkPacket) throws {
        let frame = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: hostSeq, acknowledgement: packet.sequence,
            session: 0, payload: Data()
        ).encoded()
        continuation?.yield(frame)
    }
}

private actor SilentEOFActivator: SameDeviceActivator {
    private var continuation: AsyncStream<SameDeviceActivatorEvent>.Continuation?
    private var deactivations = 0

    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        let (stream, cont) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        self.continuation = cont
        return Handle(events: stream) { [weak self] in
            await self?.recordDeactivation()
        }
    }

    func closeStreamWithoutEndedEvent() {
        continuation?.finish()
        continuation = nil
    }

    func deactivatedCount() -> Int { deactivations }

    private func recordDeactivation() {
        deactivations += 1
        continuation?.finish()
        continuation = nil
    }

    private struct Handle: SameDeviceActivationHandle {
        let events: AsyncStream<SameDeviceActivatorEvent>
        let onDeactivate: @Sendable () async -> Void

        func deactivate() async {
            await onDeactivate()
        }
    }
}

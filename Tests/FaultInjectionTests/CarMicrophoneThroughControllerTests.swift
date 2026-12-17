import BinaryPlist
import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 车上的麦克风送给手机，整条从 App 的控制器走一遍：手机在车载界面里要麦克风的声音
/// → CarPlay 接收端（`CarPlayLoopbackSource`）说「要」→ 编排器让亿连宿请车机开录 → 虚拟车机照真接收端的样子
/// 每包 30 毫秒地送 → 编排器切成整 20 毫秒 → 接收端封包送回手机 → 脚本手机拆包解密，拿到的采样和车机录的
/// 一个不差。手机不要了，车机收到停录。
///
/// 这条路在设置里「通话和 Siri 使用车机」开着（默认）的那一遍投屏才有，环境里把 `relaysMicrophone` 打开（调试
/// 启动参数）的不看设置；那一项关着的那一条也在这里：手机照样要，车机一次都不会被请去录。
///
/// 每一段都是真的那份代码，两头是仿真的（脚本手机、虚拟车机）；接收端走的是它内置的那条路（声音经那条按字节
/// 流的声音连接回手机），真机上是外面给的 UDP 通道——那一段的接线不在这里。真机实车上验过（亿连，Siri 和通话）。
final class CarMicrophoneThroughControllerTests: XCTestCase {
    private static let sourceID = SourceID("carplay.loopback")
    /// 16 kHz 单声道 PCM 的格式位。
    private static let pcm16k: UInt64 = 16
    /// 手机要麦克风时这一路 SETUP 里多带的两项（`dataPort` 是手机收麦克风声音的口）。
    private static let asking: [String: BinaryPlist.Value] = [
        "input": .bool(true), "dataPort": .integer(6002),
    ]
    /// 手机这一路声音的流号。
    private static let streamID: UInt64 = 22

    private struct Rig {
        /// 车机每次被请去录就送这么多包（30 毫秒一包）：两包 60 毫秒正好三块 20 毫秒。接收端那头排着没送出去的
        /// 最多留 4 块，车机这里是一口气发的，所以不多发——这里不看丢块。
        static let packetsPerRequest = 2

        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let controller: CastController
        let phone: ScriptedCarPlayPhone
        /// 开投之前把设置里「通话和 Siri 使用车机」拨成什么；nil 是不去碰（默认开）。
        let voiceThroughCar: Bool?

        init(relaysMicrophone: Bool, voiceThroughCar: Bool? = nil) {
            self.voiceThroughCar = voiceThroughCar
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true, microphonePackets: Self.packetsPerRequest)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let source = SourceOption(id: CarMicrophoneThroughControllerTests.sourceID) {
                CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            }
            var environment = CastEnvironment(
                runtime: env, sinks: [EasyConnReverseSink(inviteCooldown: nil)], sources: [source],
                store: InMemoryKeyValueStore(),
                reconnect: ReconnectPolicy(maxReconnects: 4, backoff: .milliseconds(0)))
            environment.relaysMicrophone = relaysMicrophone
            controller = CastController(environment)
            self.car = car
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
        }

        /// 手填车机的地址投过去，等车机连上、车载界面的接收端听上；然后手机打进来。
        func castAndTakeTheCall() async throws -> ScriptedCarPlayPhone.Call {
            if let voiceThroughCar {
                await controller.updateSettings(CastSettings(voiceThroughCar: voiceThroughCar))
            }
            try await controller.cast(toHost: "car", port: 10930, via: SinkID("easyconn.reverse"))
            let (controller, notes, clock) = (self.controller, self.notes, self.clock)
            let drift = clock.slowDrift()
            try await waitUntil("车机连上、接收端听上，等手机的车载界面") {
                drift.next()
                let snapshot = await controller.snapshot
                if snapshot.lastFailure != nil { return true }
                guard case .starting? = snapshot.session?.phase else { return false }
                return notes.notes(about: "carplay.receiver.listening").count
                    == notes.notes(about: "cast.start").count
            }
            let failure = await controller.snapshot.lastFailure
            XCTAssertNil(failure, "没投起来")
            return try await phone.callAtTheAnnouncedSize()
        }

        /// 手机在流 100 上起一路声音、向车要麦克风的声音（叫 Siri 时的样子），并把声音连接连上来。
        func askForTheMicrophone(_ call: ScriptedCarPlayPhone.Call) async throws
            -> ScriptedCarPlayPhone.AudioLine
        {
            let ports = try await phone.startAudio(
                call, type: 100, audioType: "speechRecognition",
                streamID: CarMicrophoneThroughControllerTests.streamID,
                formatBits: CarMicrophoneThroughControllerTests.pcm16k,
                extra: CarMicrophoneThroughControllerTests.asking)
            let audioPort = try XCTUnwrap(ports, "接收端接下了这一路").dataPort
            return try await phone.openAudioLine(
                call, port: audioPort, streamID: CarMicrophoneThroughControllerTests.streamID)
        }

        /// 记录里某个主题的每一笔，只留 `state`。
        func states(_ topic: String) -> [String] { notes.notes(about: topic).compactMap { $0["state"] } }

        func finish() async {
            await controller.stopCasting()
            await phone.shutdown()
        }
    }

    private static func samples(_ pcm: Data) -> [Int16] {
        let bytes = [UInt8](pcm)
        return stride(from: 0, to: bytes.count - 1, by: 2).map {
            Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)
        }
    }

    func testWhatTheCarsMicrophoneHearsReachesThePhoneSampleForSample() async throws {
        let rig = Rig(relaysMicrophone: true)
        let call = try await rig.castAndTakeTheCall()
        let line = try await rig.askForTheMicrophone(call)

        let car = rig.car
        try await waitUntil("车机被请去按 16 kHz 录") { await car.mirror.microphoneCommands == ["start 16000"] }
        // 车机两包 30 毫秒 → 三块 20 毫秒 → 手机收到三包。
        try await waitUntil("手机收到三包麦克风的声音") { line.packets.count == 3 }
        let inlet = PhoneMicrophoneInlet(
            sharedSecret: try XCTUnwrap(call.sharedSecret), connectionID: Self.streamID)
        let opened = try line.packets.map { try inlet.open($0) }
        XCTAssertEqual(opened.map(\.sequence), [0, 1, 2])
        XCTAssertEqual(opened.map(\.payload.count), [640, 640, 640], "16 kHz 的 20 毫秒")
        let heard = Self.samples(opened.reduce(into: Data()) { $0.append($1.littleEndianPCM) })
        let recorded = (0..<960).map { VirtualEasyConnCar.microphoneSample($0, sampleRate: 16_000) }
        XCTAssertEqual(heard, recorded, "手机拿到的每一个采样就是车机录的那一个，先后也一样")
        XCTAssertEqual(rig.notes.notes(about: "session.microphone").first?["rate"], "16000")

        // 手机不要了（声音连接关了）：编排器叫宿停录，车机收到。
        await line.close()
        try await waitUntil("车机收到停录") { await car.mirror.microphoneCommands == ["start 16000", "stop"] }
        let notes = rig.notes
        try await waitUntil("编排器记了停") {
            notes.notes(about: "session.microphone").contains { $0["state"] == "stopped" }
        }
        let stopped = try XCTUnwrap(rig.notes.notes(about: "session.microphone").last)
        XCTAssertEqual(
            [stopped["state"], stopped["rate"], stopped["chunks"], stopped["why"]],
            ["stopped", "16000", "3", "released"])
        XCTAssertEqual(rig.states("session.microphone"), ["started", "stopped"])
        XCTAssertEqual(rig.states("easyconn.mic"), ["started", "stopped"])

        await rig.finish()
        let commands = await car.mirror.microphoneCommands
        XCTAssertEqual(commands, ["start 16000", "stop"], "已经停着：收尾不再发")
    }

    /// 什么都没拨过（设置里那一项默认开、环境里的开关没开）：手机一要，车机就被请去录，声音送到手机。
    func testWithTheSettingAtItsDefaultTheCarsMicrophoneReachesThePhone() async throws {
        let rig = Rig(relaysMicrophone: false)
        let call = try await rig.castAndTakeTheCall()
        let line = try await rig.askForTheMicrophone(call)

        let car = rig.car
        try await waitUntil("车机被请去按 16 kHz 录") { await car.mirror.microphoneCommands == ["start 16000"] }
        try await waitUntil("手机收到三包麦克风的声音") { line.packets.count == 3 }
        XCTAssertEqual(rig.states("session.microphone"), ["started"])
        await line.close()
        try await waitUntil("车机收到停录") { await car.mirror.microphoneCommands == ["start 16000", "stop"] }
        await rig.finish()
    }

    /// 设置里那一项关着、环境里的开关也没开：手机照样要，车机一次都不会被请去录。
    func testWithTheSettingOffThePhoneMayAskButTheCarIsNeverToldToRecord() async throws {
        let rig = Rig(relaysMicrophone: false, voiceThroughCar: false)
        let call = try await rig.castAndTakeTheCall()
        let line = try await rig.askForTheMicrophone(call)

        // 接收端认出了手机在要（它自己记了一笔），内容源这头是「要」——只是没有人去问它。
        let (notes, car) = (rig.notes, rig.car)
        try await waitUntil("接收端认出手机在要麦克风") {
            !notes.notes(about: "carplay.receiver.microphone").isEmpty
        }
        await line.close()
        await rig.finish()

        let commands = await car.mirror.microphoneCommands
        XCTAssertEqual(commands, [], "那一项关着：车机一次都没被请去录")
        XCTAssertEqual(rig.notes.notes(about: "session.microphone").count, 0)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mic").count, 0)
        XCTAssertEqual(line.packets.count, 0, "手机什么也没收到")
    }
}

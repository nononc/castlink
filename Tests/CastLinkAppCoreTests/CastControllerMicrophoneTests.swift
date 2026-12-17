import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 一开始就要麦克风（16 kHz）的源：画面照 `RecordingSource` 出一帧，另记下被订了几次、收到了哪些块。
private final class WishingSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("wishing")
    private let lock = NSLock()
    private var currentInner: RecordingSource?
    private var received: [MicrophoneAudio] = []
    private var subscriptions = 0
    private let wish = StateBroadcast<MicrophoneRequest?>(initial: MicrophoneRequest(sampleRate: 16000))

    var capabilities: SourceCapabilities { RecordingSource(frameCount: 1, keepOpen: true).capabilities }
    var delivered: [MicrophoneAudio] { lock.withLock { received } }
    var subscriptionCount: Int { lock.withLock { subscriptions } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let inner = RecordingSource(frameCount: 1, keepOpen: true)
        lock.withLock { currentInner = inner }
        return try await inner.start(prefer: prefer, env: env)
    }

    func inject(_ event: InputEvent) async {
        if let inner = lock.withLock({ currentInner }) { await inner.inject(event) }
    }
    func stop() async {
        if let inner = lock.withLock({ currentInner }) { await inner.stop() }
    }

    func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        lock.withLock { subscriptions += 1 }
        return wish.subscribe()
    }

    func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {
        lock.withLock { received.append(audio) }
    }
}

/// 有麦克风的接收端：记下被要求按什么采样率开录，录到的声音由用例喂。
private final class MicrophoneSink: ProjectionSink, @unchecked Sendable {
    let id = SinkID("with.microphone")
    let recordsMicrophone = true
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: false, sendsInput: false)

    private let lock = NSLock()
    private var rates: [Int] = []
    private var recording: AsyncStream<Data>.Continuation?
    private var format = NegotiatedFormat(
        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    private var activeFormats: StateBroadcast<NegotiatedFormat>?

    /// 依次被要求开录的采样率。
    var asked: [Int] { lock.withLock { rates } }
    /// 车机送来一段录音。
    func record(_ bytes: Data) { _ = lock.withLock { recording }?.yield(bytes) }

    /// 模拟接收端中途切换画面尺寸（下一次连接也沿用新尺寸）。
    func changeFormat(to newFormat: NegotiatedFormat) {
        let broadcast = lock.withLock { () -> StateBroadcast<NegotiatedFormat>? in
            format = newFormat
            return activeFormats
        }
        broadcast?.send(newFormat)
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let broadcast = lock.withLock { () -> StateBroadcast<NegotiatedFormat> in
            let next = StateBroadcast<NegotiatedFormat>(initial: format)
            activeFormats = next
            return next
        }
        return Session(owner: self, formats: broadcast)
    }

    fileprivate func startRecording(sampleRate: Int) -> AsyncStream<Data> {
        var made: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { made = $0 }
        lock.withLock {
            rates.append(sampleRate)
            recording = made
        }
        return stream
    }

    fileprivate func endRecording() {
        let open = lock.withLock { () -> AsyncStream<Data>.Continuation? in
            defer { recording = nil }
            return recording
        }
        open?.finish()
    }

    private struct Session: SinkSession {
        let owner: MicrophoneSink
        let formats: StateBroadcast<NegotiatedFormat>
        var negotiated: NegotiatedFormat {
            formats.current
                ?? NegotiatedFormat(
                    width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
        }
        var formatChanges: AsyncStream<NegotiatedFormat> { formats.subscribe() }
        let inputEvents = AsyncStream<InputEvent> { _ in }

        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {
            formats.finish()
            owner.endRecording()
        }
        func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? {
            owner.startRecording(sampleRate: sampleRate)
        }
        func stopMicrophone() async { owner.endRecording() }
    }
}

/// 麦克风那条反着走的路从控制器这一层看：设置里「通话和 Siri 使用车机」（默认开）开着、声音又经投屏走的那一遍，
/// 接收端录到的声音穿过包着源和宿的那几层，整块交到真正的源手里；关着的那一遍谁都不去问内容源、也不叫接收端
/// 开录。环境里的开关（`CastEnvironment.relaysMicrophone`，调试启动参数用）开着的不看设置。
final class CastControllerMicrophoneTests: XCTestCase {
    /// 每次造内容源时控制器交过来的那一份（这一次投屏的选择）。
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [SourceRequest] = []
        func append(_ request: SourceRequest) { lock.withLock { requests.append(request) } }
        var all: [SourceRequest] { lock.withLock { requests } }
    }

    private struct Rig {
        let sink = MicrophoneSink()
        let source = WishingSource()
        let requests = Requests()
        let controller: CastController

        /// - Parameter relaysMicrophone: `nil` 是不去碰环境里的那个开关（看默认值）。
        /// - Parameter bluetoothPorts: 手机这一刻声音出口里的端口标识（`CastEnvironment.bluetoothAudioPortUIDs`）；
        ///   `nil` 是不给这个口子。
        init(relaysMicrophone: Bool?, bluetoothPorts: [String]? = nil) {
            let source = source
            let option = SourceOption(
                id: source.id,
                makeFor: { [requests] request in
                    requests.append(request)
                    return source
                })
            var environment = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [sink], sources: [option], store: InMemoryKeyValueStore())
            if let relaysMicrophone { environment.relaysMicrophone = relaysMicrophone }
            if let bluetoothPorts { environment.bluetoothAudioPortUIDs = { bluetoothPorts } }
            controller = CastController(environment)
        }

        func castUntilStreaming() async throws {
            try await controller.cast(toHost: "car", port: 7000, via: sink.id)
            try await waitUntil("出画面") {
                guard case .streaming? = await controller.snapshot.session?.phase else { return false }
                return true
            }
        }
    }

    /// 设置里那一项关着、环境里的开关也没开：不转。环境里的开关默认是关的。
    func testWithTheSettingOffTheMicrophoneIsNotRelayedUnlessTheEnvironmentSaysSo() async throws {
        XCTAssertFalse(
            CastEnvironment(
                runtime: RuntimeEnv(
                    clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [], sources: [], store: InMemoryKeyValueStore()
            ).relaysMicrophone)

        for relays in [Bool?.none, .some(false)] {
            let rig = Rig(relaysMicrophone: relays)
            await rig.controller.updateSettings(CastSettings(voiceThroughCar: false))
            try await rig.castUntilStreaming()
            for _ in 0..<50 { await Task.yield() }
            XCTAssertEqual(rig.source.subscriptionCount, 0, "那一项关着：不去问内容源要不要麦克风")
            XCTAssertEqual(rig.sink.asked, [], "也不叫接收端开录")
            await rig.controller.stopCasting()
            XCTAssertEqual(rig.source.subscriptionCount, 0)
            XCTAssertEqual(rig.sink.asked, [])
        }
    }

    /// 环境里的开关开着（调试启动参数）：设置里那一项关着也转。
    func testWithTheSwitchOnTheCarsRecordingReachesTheRealSourceThroughEveryWrapper() async throws {
        let rig = Rig(relaysMicrophone: true)
        await rig.controller.updateSettings(CastSettings(voiceThroughCar: false))
        try await rig.castUntilStreaming()
        try await waitUntil("接收端按内容源要的采样率开录") { rig.sink.asked == [16000] }

        // 16 kHz：30 毫秒 960 字节一包，两包 60 毫秒正好三块 20 毫秒（640 字节）。
        let sound = Data((0..<1920).map { UInt8($0 % 251) })
        rig.sink.record(sound.prefix(960))
        rig.sink.record(sound.suffix(960))
        try await waitUntil("三块交到源手里") { rig.source.delivered.count == 3 }
        XCTAssertEqual(rig.source.delivered.map(\.sampleRate), [16000, 16000, 16000])
        XCTAssertEqual(rig.source.delivered.map(\.pcm.count), [640, 640, 640])
        XCTAssertEqual(rig.source.delivered.reduce(into: Data()) { $0.append($1.pcm) }, sound)

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.sink.asked, [16000])
    }

    /// 设置里的「通话和 Siri 使用车机」默认开：什么都没拨过、「投屏时传输声音」开着的那一遍就转麦克风，录到的
    /// 声音交到源手里；「投屏时传输声音」关着的那一遍即便这一项开着也不转、不请接收端录；这一项关着的不转。
    func testTheVoiceSettingRelaysTheMicrophoneByDefaultAndOnlyWhileAudioIsCarried() async throws {
        let rig = Rig(relaysMicrophone: false)
        XCTAssertTrue(CastSettings().voiceThroughCar, "默认开")

        // 1. 什么都没拨过 → 转。
        try await rig.castUntilStreaming()
        try await waitUntil("接收端按内容源要的采样率开录") { rig.sink.asked == [16000] }
        rig.sink.record(Data((0..<640).map { UInt8($0 % 251) }))
        try await waitUntil("一块交到源手里") { rig.source.delivered.count == 1 }
        await rig.controller.stopCasting()

        // 2. 这一项开着 + 传输声音关着 → 不问内容源、不请接收端录。
        await rig.controller.updateSettings(CastSettings(sendsAudio: false, voiceThroughCar: true))
        var beforeSubscriptions = rig.source.subscriptionCount
        var beforeAsked = rig.sink.asked
        try await rig.castUntilStreaming()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.source.subscriptionCount, beforeSubscriptions, "不传声音时不订阅麦克风请求")
        XCTAssertEqual(rig.sink.asked, beforeAsked, "不传声音时不请接收端录")
        await rig.controller.stopCasting()

        // 3. 这一项关着 + 传输声音开着 → 不转。
        await rig.controller.updateSettings(CastSettings(sendsAudio: true, voiceThroughCar: false))
        beforeSubscriptions = rig.source.subscriptionCount
        beforeAsked = rig.sink.asked
        try await rig.castUntilStreaming()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.source.subscriptionCount, beforeSubscriptions, "这一项关着：不订阅麦克风请求")
        XCTAssertEqual(rig.sink.asked, beforeAsked, "这一项关着：不请接收端录")
        await rig.controller.stopCasting()
    }

    /// 这一项对下一次投屏生效：投屏进行中拨动它之后接收端换格式重来——重来属于同一趟投屏，麦克风转不转照开投
    /// 那一刻的值，不得在开着时因中途拨关而断麦，也不得在关着时因中途拨开而误转；真正收场后下一趟才换。
    func testFormatRestartKeepsTheVoiceSettingAsItWasWhenTheCastBegan() async throws {
        let rig = Rig(relaysMicrophone: false)

        // 1. 开着起投 → 投屏中拨关 → 接收端换尺寸触发重来：仍须继续转麦克风。
        var settings = CastSettings(sendsAudio: true, voiceThroughCar: true)
        await rig.controller.updateSettings(settings)
        try await rig.castUntilStreaming()
        try await waitUntil("首趟开录") { rig.sink.asked == [16000] }

        settings.voiceThroughCar = false
        await rig.controller.updateSettings(settings)
        let wider = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)
        rig.sink.changeFormat(to: wider)
        try await waitUntil("换格式重来并按新尺寸出画面") {
            guard case .streaming(let current)? = await rig.controller.snapshot.session?.phase else {
                return false
            }
            return current == wider
        }
        try await waitUntil("重来后的会话仍继续开录") { rig.sink.asked == [16000, 16000] }
        await rig.controller.stopCasting()

        // 2. 真正收场后再起新投屏（此时已关）→ 投屏中拨开 → 再次换格式重来：仍不得误转。
        let subscriptionsBeforeOffCast = rig.source.subscriptionCount
        try await rig.castUntilStreaming()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.source.subscriptionCount, subscriptionsBeforeOffCast, "新投屏按关生效，不订阅")
        XCTAssertEqual(rig.sink.asked, [16000, 16000])

        settings.voiceThroughCar = true
        await rig.controller.updateSettings(settings)
        let compact = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
        rig.sink.changeFormat(to: compact)
        try await waitUntil("第二次换格式重来出画面") {
            guard case .streaming(let current)? = await rig.controller.snapshot.session?.phase else {
                return false
            }
            return current == compact
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(
            rig.source.subscriptionCount, subscriptionsBeforeOffCast, "重来仍沿用关着的值，不误订阅")
        XCTAssertEqual(rig.sink.asked, [16000, 16000], "重来仍沿用关着的值，不误开录")
        await rig.controller.stopCasting()

        // 3. 再次收场后起投：中途拨开的那一下正式生效。
        try await rig.castUntilStreaming()
        try await waitUntil("下一次投屏生效后开录") { rig.sink.asked == [16000, 16000, 16000] }
        await rig.controller.stopCasting()
    }

    /// 实验功能「向手机报告车机蓝牙地址」同样对下一次投屏生效：接收端换格式重来的那一趟，报给手机的地址照开投
    /// 那一刻带的，不因投屏中途把那一项拨关而丢——丢了的话重来之后手机又去用车机的蓝牙通话，和重来之前不一样。
    /// 真正收场后下一趟才照新的。
    func testFormatRestartKeepsTheBluetoothAddressCarriedWhenTheCastBegan() async throws {
        // 这台接收端是手填地址连的、握手里不报编号：它名下不记蓝牙地址。带出去的是开投那一刻手机正用着的那台
        // 蓝牙音频设备的。
        let rig = Rig(relaysMicrophone: false, bluetoothPorts: ["AA:BB:CC:DD:EE:01-tacl"])
        var settings = CastSettings(sendsAudio: true, voiceThroughCar: true)
        settings.experiments.set(Experiments.carBluetoothAddress, on: true)
        await rig.controller.updateSettings(settings)

        try await rig.castUntilStreaming()
        XCTAssertEqual(rig.requests.all.last?.receiverBluetoothAddress, "AA:BB:CC:DD:EE:01", "前提：这一次带着")
        settings.experiments.set(Experiments.carBluetoothAddress, on: false)
        await rig.controller.updateSettings(settings)
        let wider = NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)
        rig.sink.changeFormat(to: wider)
        try await waitUntil("换格式重来并按新尺寸出画面") {
            guard case .streaming(let current)? = await rig.controller.snapshot.session?.phase else {
                return false
            }
            return current == wider
        }
        XCTAssertEqual(rig.requests.all.count, 2, "重来新造了一个内容源")
        XCTAssertEqual(
            rig.requests.all.last?.receiverBluetoothAddress, "AA:BB:CC:DD:EE:01", "重来的还是那一趟：照旧带着")
        XCTAssertEqual(rig.requests.all.last?.carriesVoice, true)
        await rig.controller.stopCasting()

        try await rig.castUntilStreaming()
        XCTAssertEqual(rig.requests.all.count, 3)
        XCTAssertNil(rig.requests.all.last?.receiverBluetoothAddress, "下一趟照新的：那一项关着，不带")
        await rig.controller.stopCasting()
    }
}

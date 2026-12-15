import CastLinkPorts
import Foundation

#if os(iOS)
import AVFoundation
#if canImport(CallKit)
import CallKit
#endif
#endif

/// 系统报告的通话与本应用的声音出口是两件事。Siri 也能用 HFP，挂断后出口也可能还没切回来。
/// 只保留种类，不存通话标识、方向、设备名或端口编号。
struct CallAudioTrace {
    enum Phone: String, Sendable {
        case unknown, idle, pending, connected, held
        var busy: Bool { self != .idle && self != .unknown }
    }

    enum Output: String, Sendable {
        case hfp, a2dp, ble, carAudio, speaker, receiver, headphones, airPlay, usb, other
    }

    struct Path: Equatable, Sendable {
        var call: Phone
        let outputs: Set<Output>
        /// 系统说另有应用在出声。不是哪一款应用，也不能据此说音乐在播放。
        let otherAudio: Bool?
        /// 路由通知还看得到输入端。免提只出现在输入端时，不把它伪装成输出。
        let usesHFP: Bool

        init(call: Phone, outputs: Set<Output>, otherAudio: Bool? = nil, handsFree: Bool? = nil) {
            self.call = call
            self.outputs = outputs
            self.otherAudio = otherAudio
            // 比较的是实际状态，不是这次有没有附带路由通知。
            usesHFP = handsFree ?? outputs.contains(.hfp)
        }

        var description: String {
            outputs.isEmpty ? "none" : outputs.map(\.rawValue).sorted().joined(separator: "+")
        }
    }

    enum Event: String, Sendable {
        case start, call, route, interruptionBegan, interruptionEnded, mediaReset, followUp
    }

    struct Window: Equatable, Sendable {
        let number: Int
        let since: Instant
        static let lastCheck = TimeSpan.seconds(5)
    }

    private var next = 0
    private(set) var last: Path?
    private(set) var window: Window?

    mutating func stop() {
        last = nil
        window = nil
    }

    /// 只要通话和路由中有一个变了就记。不以保活是否复播为前提，也不据此改变任何播放器状态。
    mutating func record(
        _ event: Event, _ path: Path, at now: Instant, resume: Bool? = nil, window expected: Window? = nil,
        previousHFP: Bool? = nil, callEnded: Bool = false
    ) -> DiagnosticNote? {
        guard (last == nil) == (event == .start) else { return nil }
        if event == .followUp {
            // 旧回调不能碰新窗口。当前回调却可能比接通通知先看见下一通忙线：
            // 让它照常更新 last 并撤掉旧窗口，下一次挂断才能从自己的时刻计时。
            guard let expected, window == expected else { return nil }
        }
        let wasHFP = previousHFP ?? (last?.usesHFP == true)
        let isHFP = path.usesHFP
        let hungUp = !path.call.busy && (last?.call.busy == true || (callEnded && window == nil))
        if event == .call || event == .route, last == path, wasHFP == isHFP, !hungUp { return nil }

        // 已退出过免提又重新进入：上一个窗口作废。挂断那一下出口才变成 HFP 的，仍从挂断起算。
        if path.call.busy || (!hungUp && !wasHFP && isHFP) {
            window = nil
        } else if hungUp || (wasHFP && !isHFP && window == nil) {
            // 先挂断后退出免提：第二个通知不推迟第一次的取样。没有通话通知时也看一次 HFP 退出。
            next += 1
            window = Window(number: next, since: now)
        }

        var note = DiagnosticNote(
            "app.audio.path",
            ["event": event.rawValue, "phone": path.call.rawValue, "output": path.description])
        if let other = path.otherAudio { note.fields.append(.init("otherAudio", other ? "1" : "0")) }
        if event == .route {
            note.fields.append(.init("hfpBefore", wasHFP ? "1" : "0"))
            note.fields.append(.init("hfpNow", isHFP ? "1" : "0"))
        }
        if let last, last != path {
            note.fields.append(.init("previousPhone", last.call.rawValue))
            note.fields.append(.init("previousOutput", last.description))
        }
        if let resume { note.fields.append(.init("resume", resume ? "1" : "0")) }
        if let window {
            note.fields.append(.init("window", "\(window.number)"))
            note.fields.append(.init("afterMs", "\(max(0, now.nanos - window.since.nanos) / 1_000_000)"))
            if event == .followUp, now >= window.since.adding(Window.lastCheck) {
                self.window = nil
            }
        }
        last = path
        return note
    }
}

/// 通知到达时就取样，串行队列只做记账和安排后续取样。只读会话，不选音源或请求播放。
public final class CastAudioWatch: NSObject, @unchecked Sendable {
    /// 控制器同步换代；已经排队的通知、定时器仍带着原来的对象。锁内只换引用。
    private final class Cast: @unchecked Sendable {
        let number: Int
        #if os(iOS) && canImport(CallKit)
        let observer: CXCallObserver?
        #endif

        init(_ number: Int, observeCalls: Bool) {
            self.number = number
            #if os(iOS) && canImport(CallKit)
            observer = observeCalls ? CXCallObserver() : nil
            #endif
        }
    }

    private let lock = NSLock()
    private var active: Cast?
    private var current: Cast? { lock.withLock { active } }
    typealias OutputReader = @Sendable () -> (Set<CallAudioTrace.Output>, Bool)
    private let queue: DispatchQueue
    private let readOutput: OutputReader
    private let observeCalls: Bool
    private let clock: any TimeSource
    private let notes: any DiagnosticNotes
    private let music: @Sendable (Instant) -> [DiagnosticNote.Field]
    private var trace = CallAudioTrace()
    private var timers: [any CancelToken] = []
    #if os(iOS) && canImport(CallKit)
    private let calls = DispatchQueue(label: "castlink.audio.calls")
    #endif

    #if os(iOS)
    public convenience init(
        clock: any TimeSource, notes: any DiagnosticNotes,
        music: @escaping @Sendable (Instant) -> [DiagnosticNote.Field]
    ) {
        self.init(
            clock: clock, notes: notes, music: music,
            queue: DispatchQueue(label: "castlink.audio.diagnostics"), readOutput: Self.systemOutput,
            observeCalls: true)
    }
    #endif

    init(
        clock: any TimeSource, notes: any DiagnosticNotes,
        music: @escaping @Sendable (Instant) -> [DiagnosticNote.Field],
        queue: DispatchQueue, readOutput: @escaping OutputReader, observeCalls: Bool
    ) {
        self.queue = queue
        self.readOutput = readOutput
        self.observeCalls = observeCalls
        self.clock = clock
        self.notes = notes
        self.music = music
        super.init()
    }

    public func start(forCast number: Int) {
        guard current?.number != number else { return }
        let cast = Cast(number, observeCalls: observeCalls)
        let old = lock.withLock {
            defer { active = cast }
            return active
        }
        queue.async { [self] in
            reset(old)
            guard current === cast else { return }
            #if os(iOS) && canImport(CallKit)
            cast.observer?.setDelegate(self, queue: calls)
            #endif
            record(.start, capture(cast), for: cast)
        }
    }

    public func stop() {
        let old = lock.withLock {
            defer { active = nil }
            return active
        }
        queue.async { [self] in reset(old) }
    }

    private func reset(_ old: Cast?) {
        trace.stop()
        #if os(iOS) && canImport(CallKit)
        old?.observer?.setDelegate(nil, queue: nil)
        #endif
        cancelTimers()
    }

    #if os(iOS)
    /// 沿用保活收到的系统通知，不再订阅第二遍。
    public func disturbed(
        _ disturbance: SilenceDisturbance, resume: Bool?, previousHFP: Bool? = nil, currentHFP: Bool? = nil
    ) {
        let event: CallAudioTrace.Event
        switch disturbance {
        case .interruptionBegan: event = .interruptionBegan
        case .interruptionEnded: event = .interruptionEnded
        case .mediaServicesReset: event = .mediaReset
        case .routeChanged: event = .route
        }
        observed(event, resume: resume, previousHFP: previousHFP, currentHFP: currentHFP)
    }
    #endif

    func observed(
        _ event: CallAudioTrace.Event, resume: Bool? = nil, previousHFP: Bool? = nil, currentHFP: Bool? = nil
    ) {
        guard let cast = current else { return }
        let sample = capture(cast, handsFree: currentHFP)
        queue.async { [self] in record(event, sample, for: cast, resume: resume, previousHFP: previousHFP) }
    }

    private func phone(_ cast: Cast) -> CallAudioTrace.Phone {
        #if os(iOS) && canImport(CallKit)
        guard let observer = cast.observer else { return .unknown }
        var state = CallAudioTrace.Phone.idle
        for call in observer.calls where !call.hasEnded {
            if call.hasConnected && !call.isOnHold { return .connected }
            if call.isOnHold { state = .held } else if state == .idle { state = .pending }
        }
        return state
        #else
        return .unknown
        #endif
    }

    private struct Sample: Sendable {
        var path: CallAudioTrace.Path
        let at: Instant
        let music: [DiagnosticNote.Field]
    }

    #if os(iOS)
    private static func systemOutput() -> (Set<CallAudioTrace.Output>, Bool) {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { port -> CallAudioTrace.Output in
            switch port.portType {
            case .bluetoothHFP: return .hfp
            case .bluetoothA2DP: return .a2dp
            case .bluetoothLE: return .ble
            case .carAudio: return .carAudio
            case .builtInSpeaker: return .speaker
            case .builtInReceiver: return .receiver
            case .headphones: return .headphones
            case .airPlay: return .airPlay
            case .usbAudio: return .usb
            default: return .other
            }
        }
        return (Set(outputs), session.isOtherAudioPlaying)
    }
    #endif

    private func capture(_ cast: Cast, handsFree: Bool? = nil) -> Sample {
        let now = clock.now()
        let (outputs, otherAudio) = readOutput()
        let path = CallAudioTrace.Path(
            call: phone(cast), outputs: outputs, otherAudio: otherAudio, handsFree: handsFree)
        return Sample(path: path, at: now, music: music(now))
    }

    private func record(
        _ event: CallAudioTrace.Event, _ sample: Sample, for cast: Cast, resume: Bool? = nil,
        previousHFP: Bool? = nil, callEnded: Bool = false, window: CallAudioTrace.Window? = nil
    ) {
        guard current === cast else { return }
        let old = trace.window
        guard
            var note = trace.record(
                event, sample.path, at: sample.at, resume: resume, window: window,
                previousHFP: previousHFP, callEnded: callEnded)
        else { return }
        note.fields.append(.init("n", "\(cast.number)"))
        let wait = max(0, clock.now().nanos - sample.at.nanos) / 1_000_000
        if wait > 0 { note.fields.append(.init("queuedMs", "\(wait)")) }
        note.fields += sample.music
        notes.record(note)
        guard trace.window != old else { return }
        cancelTimers()
        guard let pending = trace.window, current === cast else { return }
        // 即便音乐一包也不再来，仍有挂断前后的两次对照。时间写实际间隔，进程被挂起时不假装准时。
        timers = [TimeSpan.seconds(1), CallAudioTrace.Window.lastCheck].map { delay in
            let remaining = max(0, pending.since.adding(delay).nanos - clock.now().nanos)
            return clock.schedule(after: TimeSpan(nanos: remaining)) { [weak self] in
                self?.queue.async { [weak self] in
                    guard let self, self.current === cast, self.trace.window == pending else { return }
                    self.record(.followUp, self.capture(cast), for: cast, window: pending)
                }
            }
        }
    }

    private func cancelTimers() {
        timers.forEach { $0.cancel() }
        timers.removeAll()
    }
}

#if os(iOS) && canImport(CallKit)
extension CastAudioWatch: CXCallObserverDelegate {
    public func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard let cast = current, cast.observer === callObserver else { return }
        var sample = capture(cast)
        // 列表可能已经走到下一步。保留本次回调的活动状态；挂断时还有别的通话则不开始回看。
        let ended = call.hasEnded
        if !ended, !sample.path.call.busy {
            sample.path.call = call.isOnHold ? .held : call.hasConnected ? .connected : .pending
        }
        let captured = sample
        queue.async { [self] in record(.call, captured, for: cast, callEnded: ended) }
    }
}
#endif

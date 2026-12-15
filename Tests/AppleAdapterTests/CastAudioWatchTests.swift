import CastLinkPorts
import Foundation
import XCTest

@testable import AppleMedia

final class CastAudioWatchTests: XCTestCase {
    private typealias Path = CallAudioTrace.Path
    private let idle = Path(call: .idle, outputs: [.a2dp])
    private let onPhone = Path(call: .connected, outputs: [.hfp])

    /// 不调用系统音频服务。用例和观察器通过队列屏障轮流操作；保留已到期的回调，模拟撤销来不及。
    private final class Rig: TimeSource, DiagnosticNotes, @unchecked Sendable {
        struct Token: CancelToken { func cancel() {} }
        let queue = DispatchQueue(label: "test.audio.notifications")
        var port = CallAudioTrace.Output.a2dp
        var ms: Int64 = 0
        var notes: [DiagnosticNote] = []
        var alarms: [(ms: Int64, fire: @Sendable () -> Void)] = []

        func now() -> Instant { Instant(nanos: ms * 1_000_000) }
        func schedule(after delay: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            alarms.append((ms + delay.nanos / 1_000_000, work))
            return Token()
        }
        func record(_ note: DiagnosticNote) { notes.append(note) }
        func drain() { queue.sync {} }
        func makeWatch() -> CastAudioWatch {
            CastAudioWatch(
                clock: self, notes: self, music: { [.init("sampleMs", "\($0.nanos / 1_000_000)")] },
                queue: queue, readOutput: { [self] in ([port], true) }, observeCalls: false)
        }
    }

    func testQueuedRouteChangesKeepTheOriginalOutputAndDeadlines() {
        let rig = Rig()
        let watch = rig.makeWatch()
        watch.start(forCast: 7)
        rig.drain()
        // 诊断队列暂停期间发生两次路由变化。如果到出队才取值，两次看到的都是蓝牙音乐。
        rig.queue.suspend()
        rig.ms = 10
        rig.port = .hfp
        watch.observed(.route)
        rig.ms = 20
        rig.port = .a2dp
        watch.observed(.route)
        rig.ms = 320
        rig.queue.resume()
        rig.drain()
        XCTAssertEqual(rig.notes.map { $0["output"] }, ["a2dp", "hfp", "a2dp"])
        XCTAssertEqual(rig.notes.map { $0["sampleMs"] }, ["0", "10", "20"])
        XCTAssertEqual(rig.notes.last?["queuedMs"], "300")
        XCTAssertEqual(rig.alarms.map(\.ms), [1020, 5020])
        for alarm in rig.alarms {
            rig.ms = alarm.ms
            alarm.fire()
            rig.drain()
        }
        XCTAssertEqual(rig.notes.suffix(2).map { $0["afterMs"] }, ["1000", "5000"])
        XCTAssertTrue(rig.notes.allSatisfy { $0["n"] == "7" })
        watch.stop()
        rig.drain()
    }

    func testQueuedAudioAndExpiredAlarmsCannotReachANewCast() throws {
        let rig = Rig()
        let watch = rig.makeWatch()
        watch.observed(.route)
        rig.port = .hfp
        watch.start(forCast: 7)
        rig.drain()
        rig.port = .a2dp
        watch.observed(.route)
        rig.drain()
        let alarm = try XCTUnwrap(rig.alarms.first)
        rig.queue.suspend()
        watch.observed(.interruptionBegan)
        watch.stop()
        watch.observed(.interruptionEnded)
        watch.start(forCast: 8)
        alarm.fire()
        rig.queue.resume()
        rig.drain()
        XCTAssertEqual(rig.notes.map { $0["event"] }, ["start", "route", "start"])
        XCTAssertEqual(rig.notes.map { $0["n"] }, ["7", "7", "8"])
        watch.stop()
        rig.drain()
    }

    func testHangingUpAndReturningToBluetoothCanArriveInEitherOrder() throws {
        for callEndsFirst in [true, false] {
            var trace = CallAudioTrace()
            let start = Instant(nanos: 0)
            XCTAssertNil(trace.record(.route, idle, at: start))
            XCTAssertNotNil(trace.record(.start, idle, at: start))
            XCTAssertNil(trace.record(.route, idle, at: start))
            XCTAssertEqual(trace.record(.call, onPhone, at: start)?["output"], "hfp")
            let middle =
                callEndsFirst
                ? Path(call: .idle, outputs: [.hfp]) : Path(call: .connected, outputs: [.a2dp])
            let first = try XCTUnwrap(trace.record(callEndsFirst ? .call : .route, middle, at: start))
            XCTAssertEqual(first["previousOutput"], "hfp")
            XCTAssertEqual(trace.window != nil, callEndsFirst)
            let later = start.adding(.milliseconds(400))
            let second = try XCTUnwrap(trace.record(callEndsFirst ? .route : .call, idle, at: later))
            XCTAssertEqual(second["phone"], "idle")
            let window = try XCTUnwrap(trace.window)
            let follow = trace.record(.followUp, idle, at: later.adding(.seconds(1)), window: window)
            XCTAssertEqual(follow?["afterMs"], callEndsFirst ? "1400" : "1000")
            XCTAssertEqual(follow?["output"], "a2dp")
            XCTAssertEqual(follow?.topic, "app.audio.path")
        }
    }

    func testStaleFollowUpsNeverCrossCallsOrCasts() throws {
        var trace = CallAudioTrace()
        let now = Instant(nanos: 0)
        _ = trace.record(.start, onPhone, at: now)
        _ = trace.record(.call, idle, at: now)
        let old = try XCTUnwrap(trace.window)
        _ = trace.record(.call, Path(call: .pending, outputs: [.speaker]), at: now)
        XCTAssertNil(trace.window)
        XCTAssertNil(trace.record(.followUp, idle, at: now, window: old))
        _ = trace.record(.call, idle, at: now)
        let current = try XCTUnwrap(trace.window)
        XCTAssertNotEqual(old, current)
        trace.stop()
        XCTAssertNil(trace.record(.call, onPhone, at: now))
        _ = trace.record(.start, idle, at: now)
        XCTAssertNil(trace.record(.followUp, idle, at: now, window: current))
        XCTAssertNil(trace.window)
    }

    func testANewCallFirstSeenByTheFollowUpGetsItsOwnHangupWindow() throws {
        for busy in [CallAudioTrace.Phone.pending, .connected, .held] {
            var trace = CallAudioTrace()
            let start = Instant(nanos: 0)
            _ = trace.record(.start, onPhone, at: start)
            _ = trace.record(.call, idle, at: start.adding(.milliseconds(100)), callEnded: true)
            let first = try XCTUnwrap(trace.window)
            // 第二通还没有发来接通通知，第一通的复查已经看到了忙线。
            let active = Path(call: busy, outputs: [.hfp])
            let sample = trace.record(.followUp, active, at: start.adding(.milliseconds(1100)), window: first)
            XCTAssertNil(sample?["window"], "不能把新通话归到旧窗口")
            XCTAssertNil(trace.window)
            let later = start.adding(.milliseconds(1600))
            let end = trace.record(.call, idle, at: later, callEnded: true)
            let second = try XCTUnwrap(trace.window)
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(second.since, later)
            XCTAssertEqual(end?["afterMs"], "0")
            XCTAssertNil(trace.record(.followUp, active, at: later, window: first))
            XCTAssertEqual(trace.window, second, "旧回调不能取消新窗口")
            for seconds: Int64 in [1, 5] {
                let check = trace.record(.followUp, idle, at: later.adding(.seconds(seconds)), window: second)
                XCTAssertEqual(check?["afterMs"], "\(seconds * 1000)")
            }
            XCTAssertNil(trace.window)
        }
    }

    /// 两次独立的免提使用都没有通话通知。第二次退出离第一次的 5 秒检查只剩 700 毫秒。
    func testSecondHandsFreeExitWithinFiveSecondsGetsItsOwnChecks() throws {
        var trace = CallAudioTrace()
        let start = Instant(nanos: 0)
        let handsFree = Path(call: .unknown, outputs: [.hfp])
        let music = Path(call: .unknown, outputs: [.a2dp])
        _ = trace.record(.start, handsFree, at: start)
        _ = trace.record(.route, music, at: start.adding(.seconds(1)))
        let first = try XCTUnwrap(trace.window)
        _ = trace.record(.followUp, music, at: start.adding(.seconds(2)), window: first)
        _ = trace.record(.route, handsFree, at: start.adding(.milliseconds(3200)))
        XCTAssertNil(trace.window, "重新进入免提就停止上一轮的观察")
        let exit = start.adding(.milliseconds(5300))
        let secondExit = try XCTUnwrap(trace.record(.route, music, at: exit))
        let second = try XCTUnwrap(trace.window)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(secondExit["afterMs"], "0")
        XCTAssertNil(trace.record(.followUp, music, at: start.adding(.seconds(6)), window: first))
        for seconds: Int64 in [1, 5] {
            let check = trace.record(.followUp, music, at: exit.adding(.seconds(seconds)), window: second)
            XCTAssertEqual(check?["afterMs"], "\(seconds * 1000)")
        }
        XCTAssertNil(trace.window)
    }

    func testNoticeOfPreviousHFPIsNotDeduplicatedWhenCurrentOutputAlreadyMatches() throws {
        var trace = CallAudioTrace()
        let now = Instant(nanos: 0)
        _ = trace.record(.start, idle, at: now)
        // 两次读当前路由都是蓝牙音乐，只有系统通知还记得中间走过 HFP。
        let exit = now.adding(.milliseconds(20))
        let note = try XCTUnwrap(trace.record(.route, idle, at: exit, previousHFP: true))
        XCTAssertEqual(note["hfpBefore"], "1")
        XCTAssertEqual(note["hfpNow"], "0")
        XCTAssertEqual(note["output"], "a2dp")
        XCTAssertEqual(trace.window?.since, exit)
        XCTAssertNil(trace.record(.route, idle, at: exit, previousHFP: false))
    }

    func testRouteMetadataAloneDoesNotTurnAnUnchangedPathIntoAnEvent() {
        var trace = CallAudioTrace()
        let now = Instant(nanos: 0)
        _ = trace.record(.start, idle, at: now)
        let media = Path(call: .idle, outputs: [.a2dp], handsFree: false)
        XCTAssertNil(trace.record(.route, media, at: now, previousHFP: false))
        let withInput = Path(call: .idle, outputs: [.a2dp], handsFree: true)
        let entered = trace.record(.route, withInput, at: now, previousHFP: false)
        XCTAssertEqual(entered?["hfpNow"], "1")
        XCTAssertEqual(entered?["output"], "a2dp")
        let exited = trace.record(.route, media, at: now, previousHFP: true)
        XCTAssertEqual(exited?["afterMs"], "0")
        XCTAssertNil(trace.record(.call, idle, at: now))
    }

    func testEndedCallWithNoEarlierSnapshotCanStartChecksButNotWhileAnotherCallIsHeld() {
        var trace = CallAudioTrace()
        let now = Instant(nanos: 0)
        _ = trace.record(.start, idle, at: now)
        let ended = trace.record(.call, idle, at: now, callEnded: true)
        XCTAssertEqual(ended?["afterMs"], "0")
        let held = Path(call: .held, outputs: [.hfp])
        _ = trace.record(.call, held, at: now, callEnded: true)
        XCTAssertNil(trace.window)
    }

    func testRouteAloneIsNotEvidenceOfAPhoneCallAndResumeIsOnlyAHint() throws {
        var trace = CallAudioTrace()
        let start = Instant(nanos: 0)
        let hfp = Path(call: .unknown, outputs: [.hfp])
        let speaker = Path(call: .unknown, outputs: [.speaker, .carAudio, .speaker])
        _ = trace.record(.start, hfp, at: start)
        let change = try XCTUnwrap(trace.record(.route, speaker, at: start))
        XCTAssertEqual(change["phone"], "unknown")
        XCTAssertEqual(change["output"], "carAudio+speaker")
        XCTAssertNotNil(trace.window)
        let ended = trace.record(.interruptionEnded, speaker, at: start, resume: false)
        XCTAssertEqual(ended?["resume"], "0")
        XCTAssertNil(trace.record(.route, speaker, at: start))
        XCTAssertEqual(trace.record(.route, Path(call: .unknown, outputs: []), at: start)?["output"], "none")
    }

    /// 系统报电话结束时出口偏偏刚变成 HFP，之后路由一直没变、也没音乐包：仍应有独立的两次检查。
    func testHFPStuckAfterACallAndALateTimerDoNotHideTheWindow() throws {
        var trace = CallAudioTrace()
        let now = Instant(nanos: 0)
        let speaker = Path(call: .connected, outputs: [.speaker])
        let stuck = Path(call: .idle, outputs: [.hfp])
        _ = trace.record(.start, speaker, at: now)
        _ = trace.record(.call, stuck, at: now)
        let window = try XCTUnwrap(trace.window)
        XCTAssertEqual(
            trace.record(.followUp, stuck, at: now.adding(.seconds(1)), window: window)?["output"], "hfp")
        let late = trace.record(.followUp, stuck, at: now.adding(.milliseconds(7345)), window: window)
        XCTAssertEqual(late?["afterMs"], "7345")
        XCTAssertNil(trace.window)
        XCTAssertNil(trace.record(.followUp, idle, at: now.adding(.seconds(8)), window: window))
    }

    func testReturnToA2DPIsSeparateFromOtherAudioActivity() throws {
        var trace = CallAudioTrace()
        let now = Instant(nanos: 0)
        _ = trace.record(.start, onPhone, at: now)
        let quiet = Path(call: .idle, outputs: [.a2dp], otherAudio: false)
        let returned = try XCTUnwrap(trace.record(.route, quiet, at: now))
        XCTAssertEqual(returned["output"], "a2dp")
        XCTAssertEqual(returned["otherAudio"], "0")
        let playing = Path(call: .idle, outputs: [.a2dp], otherAudio: true)
        let sample = trace.record(.followUp, playing, at: now.adding(.seconds(1)), window: trace.window)
        XCTAssertEqual(sample?["otherAudio"], "1")
        XCTAssertEqual(sample?["output"], "a2dp")
    }
}

import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore
@testable import CastLinkPresentation

/// 接收端换了画面格式、控制器对同一台车重新开始的那一趟（`cast.end cause=formatChanged` 紧跟着
/// `cast.start n=<新编号> by=format`）：在记录里是另一遍投屏，要有它自己的身份。
///
/// 出过的事：记录器认「是不是换了一次投屏」只看接收端和内容源。重新开始的那一趟还是那台车、那个内容源——它
/// 看不出换了：不记「开始」那一条，发送速率攒着的那一段接着攒。投屏记录照 `cast.start` 分段，新编号的那一段里
/// 没有接收端——这台车名下查不到它，「导出本次记录」认不出来；上一趟攒着的发送速率记进了新的一段。
///
/// 现在记录器连投屏编号一起看：编号变了就是另一遍——先把上一趟攒着的发送速率交出来（算在上一趟的时刻上），
/// 再记新的一条「开始」。同一遍里的断线重连（编号不变）照旧不拆。
final class DiagnosticsFormatRestartTests: XCTestCase {
    /// 每次取一个往后 0.1 秒的时刻：记录的先后看得出来，又不依赖真实时间。
    private final class Ticks: @unchecked Sendable {
        private let lock = NSLock()
        private var next = Date(timeIntervalSince1970: 1_800_000_000)
        func now() -> Date {
            lock.withLock {
                defer { next += 0.1 }
                return next
            }
        }
    }

    private struct Rig {
        let store = InMemoryDiagnosticsStore()
        let recorder: DiagnosticsRecorder
        let notebook: DiagnosticsNotebook
        /// 正投着的一份快照（演示里的那一遍）。
        let casting: CastSnapshot

        init() async throws {
            let ticks = Ticks()
            recorder = DiagnosticsRecorder(store: store, now: ticks.now)
            notebook = DiagnosticsNotebook(store: store, now: ticks.now)
            casting = try await DemoWorld.freeze(at: .casting).controller.snapshot
        }

        /// 那一遍编号是 `number`、走到 `phase` 的快照。
        func snapshot(number: Int, phase: SessionPhase? = nil) -> CastSnapshot {
            var snapshot = casting
            snapshot.session?.castNumber = number
            if let phase { snapshot.session?.phase = phase }
            return snapshot
        }

        /// 控制器在开始一遍时记的那一笔。
        func castStarts(_ number: Int, by: String) {
            let peer = casting.session?.peer
            notebook.note(
                "cast.start",
                [
                    "n": "\(number)", "sink": peer?.sinkID.raw ?? "", "peer": peer?.id ?? "",
                    "source": casting.session?.source.raw ?? "", "by": by,
                ])
        }

        var kinds: [DiagnosticsRecord.Kind] { store.records().map(\.kind) }
        var sessionKinds: [DiagnosticsRecord.Kind] {
            kinds.filter { [.sessionStarted, .phase, .throughput, .sessionEnded].contains($0) }
        }
    }

    private func reading(frames: Int) -> ThroughputMeter.Reading {
        ThroughputMeter.Reading(
            framesPerSecond: 30, bitsPerSecond: 4_000_000, totalFrames: frames, totalKeyframes: 1)
    }

    /// 编号变了（还是那台车、那个内容源）：上一趟攒着的发送速率先交出来，再记一条新的「开始」和它的阶段。
    func testANewCastNumberForTheSameCarIsRecordedAsAnotherCast() async throws {
        let rig = try await Rig()
        rig.castStarts(1, by: "user")
        rig.recorder.record(rig.snapshot(number: 1))
        rig.recorder.recordThroughput(reading(frames: 30))
        rig.recorder.recordThroughput(reading(frames: 60))
        XCTAssertEqual(rig.sessionKinds, [.sessionStarted, .phase], "前提：第一趟在投，发送速率还攒着")

        rig.notebook.note("cast.end", ["n": "1", "cause": "formatChanged"])
        rig.castStarts(2, by: "format")
        rig.recorder.record(rig.snapshot(number: 2, phase: .connecting))
        XCTAssertEqual(
            rig.sessionKinds, [.sessionStarted, .phase, .throughput, .sessionStarted, .phase],
            "上一趟攒着的交出来；新的一趟有它自己的「开始」")
        let started = rig.store.records().filter { $0.kind == .sessionStarted }
        XCTAssertEqual(started.count, 2)
        XCTAssertEqual(started.first?.session, started.last?.session, "还是那台车、那个内容源")
    }

    /// 投屏记录里：两趟各是一段，各有接收端、各有编号；上一趟攒着的发送速率算在上一趟里。这台车名下照编号
    /// 查得到重新开始的那一趟。
    func testTheRestartedCastHasItsOwnIdentityInTheHistory() async throws {
        let rig = try await Rig()
        rig.castStarts(1, by: "user")
        rig.recorder.record(rig.snapshot(number: 1))
        rig.recorder.recordThroughput(reading(frames: 30))
        rig.notebook.note("cast.end", ["n": "1", "cause": "formatChanged"])
        rig.castStarts(2, by: "format")
        rig.recorder.record(rig.snapshot(number: 2, phase: .connecting))

        let casts = CastHistoryParser.casts(in: rig.store.records())
        XCTAssertEqual(casts.map(\.number), [1, 2])
        XCTAssertNotNil(casts.first?.peer)
        XCTAssertNotNil(casts.last?.peer, "重新开始的那一趟也认得出是哪台车")
        XCTAssertEqual(casts.last?.peer, casts.first?.peer)
        XCTAssertEqual(
            casts.map { $0.records.filter { $0.kind == .throughput }.count }, [1, 0],
            "上一趟攒着的发送速率记在上一趟里，不带进新的一趟")

        let peer = try XCTUnwrap(rig.casting.session?.peer)
        let found = CastPresentation(copy: .chineseSimplified).historyEntry(
            in: rig.store.records(), target: CastHistoryTarget(peer: peer, number: 2),
            now: Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertNotNil(found, "这台车名下照编号查得到它")
        XCTAssertEqual(found?.detail.started, casts.last?.started)
    }

    /// 同一遍里断线重连（编号不变）：不拆成另一遍，不多记「开始」。
    func testAReconnectWithinTheSameCastIsNotSplit() async throws {
        let rig = try await Rig()
        rig.castStarts(1, by: "user")
        rig.recorder.record(rig.snapshot(number: 1))
        let lost = CastFailure(stage: .media, reason: .connectionLost, detail: "")
        rig.recorder.record(rig.snapshot(number: 1, phase: .reconnecting(attempt: 1, cause: lost)))
        rig.recorder.record(rig.snapshot(number: 1))
        XCTAssertEqual(rig.kinds.filter { $0 == .sessionStarted }.count, 1)
        XCTAssertEqual(CastHistoryParser.casts(in: rig.store.records()).map(\.number), [1])
    }

    /// 快照里不带编号的（老的替身）：照旧只看接收端和内容源。
    func testSnapshotsWithoutANumberAreComparedAsBefore() async throws {
        let rig = try await Rig()
        var first = rig.casting
        first.session?.castNumber = nil
        rig.recorder.record(first)
        var later = first
        later.session?.phase = .connecting
        rig.recorder.record(later)
        XCTAssertEqual(rig.kinds.filter { $0 == .sessionStarted }.count, 1)
    }
}

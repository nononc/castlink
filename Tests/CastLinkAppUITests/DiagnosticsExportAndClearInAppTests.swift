#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppUI

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 设置 › 诊断信息「导出全部诊断信息」「清空诊断信息」和一遍投屏的记录页「导出本次记录」，视图模型这一层。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的），控制器是演示世界里
/// 的那一个。把记录切成一遍一遍、「本次」带哪些、存储怎么删空，在 `CastHistoryCutAndExportTests` /
/// `DiagnosticsClearingTests`（Linux 上也跑）；这里验的是接在一起之后：几时让清、清完记录里是什么、导出来的是哪一份。
@MainActor
final class DiagnosticsExportAndClearInAppTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private struct Rig {
        let world: DemoWorld
        let model: CastViewModel
        let car: ReceiverRow
        let store: InMemoryDiagnosticsStore
        let notebook: DiagnosticsNotebook
    }

    /// 等主线程上的一个条件。轮询，最多等 `seconds` 秒真实时间。
    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// 车机找到了、视图模型订着快照、带着诊断记录，还没投。
    private func listedRig() async throws -> Rig {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let store = InMemoryDiagnosticsStore()
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified,
            diagnostics: DiagnosticsSetup(
                recorder: DiagnosticsRecorder(store: store), stores: [store], info: Self.info))
        model.start()
        return Rig(
            world: world, model: model, car: car, store: store, notebook: DiagnosticsNotebook(store: store))
    }

    /// 控制器记的那一笔 `cast.start` 这里没接到记录里（演示世界的「记一笔」不进这个存储），照它的样子补一笔：
    /// 「投屏记录」是照它把记录切成一遍一遍的。
    private func noteCastStart(_ rig: Rig, n: Int) {
        rig.notebook.note(
            "cast.start",
            ["n": "\(n)", "source": "carplay.same-device", "sink": easyConn.raw, "peer": rig.car.peer.id])
    }

    func testRecordsCanBeClearedOnlyWhileNotCastingAndRecordingStartsOver() async throws {
        let rig = try await listedRig()
        XCTAssertEqual(rig.store.records().first?.kind, .launched)
        XCTAssertTrue(rig.model.canClearDiagnostics, "没在投：让清")

        // 正投着：不让清（这一遍开头的记录没了，剩下半截读不了）；硬叫也不清。
        noteCastStart(rig, n: 1)
        await rig.world.controller.cast(to: rig.car)
        try await until("视图模型看到在投了") { rig.model.snapshot.session != nil }
        try await until("会话开始那一条记下了") { rig.store.records().contains { $0.kind == .sessionStarted } }
        XCTAssertFalse(rig.model.canClearDiagnostics)
        let whileCasting = rig.store.records().count
        rig.model.clearDiagnostics()
        XCTAssertGreaterThanOrEqual(rig.store.records().count, whileCasting, "投着的时候叫清空：一条不删")
        XCTAssertTrue(rig.store.records().contains { $0.kind == .sessionStarted })

        // 停了之后：清空，随即从头记——启动那一条（版本、机型）、「清空过」那一笔、此刻的车机清单这些。
        await rig.world.controller.stopCasting()
        try await until("视图模型看到收场了") { rig.model.snapshot.session == nil }
        XCTAssertTrue(rig.model.canClearDiagnostics)
        rig.model.clearDiagnostics()
        let after = rig.store.records()
        XCTAssertEqual(after.prefix(2).map(\.kind), [.launched, .note])
        XCTAssertEqual(after.first?.info, Self.info)
        XCTAssertEqual(after.dropFirst().first?.note?.topic, "diagnostics.cleared")
        XCTAssertTrue(after.contains { $0.kind == .receivers }, "此刻的车机清单重新记了一条")
        XCTAssertFalse(
            after.contains {
                $0.kind == .sessionStarted || $0.kind == .sessionEnded || $0.note?.topic == "cast.start"
            },
            "清之前那一遍的记录一条不剩")
        XCTAssertEqual(rig.model.presentation.castHistory(after, now: Date()), [], "投屏记录是空的")

        // 没有诊断记录的（预览、演示）：没有可清的，也没有导出的文件。
        let bare = CastViewModel(controller: rig.world.controller, initial: rig.model.snapshot)
        XCTAssertFalse(bare.canClearDiagnostics)
        XCTAssertNil(bare.diagnosticsFile)
        XCTAssertNil(bare.diagnosticsFile(forCastStartedAt: Date()))
    }

    /// 投 `count` 遍，各停掉；返回每一遍开始的时刻。
    private func castAndStop(_ rig: Rig, times count: Int) async throws -> [Date] {
        var started: [Date] = []
        for n in 1...count {
            noteCastStart(rig, n: n)
            started.append(try XCTUnwrap(rig.store.records().last { $0.note?.topic == "cast.start" }?.time))
            await rig.world.controller.cast(to: rig.car)
            try await until("第 \(n) 遍在投了") { rig.model.snapshot.session != nil }
            await rig.world.controller.stopCasting()
            try await until("第 \(n) 遍收场了") { rig.model.snapshot.session == nil }
            try await until("第 \(n) 遍的收场记下了") {
                rig.store.records().filter { $0.kind == .sessionEnded }.count == n
            }
        }
        return started
    }

    /// 这条用例自己的一个空目录，当「临时目录」用；用例结束时删掉。
    private func scratch() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-export-test-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// 那个目录下导出过东西没有：导出的文件都写在 `DiagnosticsExports.directoryName` 那个子目录里，头一次写才建它。
    private func hasExports(in temporary: URL) -> Bool {
        FileManager.default.fileExists(atPath: DiagnosticsExports.directory(in: temporary).path)
    }

    func testOneCastIsExportedOnItsOwnAndNothingStandsInWhenThatCastIsNoLongerThere() async throws {
        let rig = try await listedRig()
        let started = try await castAndStop(rig, times: 2)
        let history = rig.model.presentation.castHistory(rig.store.records(), now: Date())
        XCTAssertEqual(history.map(\.detail.started), started.reversed(), "两遍，新的在前")
        let now = Date()

        // 导出全部：存着的每一条。
        let everything = try XCTUnwrap(rig.model.diagnosticsFile).bundle(at: now)
        XCTAssertEqual(everything.0.records.count, rig.store.records().count)
        XCTAssertEqual(everything.1, DiagnosticsBundle.fileName(at: now))
        XCTAssertEqual(everything.0.info, Self.info)
        XCTAssertTrue(try XCTUnwrap(rig.model.diagnosticsFile).castIsRecorded, "导出全部的那一份没有「不在了」这回事")

        // 导出本次：只有那一遍的 cast.start，带着启动那一条；文件名里是那一遍开始的钟点。
        for (index, at) in started.enumerated() {
            let file = try XCTUnwrap(rig.model.diagnosticsFile(forCastStartedAt: at))
            XCTAssertTrue(file.castIsRecorded)
            let (bundle, name) = try file.bundle(at: now)
            let starts = bundle.records.filter { $0.note?.topic == "cast.start" }
            XCTAssertEqual(starts.map(\.time), [at], "第 \(index + 1) 遍：只带它自己")
            XCTAssertEqual(bundle.records.filter { $0.kind == .launched }.count, 1, "版本、机型那一条带着")
            XCTAssertEqual(bundle.records.filter { $0.kind == .sessionStarted }.count, 1)
            XCTAssertLessThan(bundle.records.count, everything.0.records.count)
            XCTAssertEqual(name, DiagnosticsBundle.fileName(at: now, castStartedAt: at))
            XCTAssertEqual(bundle.info, Self.info)
        }

        // 那一遍的记录已经不在了（写满挪掉了、清空了）：没有文件。不拿全部记录顶替——点的是「导出本次记录」，
        // 全部记录里是别的投屏；要全部由用户自己另点「导出全部诊断信息」。
        let temporary = scratch()
        let told = Flag()
        var gone = try XCTUnwrap(
            rig.model.diagnosticsFile(forCastStartedAt: started[0].addingTimeInterval(-1000)))
        gone.onCastGone = { told.raise() }
        XCTAssertFalse(gone.castIsRecorded)
        let stillRecorded = await gone.castIsStillRecorded()
        XCTAssertFalse(stillRecorded)
        XCTAssertThrowsError(try gone.bundle(at: now)) { error in
            XCTAssertEqual(error as? DiagnosticsFile.CastRecordsGone, DiagnosticsFile.CastRecordsGone())
        }
        XCTAssertFalse(told.isRaised, "只是问一问内容的不说那一声")
        XCTAssertThrowsError(try gone.written(at: now, in: temporary)) { error in
            XCTAssertTrue(error is DiagnosticsFile.CastRecordsGone)
        }
        XCTAssertTrue(told.isRaised, "系统来要文件时发现不在了：说一声，界面好换成那一句说明")
        XCTAssertFalse(hasExports(in: temporary), "一个文件都没写")

        // 还在的那一遍照样写得出文件：写在自己的那个子目录里，只带它自己，不说那一声。
        let heard = Flag()
        var there = try XCTUnwrap(rig.model.diagnosticsFile(forCastStartedAt: started[1]))
        there.onCastGone = { heard.raise() }
        let url = try there.written(at: now, in: temporary)
        XCTAssertEqual(url.lastPathComponent, DiagnosticsBundle.fileName(at: now, castStartedAt: started[1]))
        XCTAssertEqual(url.deletingLastPathComponent().path, DiagnosticsExports.directory(in: temporary).path)
        // 写进文件的时刻只到毫秒：读回来对的是「同一遍」，不是一位不差。
        let read = try DiagnosticsBundle.decoded(from: Data(contentsOf: url))
        let starts = read.records.filter { $0.note?.topic == "cast.start" }.map(\.time)
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(try XCTUnwrap(starts.first).timeIntervalSince(started[1]), 0, accuracy: 0.001)
        XCTAssertFalse(heard.isRaised)

        // 页面开着的工夫里记录被清空了：原来导得出的那一遍，这时也导不出；导出全部照样导得出（清空之后补的那几条）。
        let first = try XCTUnwrap(rig.model.diagnosticsFile(forCastStartedAt: started[0]))
        XCTAssertTrue(first.castIsRecorded)
        rig.model.clearDiagnostics()
        XCTAssertFalse(first.castIsRecorded)
        XCTAssertThrowsError(try first.bundle(at: now))
        let after = try XCTUnwrap(rig.model.diagnosticsFile).bundle(at: now)
        XCTAssertEqual(after.0.records.count, rig.store.records().count)
        XCTAssertFalse(after.0.records.contains { $0.note?.topic == "cast.start" })
        XCTAssertEqual(after.1, DiagnosticsBundle.fileName(at: now))
    }

    /// 「导出本次记录」那一行（`ExportThisCastRows`）背后的那一格：几时换成「记录已不在」那一句。
    func testTheRowLearnsThatTheCastIsGoneWhenItAppearsAndWhenTheFileIsAskedFor() async throws {
        let rig = try await listedRig()
        let started = try await castAndStop(rig, times: 1)
        let there = try XCTUnwrap(rig.model.diagnosticsFile(forCastStartedAt: started[0]))

        // 这一行出现时看一眼：还在，照旧是「导出本次记录」。
        let watch = CastRecordsWatch()
        await watch.look(at: there)
        XCTAssertFalse(watch.gone)

        // 页面开着的工夫里清空了：点了分享、系统来要文件，要不到；这一行换成那一句说明。
        let asked = watch.watching(there)
        let temporary = scratch()
        rig.model.clearDiagnostics()
        XCTAssertThrowsError(try asked.written(at: Date(), in: temporary))
        try await until("这一行知道那一遍不在了") { watch.gone }

        // 另一行出现时那一遍已经不在了：一出现就是那一句说明。
        let late = CastRecordsWatch()
        await late.look(at: there)
        XCTAssertTrue(late.gone)
    }
}

/// 从别的线上立起来、在主线程上看的一面旗。
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}
#endif

import CastLinkAppCore
import CastLinkCore
import Foundation
import Simulation
import XCTest

@testable import CastLinkPresentation

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 诊断文件没删掉，不能记成清空了。
///
/// 出过的事：存储删文件、删导出过的文件，错误都吞了（`try?`），列不出目录当成「没有东西可删」。启动时格式号
/// 不对的那一次全清照「清空了」记，之后的启动不再补清——以前版本的记录一直留在手机上，导出时还带着。
///
/// 这里拿「删不掉的文件」「列不出来的目录」去清（`DiagnosticsFileOperations` 换成会报错的），看：
/// - 清的那一下说得出没清干净；删得掉的照删；本来就不在的不算没清干净；删不掉、截得空的算清了。
/// - 启动时的全清把诊断记进「待补清」，记下是哪一刻清的；记录里那一笔不说「清空了」。
/// - 之后的启动补清只收那一刻之前留下的：那之后新记的记录、新导出的文件不动；清干净了「待补清」才拿掉。
final class DiagnosticsNotClearedTests: XCTestCase {
    private struct Refused: Error {}
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")
    /// 没清干净的那一回是这一刻清的。
    private static let leftAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "castlink-diagnostics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func record(_ kind: DiagnosticsRecord.Kind, at seconds: Double) -> DiagnosticsRecord {
        DiagnosticsRecord(
            time: Date(timeIntervalSince1970: 1_800_000_000 + seconds), process: .app, kind: kind)
    }

    private func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func setModified(_ date: Date, _ urls: URL...) throws {
        for url in urls {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }

    /// 叫这几个名字的文件删不掉、也截不空，别的照删。`truncates` 为真时截得空。
    private func refusingToRemove(_ refused: Set<String>, truncates: Bool = false)
        -> DiagnosticsFileOperations
    {
        var operations = DiagnosticsFileOperations.live
        let live = DiagnosticsFileOperations.live
        operations.remove = { url in
            if refused.contains(url.lastPathComponent) { throw Refused() }
            try live.remove(url)
        }
        operations.truncate = { url in
            if refused.contains(url.lastPathComponent), !truncates { throw Refused() }
            try live.truncate(url)
        }
        return operations
    }

    /// 两次运行留下的存储：这一次的一份、上一次的一份（只有事件那一路）。
    private func storeWithTwoRuns(in directory: URL) -> FileDiagnosticsStore {
        let earlier = FileDiagnosticsStore(directory: directory, name: "app")
        earlier.append(record(.launched, at: 0))
        earlier.flush()
        let store = FileDiagnosticsStore(directory: directory, name: "app")
        store.append(record(.launched, at: 10))
        store.flush()
        return store
    }

    /// 存储里有一份文件删不掉：清的那一下失败；删得掉的那一份照删。
    func testAStoreFileThatCannotBeDeletedFailsTheClear() throws {
        let directory = try temporaryDirectory()
        let temporary = try temporaryDirectory()
        let store = storeWithTwoRuns(in: directory)
        XCTAssertEqual(names(in: directory), ["app.jsonl", "app.previous.jsonl"], "前提：两份都在")
        store.fileOperations = refusingToRemove(["app.previous.jsonl"])

        XCTAssertThrowsError(try DiagnosticsClearing.clear(stores: [store], exportsIn: temporary))
        XCTAssertEqual(names(in: directory), ["app.previous.jsonl"], "删得掉的那一份照删")
    }

    /// 导出过的文件有一份删不掉：清的那一下失败；别的导出照删。
    func testAnExportThatCannotBeDeletedFailsTheClear() throws {
        let temporary = try temporaryDirectory()
        let inside = DiagnosticsExports.directory(in: temporary)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: inside.appendingPathComponent("castlink-diagnostics-stuck.json"))
        try Data("{}".utf8).write(to: inside.appendingPathComponent("castlink-diagnostics-fine.json"))

        XCTAssertThrowsError(
            try DiagnosticsClearing.clear(
                stores: [], exportsIn: temporary,
                using: refusingToRemove(["castlink-diagnostics-stuck.json"])))
        XCTAssertEqual(names(in: inside), ["castlink-diagnostics-stuck.json"])
    }

    /// 放导出文件的目录在、却列不出来：不知道里面还有没有，不能当成没有——清的那一下失败。
    func testExportsThatCannotBeListedFailTheClear() throws {
        let temporary = try temporaryDirectory()
        let inside = DiagnosticsExports.directory(in: temporary)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: inside.appendingPathComponent("castlink-diagnostics-unseen.json"))
        var operations = DiagnosticsFileOperations.live
        let live = DiagnosticsFileOperations.live
        operations.contents = { url in
            if url.lastPathComponent == DiagnosticsExports.directoryName { throw Refused() }
            return try live.contents(url)
        }
        operations.remove = { url in
            if url.lastPathComponent == DiagnosticsExports.directoryName { throw Refused() }
            try live.remove(url)
        }

        XCTAssertThrowsError(
            try DiagnosticsClearing.clear(stores: [], exportsIn: temporary, using: operations))
    }

    /// 本来就不在的不算没清干净：存储一份文件都没有、放导出文件的目录不存在、临时目录自己也不存在。
    func testWhatIsAlreadyGoneIsNotAFailure() throws {
        let directory = try temporaryDirectory()
        let temporary = try temporaryDirectory()
        let empty = FileDiagnosticsStore(directory: directory, name: "app")
        XCTAssertNoThrow(try DiagnosticsClearing.clear(stores: [empty], exportsIn: temporary))
        XCTAssertNoThrow(
            try DiagnosticsClearing.clear(
                stores: [InMemoryDiagnosticsStore()],
                exportsIn: temporary.appendingPathComponent("does-not-exist")))

        // 平常的一次：都删得掉。
        let store = storeWithTwoRuns(in: directory)
        try Data("{}".utf8).write(to: temporary.appendingPathComponent("castlink-diagnostics-old.json"))
        XCTAssertNoThrow(try DiagnosticsClearing.clear(stores: [store], exportsIn: temporary))
        XCTAssertEqual(names(in: directory), [])
        XCTAssertEqual(names(in: temporary), [])
    }

    /// 删不掉、可截得空的那一份：里面的记录没了，算清了；之后照常往里写。
    func testAFileThatCannotBeDeletedButCanBeEmptiedCountsAsCleared() throws {
        let directory = try temporaryDirectory()
        let temporary = try temporaryDirectory()
        let store = storeWithTwoRuns(in: directory)
        store.fileOperations = refusingToRemove(["app.jsonl"], truncates: true)

        XCTAssertNoThrow(try DiagnosticsClearing.clear(stores: [store], exportsIn: temporary))
        XCTAssertEqual(names(in: directory), ["app.jsonl"], "它还占着名字")
        XCTAssertEqual(store.records(), [], "里面的记录没了")
        store.append(record(.foreground, at: 20))
        XCTAssertEqual(store.records().map(\.kind), [.foreground], "之后照常往里写")
    }

    /// 没清干净时记录器那一笔是 `diagnostics.clear_incomplete`（带着几个存储、几份导出没清掉），不是
    /// `diagnostics.cleared`。
    func testTheRecorderSaysTheClearWasIncompleteInsteadOfCleared() {
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store)
        recorder.cleared(Self.info, left: DiagnosticsLeft(stores: 1, exports: 2, exportsListed: false))
        let notes = store.records().compactMap(\.note)
        XCTAssertEqual(notes.map(\.topic), [DiagnosticsRecorder.clearIncompleteTopic])
        XCTAssertEqual(
            notes.first?.fields.map { "\($0.name)=\($0.value)" }, ["stores=1", "exports=2", "listed=0"])
        XCTAssertEqual(store.records().first?.kind, .launched, "照旧先补一条启动记录")

        let clean = InMemoryDiagnosticsStore()
        DiagnosticsRecorder(store: clean).cleared(Self.info)
        XCTAssertEqual(clean.records().compactMap(\.note).map(\.topic), [DiagnosticsRecorder.clearedTopic])
    }

    /// 补清导出过的文件只收那一刻之前的：之后导出的不动，放导出文件的目录也留着。
    func testClearingLeftoverExportsLeavesWhatWasExportedAfterwards() throws {
        let temporary = try temporaryDirectory()
        let inside = DiagnosticsExports.directory(in: temporary)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let old = inside.appendingPathComponent("castlink-diagnostics-old.json")
        let legacy = temporary.appendingPathComponent("castlink-diagnostics-legacy.json")
        let new = inside.appendingPathComponent("castlink-diagnostics-new.json")
        for url in [old, legacy, new] { try Data("{}".utf8).write(to: url) }
        try setModified(Self.leftAt - 100, old, legacy)
        try setModified(Self.leftAt + 100, new)

        let result = DiagnosticsExports.clear(in: temporary, writtenBy: Self.leftAt)
        XCTAssertEqual(result, DiagnosticsExports.Clearance(removed: 2, left: 0, listed: true))
        XCTAssertEqual(names(in: inside), ["castlink-diagnostics-new.json"])
        XCTAssertEqual(names(in: temporary), [DiagnosticsExports.directoryName])
    }

    /// 启动时用的那一句清诊断：`leftBefore` 照给的转过去。
    private func clearing(
        _ stores: [any DiagnosticsStore], exportsIn temporary: URL
    ) -> (Date?) throws -> Void {
        { leftBefore in
            try DiagnosticsClearing.clear(stores: stores, exportsIn: temporary, leftBefore: leftBefore)
        }
    }

    /// 这回留下的是还要接着写的文件。后写的一行不能把同一文件里的旧记录也变成「清理之后的」。
    func testFailedCurrentFilesAreNotMixedWithNewRecordsBeforeRetry() async throws {
        let directory = try temporaryDirectory()
        let temporary = try temporaryDirectory()
        let defaults = InMemoryKeyValueStore()
        let cutoff = Self.leftAt
        let store = FileDiagnosticsStore(directory: directory, name: "app", now: { cutoff })
        let events = directory.appendingPathComponent("app.jsonl")
        let periodic = directory.appendingPathComponent("app.periodic.jsonl")
        store.append(record(.foreground, at: -50))
        store.append(record(.throughput, at: -40))
        store.flush()
        try setModified(cutoff - 30, events, periodic)
        store.fileOperations = refusingToRemove(["app.jsonl", "app.periodic.jsonl"])
        let first = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil, clearDiagnostics: clearing([store], exportsIn: temporary),
            notes: nil, now: { cutoff })
        XCTAssertEqual(first.failed, [.diagnostics])

        store.fileOperations = .live
        store.append(record(.launched, at: 10))
        store.append(record(.throughput, at: 20))
        store.append(record(.foreground, at: 30))
        store.append(record(.throughput, at: 40))
        store.flush()
        try setModified(cutoff + 45, events, periodic)
        let next = FileDiagnosticsStore(directory: directory, name: "app", now: { cutoff + 60 })
        let retry = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil, clearDiagnostics: clearing([next], exportsIn: temporary),
            notes: nil, now: { cutoff + 60 })
        XCTAssertEqual(retry.cleared, [.diagnostics])
        XCTAssertTrue(AppDataSchema.pendingRetries(in: defaults).isEmpty)
        XCTAssertEqual(next.records().map(\.time), [cutoff + 10, cutoff + 20, cutoff + 30, cutoff + 40])
    }

    /// 启动时格式号不对的那一次全清，诊断里有一份删不掉：这一类记成没清成、进「待补清」，记下是哪一刻清的。
    /// 下一次启动补清：只删那一刻之前留下的那一份；那之后新记的记录、新导出的文件都还在；清干净了，「待补清」
    /// 和那一刻都拿掉；再下一次启动什么都不清。
    func testALaunchResetThatLeavesAFileIsRetriedAndTheRetryOnlyTakesWhatWasLeft() async throws {
        let directory = try temporaryDirectory()
        let temporary = try temporaryDirectory()
        let store = storeWithTwoRuns(in: directory)
        try setModified(Self.leftAt - 100, directory.appendingPathComponent("app.previous.jsonl"))
        store.fileOperations = refusingToRemove(["app.previous.jsonl"])
        let defaults = InMemoryKeyValueStore()
        let leftAt = Self.leftAt

        let first = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil, clearDiagnostics: clearing([store], exportsIn: temporary),
            notes: nil, now: { leftAt })
        XCTAssertEqual(first.failed, [.diagnostics], "有一份没删掉：这一类没清成")
        XCTAssertFalse(first.cleared.contains(.diagnostics))
        XCTAssertEqual(AppDataSchema.pendingRetries(in: defaults), [.diagnostics], "之后的启动接着补清")
        XCTAssertEqual(AppDataSchema.diagnosticsLeftAt(in: defaults), leftAt)
        XCTAssertEqual(names(in: directory), ["app.previous.jsonl"])

        // 那之后：新记了一条，新导出了一份。
        store.append(record(.foreground, at: 30))
        store.flush()
        let inside = DiagnosticsExports.directory(in: temporary)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let exported = inside.appendingPathComponent("castlink-diagnostics-new.json")
        try Data("{}".utf8).write(to: exported)
        try setModified(leftAt + 100, directory.appendingPathComponent("app.jsonl"), exported)

        // 下一次启动：那一份现在删得掉了。
        store.fileOperations = .live
        let second = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil, clearDiagnostics: clearing([store], exportsIn: temporary),
            notes: nil, now: { leftAt + 1000 })
        XCTAssertEqual(second.failed, [])
        XCTAssertEqual(second.cleared, [.diagnostics], "只补清诊断这一类")
        XCTAssertEqual(names(in: directory), ["app.jsonl"], "留下的那一份删了，那之后记的还在")
        XCTAssertEqual(store.records().map(\.kind), [.foreground])
        XCTAssertEqual(names(in: inside), ["castlink-diagnostics-new.json"], "那之后导出的还在")
        XCTAssertEqual(AppDataSchema.pendingRetries(in: defaults), [])
        XCTAssertNil(AppDataSchema.diagnosticsLeftAt(in: defaults), "清干净了：那一刻拿掉")

        // 再下一次启动：没有要清的，清诊断的那一句不叫。
        let third = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil,
            clearDiagnostics: { (_: Date?) in XCTFail("没有要清的") }, notes: nil)
        XCTAssertFalse(third.didReset)
    }

    /// 「待补清」还挂着、那一刻还记着的时候，数据格式号又变了：这一次是全清——清诊断的那一句拿到的是「都删」，
    /// 不是照那一刻只收旧的。照旧的那一刻去收的话，那之后记的（旧格式的）记录过了一次格式重置还留着。
    func testAFormatChangeWhileARetryIsPendingClearsEverything() async throws {
        final class Asked: @unchecked Sendable {
            var cutoffs: [Date?] = []
        }
        let asked = Asked()
        let defaults = InMemoryKeyValueStore()
        let leftAt = Self.leftAt

        // 头一次启动：全清，诊断没清干净。
        _ = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil,
            clearDiagnostics: { (cutoff: Date?) in
                asked.cutoffs.append(cutoff)
                throw Refused()
            }, notes: nil, now: { leftAt })
        XCTAssertEqual(AppDataSchema.diagnosticsLeftAt(in: defaults), leftAt)
        // 下一次启动（格式号没变）：补清，照那一刻收；又没成。
        _ = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil,
            clearDiagnostics: { (cutoff: Date?) in
                asked.cutoffs.append(cutoff)
                throw Refused()
            }, notes: nil, now: { leftAt + 500 })
        // 再下一次启动：App 升了级，格式号变了。
        let third = await AppDataSchema.prepareStorageOnLaunch(
            store: defaults, carWiFi: nil,
            clearDiagnostics: { (cutoff: Date?) in asked.cutoffs.append(cutoff) }, notes: nil,
            targetVersion: AppDataSchema.currentVersion + 1, now: { leftAt + 1000 })
        XCTAssertEqual(asked.cutoffs, [nil, leftAt, nil], "格式号变了的那一次：都删")
        XCTAssertTrue(third.cleared.contains(.diagnostics))
        XCTAssertNil(AppDataSchema.diagnosticsLeftAt(in: defaults), "清干净了：那一刻拿掉")
        XCTAssertEqual(AppDataSchema.pendingRetries(in: defaults), [])
    }

    /// 照种子随便排十几次启动：有的升了级（格式号变了，全清），有的没变；清诊断有的成、有的不成。每一次启动
    /// 之后核三样，和照规矩另算的一样：
    /// - 清诊断的那一句叫没叫、拿到的是「都删」还是「只收那一刻之前的」（那一刻是哪一刻）；
    /// - 诊断在不在「待补清」里；
    /// - 记着的那一刻：全清没清干净记这一次的时刻；补清没成不往后挪；清干净了拿掉；没有要清的时候不动。
    func testWhateverTheLaunchesTheRetryStateFollowsTheRules() async throws {
        final class Asked: @unchecked Sendable {
            var cutoffs: [Date?] = []
        }
        for seed in (1...150).map({ seedBase &+ UInt64($0) }) {
            var state = seed
            func below(_ bound: Int) -> Int {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return Int((z ^ (z >> 31)) % UInt64(bound))
            }
            let defaults = InMemoryKeyValueStore()
            // 照规矩另算的那一份。
            var (version, pending, moment): (Int?, Bool, Date?) = (nil, false, nil)
            var target = AppDataSchema.currentVersion
            for launch in 0..<14 {
                if launch > 0, below(4) == 0 { target += 1 }
                let now = Self.leftAt + Double(launch * 1000)
                let fails = below(3) == 0
                let asked = Asked()
                _ = await AppDataSchema.prepareStorageOnLaunch(
                    store: defaults, carWiFi: nil,
                    clearDiagnostics: { (cutoff: Date?) in
                        asked.cutoffs.append(cutoff)
                        if fails { throw Refused() }
                    }, notes: nil, targetVersion: target, now: { now })

                let context = "种子 \(seed) 第 \(launch) 次启动（格式号 \(target)，清诊断\(fails ? "不成" : "成")）"
                let full = version != target
                if full || pending {
                    let cutoff: Date? = full ? nil : moment
                    XCTAssertEqual(asked.cutoffs, [cutoff], "\(context)：清诊断拿到的那一刻")
                    if fails {
                        (pending, moment) = (true, cutoff == nil ? now : moment)
                    } else {
                        (pending, moment) = (false, nil)
                    }
                } else {
                    XCTAssertEqual(asked.cutoffs, [], "\(context)：没有要清的，不叫")
                }
                version = target
                XCTAssertEqual(
                    AppDataSchema.pendingRetries(in: defaults).contains(.diagnostics), pending,
                    "\(context)：在不在「待补清」里")
                XCTAssertEqual(AppDataSchema.diagnosticsLeftAt(in: defaults), moment, "\(context)：记着的那一刻")
            }
        }
    }

    /// 补清又没成：还在「待补清」里，那一刻不往后挪（挪了的话这当中新记的下一回会被当成留下的删掉）。
    func testARetryThatFailsAgainKeepsTheOriginalMoment() async throws {
        let directory = try temporaryDirectory()
        let temporary = try temporaryDirectory()
        let store = storeWithTwoRuns(in: directory)
        try setModified(Self.leftAt - 100, directory.appendingPathComponent("app.previous.jsonl"))
        store.fileOperations = refusingToRemove(["app.previous.jsonl"])
        let defaults = InMemoryKeyValueStore()
        let leftAt = Self.leftAt

        for launch in 0..<3 {
            let outcome = await AppDataSchema.prepareStorageOnLaunch(
                store: defaults, carWiFi: nil, clearDiagnostics: clearing([store], exportsIn: temporary),
                notes: nil, now: { leftAt + Double(launch) * 1000 })
            XCTAssertEqual(outcome.failed, [.diagnostics], "第 \(launch + 1) 次启动")
            XCTAssertEqual(AppDataSchema.diagnosticsLeftAt(in: defaults), leftAt, "第 \(launch + 1) 次启动")
        }
        XCTAssertEqual(names(in: directory), ["app.previous.jsonl"])
    }
}

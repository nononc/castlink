import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 手机的温控和电量在现场记录里「变了才记」。记录清空之后（首装、数据格式号变了、设置里手动清空），清之前记的
/// 那两笔没了，去重的那一头却以为记过了；一遍投屏单独导出来时，带的只有开投前后那一段，启动时记的、半小时前变
/// 的那一笔都不在里面。两种时候都要把现状再说一遍：清空之后、每一遍开投时。
///
/// 这里核挂钩子的两处（`DiagnosticsRecorder.afterCleared`、`DiagnosticsNotebook.restateAtCastStart`），再照 App
/// 里的接法把它们和 `DeviceConditionLog` 接起来走一遍。
final class DiagnosticsBaselineTests: XCTestCase {
    private static let info = DiagnosticsInfo(
        app: "0.1.0 (1)", device: "iPhone15,2", system: "iOS 26.1", language: "zh-Hans",
        timeZone: "Asia/Shanghai")
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let castStart: KeyValuePairs = [
        "n": "1", "source": "test", "sink": "easyconn.reverse", "peer": "car",
    ]

    /// 用例自己拨的钟。
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds = 0.0
        func set(_ value: Double) { lock.withLock { seconds = value } }
        func now() -> Date { lock.withLock { DiagnosticsBaselineTests.start + seconds } }
    }

    /// 系统此刻说的手机状况（用例改它）。
    private final class Phone: @unchecked Sendable {
        private let lock = NSLock()
        private var condition = DeviceCondition(thermal: .nominal, batteryPercent: 70, power: .unplugged)
        var now: DeviceCondition {
            get { lock.withLock { condition } }
            set { lock.withLock { condition = newValue } }
        }
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Int] = []
        func note(_ recordsSoFar: Int) { lock.withLock { seen.append(recordsSoFar) } }
        var all: [Int] { lock.withLock { seen } }
    }

    /// 一笔写成「主题 名字=值 …」；不是「记一笔」的写种类。
    private func line(_ record: DiagnosticsRecord) -> String {
        guard let note = record.note else { return "[\(record.kind.rawValue)]" }
        return ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
    }

    // MARK: 两处钩子

    func testTheNotebookCallsBackAfterEachCastStartIsRecorded() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        let calls = Calls()
        notebook.restateAtCastStart { calls.note(store.records().count) }
        notebook.note("link.local", ["state": "present"])
        XCTAssertEqual(calls.all, [], "别的主题不叫")
        notebook.note("cast.start", ["n": "1"])
        XCTAssertEqual(calls.all, [2], "`cast.start` 已经写下去了才叫：跟着记的排在它后面，算这一遍的")
        notebook.note("cast.end", ["n": "1"])
        notebook.note("cast.start", ["n": "2"])
        XCTAssertEqual(calls.all, [2, 4], "每一遍开投各叫一次")
    }

    func testWhatTheCallbackNotesLandsRightAfterTheCastStart() {
        let store = InMemoryDiagnosticsStore()
        let notebook = DiagnosticsNotebook(store: store)
        // 回调里再往同一本里记：不会卡住，次序在 `cast.start` 后面。
        notebook.restateAtCastStart { [notebook] in notebook.note("device.thermal", ["state": "fair"]) }
        notebook.note("cast.start", ["n": "1"])
        notebook.note("carplay.receiver.listening", ["control": "7000"])
        XCTAssertEqual(
            store.records().map(line),
            ["cast.start n=1", "device.thermal state=fair", "carplay.receiver.listening control=7000"])
    }

    func testTheRecorderCallsBackAfterItHasSaidTheRecordsWereCleared() {
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store)
        let calls = Calls()
        recorder.afterCleared = { calls.note(store.records().count) }
        recorder.launched(Self.info)
        XCTAssertEqual(calls.all, [], "启动不算清空")
        store.removeAll()
        recorder.cleared(Self.info)
        XCTAssertEqual(calls.all, [2], "「启动」「清空了」两条写下去之后叫")
        store.removeAll()
        recorder.cleared(Self.info, left: DiagnosticsLeft(stores: 1, exports: 0, exportsListed: true))
        XCTAssertEqual(calls.all, [2, 2], "没清干净的那一种也叫：能删的已经删了")
    }

    // MARK: 照 App 里的接法走一遍

    private struct Rig {
        let store = InMemoryDiagnosticsStore()
        let clock = Clock()
        let phone = Phone()
        let notebook: DiagnosticsNotebook
        let recorder: DiagnosticsRecorder
        let log: DeviceConditionLog

        init() {
            let clock = self.clock
            notebook = DiagnosticsNotebook(store: store, now: { clock.now() })
            recorder = DiagnosticsRecorder(store: store, now: { clock.now() })
            log = DeviceConditionLog(notes: notebook)
            // App 里：`restate` 是「现读一次、两样各记一笔」，挂在这两处。
            let (log, phone) = (self.log, self.phone)
            let restate: @Sendable () -> Void = { log.restate(phone.now) }
            notebook.restateAtCastStart(restate)
            recorder.afterCleared = restate
        }

        /// 启动：先看一眼手机状况（各记一笔），再写「启动」那一条。
        func launch() {
            log.observed(phone.now)
            recorder.launched(DiagnosticsBaselineTests.info)
        }
    }

    /// 清单里的那个最小复核：记过 nominal / 70% / 没接电，记录清空，清完之后记录里要重新有这两笔；之后再读到
    /// 同样的不多记，温控变了只多一笔温控。
    func testAfterTheRecordsAreClearedTheConditionIsStatedAgain() {
        let rig = Rig()
        rig.launch()
        rig.clock.set(0.5)
        // 启动时核数据格式号 → 全清（首装、格式号变了都走这里；设置里手动清空也是这两句）。
        rig.store.removeAll()
        rig.recorder.cleared(Self.info)
        XCTAssertEqual(
            rig.store.records().map(line),
            [
                "[launched]", "diagnostics.cleared", "device.thermal state=nominal",
                "device.battery level=70 state=unplugged",
            ])
        rig.log.observed(rig.phone.now)
        XCTAssertEqual(rig.store.records().count, 4, "和刚说的一样：不记")
        rig.phone.now.thermal = .fair
        rig.log.observed(rig.phone.now)
        XCTAssertEqual(rig.store.records().map(line).suffix(1), ["device.thermal state=fair"])
        XCTAssertEqual(rig.store.records().count, 5)
    }

    /// 一遍投屏单独导出来：从导出的文件里说得出开投那一刻的温控、电量、接没接电，和它们是什么时候读的。
    /// 启动时是 nominal / 70%；十分钟后变成 fair / 65%（当时记了，可离开投还有二十分钟，导出不带那一段）；
    /// 开投时现读一次。
    func testASingleCastExportStatesTheConditionAtItsStart() throws {
        let rig = Rig()
        rig.launch()
        rig.clock.set(600)
        rig.phone.now = DeviceCondition(thermal: .fair, batteryPercent: 65, power: .unplugged)
        rig.log.observed(rig.phone.now)
        rig.clock.set(1800)
        rig.notebook.note("cast.start", castStart)
        rig.clock.set(1830)
        rig.notebook.note("cast.end", ["n": "1", "cause": "stoppedInApp", "frames": "900"])

        let kept = chinese.castExport(rig.store.records(), startedAt: Self.start + 1800)
        let lines = kept.map(line)
        let started = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("cast.start") }, "\(lines)")
        XCTAssertEqual(
            Array(lines[(started + 1)...].prefix(2)),
            ["device.thermal state=fair", "device.battery level=65 state=unplugged"],
            "开投之后头两笔就是现状：\(lines)")
        XCTAssertEqual(
            Array(kept[(started + 1)...].prefix(2)).map(\.time), [Self.start + 1800, Self.start + 1800],
            "读的时刻就是开投的那一刻")
        // 导出里开头那一段还带着启动时的那两笔（nominal / 70%）：那是启动时的，不是开投时的——以开投后的为准。
        XCTAssertEqual(lines.filter { $0 == "device.thermal state=nominal" }.count, 1)
    }

    /// 记录清空之后才开投的那一遍（启动时记的那两笔已经删了）：导出里照样有开投时的现状；读不到的写明读不到。
    func testACastAfterTheRecordsWereClearedStillStatesItsStartAndSaysUnknown() throws {
        let rig = Rig()
        rig.phone.now = DeviceCondition(thermal: .unknown, batteryPercent: nil, power: .unknown)
        rig.launch()
        rig.clock.set(0.5)
        rig.store.removeAll()
        rig.recorder.cleared(Self.info)
        rig.clock.set(3600)
        rig.notebook.note("cast.start", castStart)

        let kept = chinese.castExport(rig.store.records(), startedAt: Self.start + 3600)
        let lines = kept.map(line)
        let started = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("cast.start") }, "\(lines)")
        XCTAssertEqual(
            Array(lines[(started + 1)...].prefix(2)),
            ["device.thermal state=unknown", "device.battery level=unknown state=unknown"], "\(lines)")
    }

    // MARK: 照种子随便排

    /// 手机状况变来变去（有的系统说了「变了」、有的没说），夹着开投、收场、清空、别的记录，照固定的种子随便排。
    /// 不管怎么排，手头的记录里温控和电量那几笔，和照规矩一笔一笔写出来的是同一串：
    /// - 系统说「变了」的时候，哪一样和上一次交进来的不同才记哪一样；
    /// - 每一遍开投之后、每一次清空之后，紧跟着的两笔是那一刻现读的，不管和上一笔一样不一样；
    /// - 清空之前的不留。
    /// 所以读记录的人任何时候拿最后一笔温控 / 电量，就是最后一次交进来时的状况。
    func testHoweverTheDayGoesTheRecordsSayTheConditionOfTheMoment() {
        func thermal(_ condition: DeviceCondition) -> String {
            "device.thermal state=\(condition.thermal.rawValue)"
        }
        func battery(_ condition: DeviceCondition) -> String {
            let level = condition.batteryPercent.map(String.init) ?? "unknown"
            return "device.battery level=\(level) state=\(condition.power.rawValue)"
        }
        let thermals: [DeviceThermalState] = [.nominal, .fair, .serious, .critical, .unknown]
        let powers: [DevicePowerState] = [.unplugged, .charging, .full, .unknown]
        for seed in (1...200).map({ seedBase &+ UInt64($0) }) {
            var state = seed
            func below(_ bound: Int) -> Int {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return Int((z ^ (z >> 31)) % UInt64(bound))
            }
            let rig = Rig()
            rig.launch()
            // 照规矩该有的那一串，和上一次交进来的状况。
            var expected = [thermal(rig.phone.now), battery(rig.phone.now)]
            var known = rig.phone.now
            var casts = 0
            for step in 0..<40 {
                let context = "种子 \(seed) 第 \(step) 步"
                rig.clock.set(Double(step + 1))
                switch below(9) {
                case 0, 1:
                    rig.phone.now.thermal = thermals[below(thermals.count)]
                case 2:
                    rig.phone.now.batteryPercent = below(6) == 0 ? nil : 5 * below(21)
                case 3:
                    rig.phone.now.power = powers[below(powers.count)]
                case 4, 5:
                    // 系统说「变了」（有时其实没变）。
                    let now = rig.phone.now
                    rig.log.observed(now)
                    if now.thermal != known.thermal { expected.append(thermal(now)) }
                    if now.batteryPercent != known.batteryPercent || now.power != known.power {
                        expected.append(battery(now))
                    }
                    known = now
                case 6:
                    casts += 1
                    rig.notebook.note("cast.start", ["n": "\(casts)"])
                    known = rig.phone.now
                    expected += [thermal(known), battery(known)]
                    XCTAssertEqual(
                        rig.store.records().suffix(3).map(line),
                        ["cast.start n=\(casts)", thermal(known), battery(known)], "\(context)：开投之后紧跟着现状")
                case 7:
                    rig.notebook.note(below(2) == 0 ? "cast.end" : "link.local", ["n": "\(casts)"])
                default:
                    rig.store.removeAll()
                    rig.recorder.cleared(Self.info)
                    known = rig.phone.now
                    expected = [thermal(known), battery(known)]
                    XCTAssertEqual(
                        rig.store.records().map(line),
                        ["[launched]", "diagnostics.cleared", thermal(known), battery(known)],
                        "\(context)：清空之后紧跟着现状")
                }
                let written = rig.store.records().map(line).filter { $0.hasPrefix("device.") }
                XCTAssertEqual(written, expected, context)
            }
        }
    }
}

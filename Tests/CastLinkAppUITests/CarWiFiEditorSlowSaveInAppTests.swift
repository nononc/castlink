#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 存得慢的热点库：叫它卡住之后，新开始的存先不办，等放行；放行的时候可以叫卡着的那几次失败。读、清不卡。
private actor SlowSaveCarWiFiStore: CarWiFiStore {
    struct Refused: Error {}

    private let inner = InMemoryCarWiFiStore()
    private var holding = false
    private var failsHeld = false
    private var held: [OneShotSignal] = []

    /// 从这一下起，新开始的存都卡住。
    func holdSaves() { holding = true }
    /// 从这一下起，新开始的存不卡了；已经卡着的照旧卡着。
    func passNewSaves() { holding = false }
    /// 卡着的那几次存放行；`failing` 为真时它们存不上。
    func releaseHeldSaves(failing: Bool = false) {
        failsHeld = failing
        held.forEach { $0.fire() }
        held = []
    }
    /// 卡着几次存。
    var savesHeld: Int { held.count }

    func summaries() async -> [String: CarWiFiSummary] { await inner.summaries() }

    func credentials(for receiver: String) async throws -> CarWiFiCredentials? {
        await inner.credentials(for: receiver)
    }

    func save(networkName: String, password: String?, for receiver: String) async throws {
        if holding {
            let gate = OneShotSignal()
            held.append(gate)
            _ = await gate.wait()
            if failsHeld { throw Refused() }
        }
        await inner.save(networkName: networkName, password: password, for: receiver)
    }

    func clear(for receiver: String) async throws {
        await inner.clear(for: receiver)
    }
}

/// 热点表单点了「保存」，存是要等的（钥匙串）。等的工夫里表单取消了、又为另一台打开了：先前那一次存回来，
/// 办的还是它自己那一台的事——不把后一张表单「存好接着投 / 接着重试」的那一下拿去办了。
///
/// 出过的事：「存好之后接着做什么」只记着一份，是最近一回打开表单时定的。甲的存晚回来时那一份已经是乙那张
/// 表单的：乙还没点保存，就照「开始投屏」投了乙（标签也切回了投屏那一页），乙那张表单存好之后反倒不投了。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；库是只在内存里的
/// 那一个外面包了一层「存得慢」，不碰本机钥匙串。名称和密码都是这里现编的。
@MainActor
final class CarWiFiEditorSlowSaveInAppTests: XCTestCase {
    private let mine = "easyconn.reverse|HU-0001"
    private let other = "easyconn.reverse|HU-0002"
    private let minePeer = DiscoveredPeer(id: "HU-0001", name: "我的车", sinkID: easyConn, identity: "HU-0001")
    private let otherPeer = DiscoveredPeer(id: "HU-0002", name: "家里的车", sinkID: easyConn, identity: "HU-0002")
    private let typed = WiFiSection.Save(networkName: "Car-AP-MINE", password: "12345678")

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while await !condition() {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func rig() async -> (SlowSaveCarWiFiStore, CastViewModel) {
        let world = DemoWorld(clock: VirtualClock())
        let store = SlowSaveCarWiFiStore()
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            carWiFi: store)
        // 人在设置那一页上：照「开始投屏」办的那一下会把它切回投屏那一页，看得出来。
        model.tab = .settings
        return (store, model)
    }

    /// 甲的表单点了保存、卡在存上；表单取消，又为乙打开。之后用例放行。
    private func saveForMineThenReopenForOther(
        _ store: SlowSaveCarWiFiStore, _ model: CastViewModel, otherThenRetries: Bool = false
    ) async throws -> Task<Bool, Never> {
        model.showWiFiEditor(for: minePeer, thenCastCar: mine)
        await store.holdSaves()
        let typed = self.typed
        let saving = Task { await model.saveCarWiFi(typed) }
        try await eventually("甲的那一次存卡住了") { await store.savesHeld == 1 }
        model.showsWiFiEditor = false
        if otherThenRetries {
            model.showWiFiEditor(for: otherPeer, thenRetry: true)
        } else {
            model.showWiFiEditor(for: otherPeer, thenCastCar: other)
        }
        XCTAssertTrue(model.wifiEditorCastsAfterSaving, "前提：乙那张表单存好接着投 / 重试")
        await store.passNewSaves()
        return saving
    }

    /// 甲的存晚回来、存上了：存在甲名下；乙那张表单还开着，它的「存好接着投」还在，没有人替它去投。
    func testASaveThatReturnsAfterTheFormWasReopenedForAnotherCarDoesNotCastForThatForm() async throws {
        let (store, model) = await rig()
        let saving = try await saveForMineThenReopenForOther(store, model)
        await store.releaseHeldSaves()
        let saved = await saving.value
        XCTAssertTrue(saved, "甲的那一份存上了")
        XCTAssertEqual(
            model.savedWiFi?[mine], CarWiFiSummary(networkName: "Car-AP-MINE", hasPassword: true))
        XCTAssertNil(model.savedWiFi?[other], "没有存到乙名下")
        XCTAssertTrue(model.showsWiFiEditor, "乙那张表单还开着")
        XCTAssertTrue(model.wifiEditorCastsAfterSaving, "乙那张表单的「存好接着投」还在")
        XCTAssertEqual(model.tab, .settings, "乙还没点保存：不照「开始投屏」去投它")
    }

    /// 同上，乙那张表单是从失败那里点进来的（存好接着重试）：甲的存晚回来不替它重试。
    func testASaveThatReturnsLateDoesNotRetryForTheFormOpenedAfterIt() async throws {
        let (store, model) = await rig()
        let saving = try await saveForMineThenReopenForOther(store, model, otherThenRetries: true)
        await store.releaseHeldSaves()
        let saved = await saving.value
        XCTAssertTrue(saved)
        XCTAssertTrue(model.wifiEditorCastsAfterSaving, "乙那张表单的「存好接着重试」还在")
        XCTAssertEqual(model.tab, .settings)
    }

    /// 甲的存晚回来、没存上：乙那张表单照旧开着、照旧「存好接着投」；乙自己存好之后照常接着投。
    func testASaveThatFailsLateLeavesTheFormOpenedAfterItAsItWas() async throws {
        let (store, model) = await rig()
        let saving = try await saveForMineThenReopenForOther(store, model)
        await store.releaseHeldSaves(failing: true)
        let saved = await saving.value
        XCTAssertFalse(saved, "甲的那一份没存上")
        XCTAssertTrue(model.showsWiFiEditor)
        XCTAssertTrue(model.wifiEditorCastsAfterSaving)
        XCTAssertEqual(model.tab, .settings)

        let stored = await model.saveCarWiFi(
            WiFiSection.Save(networkName: "Car-AP-OTHER", password: "87654321"))
        XCTAssertTrue(stored)
        XCTAssertEqual(
            model.savedWiFi?[other], CarWiFiSummary(networkName: "Car-AP-OTHER", hasPassword: true))
        XCTAssertFalse(model.wifiEditorCastsAfterSaving, "乙自己存好了：接着投的那一下办了")
        XCTAssertEqual(model.tab, .cast, "照「开始投屏」办：回到投屏那一页")
    }

    /// 对照：表单一直是这一张（没取消、没换人），存得慢一点：存好照旧接着投。
    func testASlowSaveForTheFormStillOpenCastsAsBefore() async throws {
        let (store, model) = await rig()
        model.showWiFiEditor(for: minePeer, thenCastCar: mine)
        await store.holdSaves()
        let typed = self.typed
        let saving = Task { await model.saveCarWiFi(typed) }
        try await eventually("存卡住了") { await store.savesHeld == 1 }
        XCTAssertEqual(model.tab, .settings, "还没存完：不投")
        await store.releaseHeldSaves()
        let saved = await saving.value
        XCTAssertTrue(saved)
        XCTAssertFalse(model.wifiEditorCastsAfterSaving, "接着投的那一下办了")
        XCTAssertEqual(model.tab, .cast)
    }
}
#endif

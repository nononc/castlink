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

/// 读得慢的热点库：叫它卡住之后，读（摘要、某一台的那一组）读到了东西也先不交，等放行。读到的是开始读那一
/// 刻库里的样子——卡着的工夫里库被改了，它交回去的还是旧的。存、清不卡。
private actor SlowCarWiFiStore: CarWiFiStore {
    private let inner: InMemoryCarWiFiStore
    private var holding = false
    private var held: [OneShotSignal] = []

    init(_ stored: [String: CarWiFiCredentials]) {
        inner = InMemoryCarWiFiStore(stored)
    }

    /// 从这一下起，新开始的读都卡住。
    func holdReads() { holding = true }
    /// 从这一下起，新开始的读不卡了；已经卡着的照旧卡着。
    func passNewReads() { holding = false }
    /// 卡着的那几次读放行。
    func releaseHeldReads() {
        held.forEach { $0.fire() }
        held = []
    }
    /// 卡着几次读。
    var readsHeld: Int { held.count }

    private func waitIfHeld() async {
        guard holding else { return }
        let gate = OneShotSignal()
        held.append(gate)
        _ = await gate.wait()
    }

    func summaries() async -> [String: CarWiFiSummary] {
        let read = await inner.summaries()
        await waitIfHeld()
        return read
    }

    func credentials(for receiver: String) async throws -> CarWiFiCredentials? {
        let read = await inner.credentials(for: receiver)
        await waitIfHeld()
        return read
    }

    func save(networkName: String, password: String?, for receiver: String) async throws {
        await inner.save(networkName: networkName, password: password, for: receiver)
    }

    func clear(for receiver: String) async throws {
        await inner.clear(for: receiver)
    }
}

/// 热点表单打开时要读存着的那一份，读是要等的。等的工夫里别的事照样发生：人开始填了；存了一份新的；表单
/// 收起、又为另一台打开了。晚回来的那一次读不能把这些盖掉。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；库是只在内存里的
/// 那一个外面包了一层「读得慢」，不碰本机钥匙串。名称和密码都是这里现编的。
@MainActor
final class CarWiFiEditorSlowReadInAppTests: XCTestCase {
    private let mine = "easyconn.reverse|HU-0001"
    private let other = "easyconn.reverse|HU-0002"
    private let minePeer = DiscoveredPeer(id: "HU-0001", name: "我的车", sinkID: easyConn, identity: "HU-0001")
    private let otherPeer = DiscoveredPeer(id: "HU-0002", name: "家里的车", sinkID: easyConn, identity: "HU-0002")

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

    private func rig() async -> (SlowCarWiFiStore, CastViewModel) {
        let world = DemoWorld(clock: VirtualClock())
        let store = SlowCarWiFiStore([
            mine: CarWiFiCredentials(networkName: "Car-AP-AB12", password: "12345678"),
            other: CarWiFiCredentials(networkName: "Car-AP-CD34", password: ""),
        ])
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            carWiFi: store)
        return (store, model)
    }

    /// 先开始的一次读卡着没回来，这时存了一份新的（存完重读，读到新的）；卡着的那一次回来了，带的是旧的：
    /// 界面上还是新存的那一份。
    func testAReadThatComesBackLateDoesNotUndoANewerSave() async throws {
        let (store, model) = await rig()
        model.showWiFiEditor(for: minePeer)
        await store.holdReads()
        let late = Task { await model.reloadCarWiFi() }
        try await eventually("先开始的那一次读卡住了") { await store.readsHeld == 1 }
        await store.passNewReads()

        let saved = await model.saveCarWiFi(WiFiSection.Save(networkName: "Car-AP-NEW", password: "87654321"))
        XCTAssertTrue(saved)
        XCTAssertEqual(model.carWiFiSummary, CarWiFiSummary(networkName: "Car-AP-NEW", hasPassword: true))

        await store.releaseHeldReads()
        await late.value
        XCTAssertEqual(
            model.carWiFiSummary, CarWiFiSummary(networkName: "Car-AP-NEW", hasPassword: true),
            "晚回来的那一次读带的是存之前的样子，不算数")
    }

    /// 表单打开时读的是它要填的那一台的：名称和密码一起交回来。没存过的那一台是空的。
    func testTheEditorIsHandedTheRecordOfTheCarItWasOpenedFor() async throws {
        let (_, model) = await rig()
        model.showWiFiEditor(for: minePeer)
        let record = await model.carWiFiForEditor()
        XCTAssertEqual(
            record,
            CarWiFiOnRecord(
                summary: CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true), password: "12345678"))

        model.showsWiFiEditor = false
        model.showWiFiEditor(
            for: DiscoveredPeer(id: "HU-0003", name: "新车", sinkID: easyConn, identity: "HU-0003"))
        let none = await model.carWiFiForEditor()
        XCTAssertEqual(none, CarWiFiOnRecord(summary: nil, password: nil))
    }

    /// 读的工夫里表单收起了、又为另一台打开了：先前那一次读回来不算数（什么都不交），后一次交的是后一台的；
    /// 界面上那一份摘要也是后一台的。
    func testAReadForTheCarTheEditorWasClosedOnIsDropped() async throws {
        let (store, model) = await rig()
        model.showWiFiEditor(for: minePeer)
        await store.holdReads()
        let first = Task { await model.carWiFiForEditor() }
        try await eventually("头一回打开的那一次读卡住了") { await store.readsHeld == 1 }

        model.showsWiFiEditor = false
        model.showWiFiEditor(for: otherPeer)
        await store.passNewReads()
        let second = await model.carWiFiForEditor()
        XCTAssertEqual(
            second,
            CarWiFiOnRecord(
                summary: CarWiFiSummary(networkName: "Car-AP-CD34", hasPassword: false), password: ""))

        await store.releaseHeldReads()
        let stale = await first.value
        XCTAssertNil(stale, "给上一台读的那一份不往这一张表单里放")
        XCTAssertEqual(model.carWiFiSummary, CarWiFiSummary(networkName: "Car-AP-CD34", hasPassword: false))
    }

    /// 读的工夫里人已经开始填了（表单那一页的接法照样走一遍）：读完留着他填的；没动过的照存着的填。
    func testWhatIsTypedWhileTheReadIsPendingSurvivesIt() async throws {
        let (store, model) = await rig()
        model.showWiFiEditor(for: minePeer)
        await store.holdReads()
        var form = WiFiForm()
        let opened = form
        let read = Task { await model.carWiFiForEditor() }
        try await eventually("读卡住了") { await store.readsHeld == 1 }
        form.networkName = "Car-AP-TYPED"
        await store.passNewReads()
        await store.releaseHeldReads()
        let handed = await read.value
        let record = try XCTUnwrap(handed)

        let fill = form.filled(with: record.summary, password: record.password, since: opened)
        XCTAssertEqual(fill.form, WiFiForm(networkName: "Car-AP-TYPED"), "人填的一个字都没换")
        XCTAssertNil(fill.savedPassword)
        let untouched = opened.filled(with: record.summary, password: record.password, since: opened)
        XCTAssertEqual(untouched.form, WiFiForm(networkName: "Car-AP-AB12", password: "12345678"))
        XCTAssertEqual(untouched.savedPassword, "12345678")
    }
}
#endif

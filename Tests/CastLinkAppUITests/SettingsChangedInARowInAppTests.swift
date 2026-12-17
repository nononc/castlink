#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 连着改两项设置：后改的那一下不把先改的盖回去。
///
/// 界面手里有一份设置（快照里的），控制器回话了它才更新。原来除了「投屏协议」「内容源」，别的每一项都是
/// 「拿界面手里那一份改一个字段，整份交给控制器」——刚选了车机浏览器、控制器还没回话就去拨声音，交过去的
/// 那一整份里投屏协议还是旧的，协议就退回去了。现在每一项交过去的只是「改哪一项」
/// （`CastViewModel.changeSettings`）。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；控制器是仿真里的。
@MainActor
final class SettingsChangedInARowInAppTests: XCTestCase {
    private let browser = SinkID("browser.receiver")

    private func makeModel(over world: DemoWorld) async -> CastViewModel {
        CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
    }

    /// 选了车机浏览器，紧跟着（同一下里，控制器还没回话）拨「投屏时传输声音」：两样都留着；退出重开也都在。
    func testSwitchingAudioRightAfterChoosingAProtocolKeepsTheProtocol() async throws {
        let store = InMemoryKeyValueStore()
        let world = DemoWorld(clock: VirtualClock(), store: store)
        let model = await makeModel(over: world)
        XCTAssertNotEqual(model.snapshot.selectedReceiverProtocol, browser, "前提：一开始选的不是车机浏览器")
        XCTAssertTrue(model.snapshot.settings.sendsAudio, "前提：声音开着")

        model.selectReceiverProtocol(browser)
        model.setSendsAudio(false)
        try await world.waitUntil("声音那一下到了控制器") { !$0.settings.sendsAudio }
        let now = await world.controller.snapshot
        XCTAssertEqual(now.selectedReceiverProtocol, browser, "先选的协议没被后拨的声音盖回去")
        XCTAssertEqual(now.settings.preferredReceiverProtocol, browser.raw)

        let reopened = DemoWorld(clock: VirtualClock(), store: store)
        let again = await reopened.controller.snapshot
        XCTAssertEqual(again.selectedReceiverProtocol, browser, "退出重开：协议还是车机浏览器")
        XCTAssertFalse(again.settings.sendsAudio, "退出重开：声音还是关着")
    }

    /// 别的每一个入口也一样：选了协议紧跟着改它，协议都留着，改的那一项也到了。
    func testEveryOtherSettingChangedRightAfterAProtocolKeepsTheProtocol() async throws {
        let changes: [(String, @MainActor (CastViewModel) -> Void, @Sendable (CastSettings) -> Bool)] = [
            ("首页显示投屏画面", { $0.setShowsPreview(false) }, { !$0.showsPreview }),
            ("实验功能的开关", { $0.setExperiment(Experiments.cornerMasks, on: true) }, { $0.cornerMasks }),
            ("帧率上限", { $0.setMaxFrameRate(30) }, { $0.maxFrameRate == 30 }),
            ("分辨率上限", { $0.setResolution(.hd720) }, { $0.resolution == .hd720 }),
            ("投屏期间使用定位", { $0.setLocationWhileCasting(false) }, { !$0.locationWhileCasting }),
            ("恢复后重新连接", { $0.setReconnectsAfterResume(false) }, { !$0.reconnectsAfterResume }),
            ("通话和 Siri 使用车机", { $0.setVoiceThroughCar(false) }, { !$0.voiceThroughCar }),
        ]
        for (what, change, arrived) in changes {
            let world = DemoWorld(clock: VirtualClock())
            let model = await makeModel(over: world)
            model.selectReceiverProtocol(browser)
            change(model)
            try await world.waitUntil("\(what)：改的那一项到了控制器") { arrived($0.settings) }
            let now = await world.controller.snapshot
            XCTAssertEqual(now.selectedReceiverProtocol, browser, "\(what)：先选的协议没被盖回去")
        }
    }

    /// 连着改两项界面手里那一份里的（先声音、再预览），再换协议：三样都在。
    func testThreeChangesInARowAllStay() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let model = await makeModel(over: world)
        model.setSendsAudio(false)
        model.setShowsPreview(false)
        model.selectReceiverProtocol(browser)
        model.setExperiment(Experiments.cornerMasks, on: true)
        try await world.waitUntil("最后一下到了控制器") { $0.settings.cornerMasks }
        let now = await world.controller.snapshot
        XCTAssertFalse(now.settings.sendsAudio)
        XCTAssertFalse(now.settings.showsPreview)
        XCTAssertEqual(now.selectedReceiverProtocol, browser)
        XCTAssertFalse(model.snapshot.settings.sendsAudio, "界面手里那一份也没退回去")
        XCTAssertFalse(model.snapshot.settings.showsPreview)
        XCTAssertTrue(model.snapshot.settings.cornerMasks)
    }
}
#endif

#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 「快捷指令」里的三个操作在视图模型里的入口：问控制器，把答复换成回给「快捷指令」的那一句，带上算不算没办成。
/// 控制器那一头怎么办在 `ShortcutCastTests`，各句怎么写在 `ShortcutCopyTests`。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；控制器是仿真里的。
@MainActor
final class ShortcutsInAppTests: XCTestCase {
    func testTheAnswersComeBackAsTheSentencesShortcutsShows() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)

        // 用户正停在设置那一栏：运行「开始投屏」和点「开始投屏」一样回到投屏那一栏（进度在那里）。
        model.tab = .settings
        let noCar = await model.castForShortcut()
        XCTAssertEqual(noCar, ShortcutReply(line: "尚无使用过的车机，请先在 CastLink 中完成一次投屏。", failed: true))
        XCTAssertEqual(model.tab, .cast)
        let after = await world.controller.snapshot
        XCTAssertNil(after.session, "一台车都没用过：不替用户挑一台投")
        // 「在后台开始投屏」答的是同一套，界面这一头的收拾也一样（人之后打开 App 看到的是投屏那一栏）。
        model.tab = .settings
        let inBackground = await model.castInBackgroundForShortcut()
        XCTAssertEqual(inBackground, noCar)
        XCTAssertEqual(model.tab, .cast)
        model.tab = .settings
        let probe = await model.probeKeepAliveForShortcut()
        XCTAssertEqual(probe, ShortcutReply(line: "此版本不支持后台保活试验。", failed: true), "仿真里没接保活")
        XCTAssertEqual(model.tab, .settings, "试验不投屏，不动界面")
    }

    /// 「快捷指令」那一页是设置页点进去的一条路，画的内容由展示层给。
    func testTheShortcutsPageIsARouteUnderSettings() async {
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        model.settingsPath = [.shortcuts]
        XCTAssertEqual(model.settingsPath, [.shortcuts])
        XCTAssertEqual(model.presentation.shortcutGuide().title, "快捷指令")
        XCTAssertEqual(model.presentation.shortcutGuide().ways.map(\.steps.count), [6, 6])
    }
}
#endif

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

/// 设置里「通话期间保持运行」在视图模型里的入口：选了一档，界面手里那一份当场变、控制器随后收到；选「使用
/// 定位」的那一下去问定位权限；画出来的那一组跟着定位权限说这一档管不管用。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的）；控制器是仿真里的。
@MainActor
final class CallKeepAliveSettingInAppTests: XCTestCase {
    /// 假的定位权限那一头：订上的那一下给一次现在的，用例说变了再给一次；被叫去问权限了几回记着。
    private final class FakeLocationAccess: LocationAccessing, @unchecked Sendable {
        private let lock = NSLock()
        private var access: LocationAccess
        private var onChange: (@Sendable (LocationAccess) -> Void)?
        private var asked = 0

        init(_ access: LocationAccess) { self.access = access }

        func observe(_ onChange: @escaping @Sendable (LocationAccess) -> Void) {
            let current = lock.withLock { () -> LocationAccess in
                self.onChange = onChange
                return access
            }
            onChange(current)
        }

        func request() { lock.withLock { asked += 1 } }

        var requests: Int { lock.withLock { asked } }

        func change(to access: LocationAccess) {
            let handler = lock.withLock { () -> (@Sendable (LocationAccess) -> Void)? in
                self.access = access
                return onChange
            }
            handler?(access)
        }
    }

    func testChoosingUseLocationAsksForLocationAccessAndTheRowFollowsTheAccess() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let location = FakeLocationAccess(.undetermined)
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            locationAccessSource: location)
        func row() -> CallKeepAliveSettingRow {
            model.presentation.callKeepAliveSetting(model.snapshot.settings, access: model.locationAccess)
        }
        XCTAssertEqual(model.locationAccess, .undetermined, "订上的那一下就知道现在的权限")
        XCTAssertEqual(row().selected, .silence, "默认「播放静音」")
        XCTAssertNil(row().warning, "「播放静音」用不着定位：还没问过权限也不提醒")
        XCTAssertNil(row().action)
        XCTAssertEqual(location.requests, 0, "没人选、没开投：不自己去问")

        model.setCallKeepAlive(.off)
        XCTAssertEqual(row().selected, .off, "界面手里那一份当场就变，不等控制器回话")
        XCTAssertNil(row().warning, "「关闭」：权限是什么都不相干")
        XCTAssertEqual(location.requests, 0, "选「关闭」的那一下不问")
        try await world.waitUntil("控制器收到了「关闭」") { $0.settings.callKeepAlive == .off }

        model.setCallKeepAlive(.location)
        XCTAssertEqual(row().selected, .location)
        XCTAssertEqual(location.requests, 1, "选「使用定位」的那一下就去问")
        XCTAssertEqual(row().warning, "尚未允许使用定位，此选项暂不生效。", "选着它而还没有权限：当场说出来")
        XCTAssertEqual(row().action, .requestAccess(title: "允许使用定位"))
        try await world.waitUntil("控制器收到了「使用定位」") { $0.settings.callKeepAlive == .location }

        model.requestLocationAccess()
        XCTAssertEqual(location.requests, 2, "那一组里的按钮也是去问")

        location.change(to: .denied)
        XCTAssertEqual(model.locationAccess, .denied)
        XCTAssertEqual(row().action, .openSystemSettings(title: "前往设置"))
        location.change(to: .whenInUse)
        XCTAssertNil(row().warning, "给了「使用 App 期间」就够：那一组回到平常的样子")
        XCTAssertNil(row().action)

        location.change(to: .denied)
        model.setCallKeepAlive(.silence)
        XCTAssertEqual(row().selected, .silence)
        XCTAssertNil(row().warning, "换回「播放静音」：定位不许用也不相干")
        XCTAssertEqual(location.requests, 2, "选「播放静音」的那一下不问")
        try await world.waitUntil("控制器收到了「播放静音」") { $0.settings.callKeepAlive == .silence }

        // 没接定位那一头的（演示、预览、裁掉同机源的包）：不知道权限，选哪一档也不出事。
        let plain = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        XCTAssertNil(plain.locationAccessSource)
        XCTAssertNil(plain.locationAccess)
        plain.setCallKeepAlive(.location)
        plain.requestLocationAccess()
    }

    /// 「恢复后重新连接」：拨了开关，界面手里那一份当场变、控制器随后收到；不碰定位权限。
    func testFlippingReconnectAfterResumeReachesTheControllerAndAsksForNothing() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let location = FakeLocationAccess(.undetermined)
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            locationAccessSource: location)
        XCTAssertTrue(model.snapshot.settings.reconnectsAfterResume, "默认开")

        model.setReconnectsAfterResume(false)
        XCTAssertFalse(model.snapshot.settings.reconnectsAfterResume, "当场就变")
        try await world.waitUntil("控制器收到了关") { !$0.settings.reconnectsAfterResume }
        model.setReconnectsAfterResume(true)
        try await world.waitUntil("控制器收到了开") { $0.settings.reconnectsAfterResume }
        XCTAssertEqual(location.requests, 0)
        XCTAssertEqual(model.snapshot.settings.callKeepAlive, .silence, "另一项没被带着动")
    }

    /// 「通话和 Siri 使用车机」：默认开；拨了开关，界面手里那一份当场变、控制器随后收到；别的开关不跟着动。
    func testFlippingVoiceThroughCarReachesTheControllerAndLeavesTheOtherSwitchesAlone() async throws {
        let world = DemoWorld(clock: VirtualClock())
        let location = FakeLocationAccess(.undetermined)
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified,
            locationAccessSource: location)
        XCTAssertTrue(model.snapshot.settings.voiceThroughCar, "默认开")

        model.setVoiceThroughCar(false)
        XCTAssertFalse(model.snapshot.settings.voiceThroughCar, "当场就变")
        try await world.waitUntil("控制器收到了关") { !$0.settings.voiceThroughCar }
        model.setVoiceThroughCar(true)
        try await world.waitUntil("控制器收到了开") { $0.settings.voiceThroughCar }
        XCTAssertEqual(location.requests, 0)
        XCTAssertTrue(model.snapshot.settings.reconnectsAfterResume, "别的开关没被带着动")
        XCTAssertTrue(model.snapshot.settings.sendsAudio)
    }
}
#endif

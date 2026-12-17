import CastLinkPorts
import XCTest

@testable import CastLinkAppCore

/// 「投屏期间使用定位」开着的那一遍投屏：这一刻开不开得了定位（`CastLocationStart`）。App 里真去开定位的那一头
/// 照它办——那一头只在苹果平台上编，这里把「开不开」的那一句钉住。
final class CastLocationStartTests: XCTestCase {
    /// 有权限、App 在前台：开。这是苹果文档写明的用法——在前台开起来，退到后台接着用。
    func testWithAccessInTheForegroundItStarts() {
        for access in [LocationAccess.whenInUse, .always] {
            XCTAssertEqual(
                CastLocationStart.decide(
                    access: access, appInBackground: false, declaresBackgroundMode: true),
                .start, "\(access)")
        }
    }

    /// 只有「使用 App 期间」而 App 在后台（快捷指令、蓝牙在后台开的投）：系统不许这时候新开定位，不去开——
    /// 等 App 回到前台再开。
    func testWhileUsingAccessDoesNotStartInTheBackground() {
        XCTAssertEqual(
            CastLocationStart.decide(access: .whenInUse, appInBackground: true, declaresBackgroundMode: true),
            .skip(reason: "background"))
    }

    /// 「始终」：在后台也去开（系统许）。在后台新开的定位保不保得住 App 时灵时不灵，可开了不比不开差。
    func testAlwaysAccessStartsEvenInTheBackground() {
        XCTAssertEqual(
            CastLocationStart.decide(access: .always, appInBackground: true, declaresBackgroundMode: true),
            .start)
    }

    /// 没权限（不许用、还没问过）：不开，在前台在后台都一样。
    func testWithoutAccessItDoesNotStart() {
        for access in [LocationAccess.denied, .undetermined] {
            for background in [false, true] {
                XCTAssertEqual(
                    CastLocationStart.decide(
                        access: access, appInBackground: background, declaresBackgroundMode: true),
                    .skip(reason: "auth"), "\(access)，后台 \(background)")
            }
        }
    }

    /// `Info.plist` 的后台模式里没声明「定位」：一律不开，权限再足也不开——打开后台定位的那一句会让 App 当场
    /// 被系统结束。这一条排在最前面看。
    func testWithoutTheBackgroundModeItNeverStarts() {
        for access in LocationAccess.allCases {
            for background in [false, true] {
                XCTAssertEqual(
                    CastLocationStart.decide(
                        access: access, appInBackground: background, declaresBackgroundMode: false),
                    .skip(reason: "no_background_mode"), "\(access)，后台 \(background)")
            }
        }
    }
}

import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

@testable import CastLinkAppCore

/// 设置页「投屏期间使用定位」那一组画成什么样（`CastPresentation.locationSetting`），和它在 App 里的接法。
final class LocationSettingRowTests: XCTestCase {
    private let zh = CastPresentation(copy: .chineseSimplified)
    private let en = CastPresentation(copy: .english)
    private let footer =
        "通话较长时，系统可能暂停在后台运行的 CastLink，投屏画面随之停止；开启后在投屏期间使用定位，以便通话期间保持运行，"
        + "状态栏会显示定位标记，不读取也不保存位置信息。在后台开始的投屏，需在开始后打开一次 CastLink，此项方可生效；"
        + "更改将于下次投屏时生效。"

    /// 默认开。标题和页脚：页脚说清为什么要它、开了做什么（整个投屏期间用定位、状态栏有标记、位置不读不存）、
    /// 几时不灵（在后台开始的投屏：系统只认「在前台用着、退到后台接着用」的定位，开投之后打开过一次 App 才算数）、
    /// 几时算数（下次投屏）。只写「以便」，不写成一定管用。
    func testTheRowSaysWhatItIsForAndWhenItCounts() {
        XCTAssertEqual(
            zh.locationSetting(CastSettings(), access: .always),
            LocationSettingRow(title: "投屏期间使用定位", isOn: true, footer: footer, warning: nil, action: nil))
        XCTAssertEqual(
            zh.locationSetting(CastSettings(locationWhileCasting: false), access: .always),
            LocationSettingRow(title: "投屏期间使用定位", isOn: false, footer: footer, warning: nil, action: nil))
        XCTAssertFalse(footer.contains("实验"), "这是设置里的一项，不是实验功能")
        let english = en.locationSetting(CastSettings(), access: nil)
        XCTAssertEqual(english.title, "Use Location While Casting")
        XCTAssertEqual(
            english.footer,
            "During a long call the system may pause CastLink in the background, which stops the cast picture; "
                + "when on, CastLink uses location while casting so that it can keep running during calls, shows "
                + "the location indicator in the status bar, and never reads or stores the location. For a cast "
                + "started in the background, this takes effect only after CastLink has been opened once during "
                + "that cast; changes take effect on the next cast.")
    }

    /// 开着而没有定位权限：这一项不生效，当场说出来并给去处——还没问过的是「去问」（系统的弹窗），不许用的是
    /// 「去系统设置」。「使用 App 期间」就够（定位是开投时在前台开的），和「始终」一样不提醒。
    func testTurnedOnWithoutLocationAccessItSaysSoAndOffersTheWayToFixIt() {
        let on = CastSettings(locationWhileCasting: true)
        for access in [LocationAccess.whenInUse, .always] {
            let row = zh.locationSetting(on, access: access)
            XCTAssertNil(row.warning, "\(access)")
            XCTAssertNil(row.action, "\(access)")
        }
        let never = zh.locationSetting(on, access: .undetermined)
        XCTAssertEqual(never.warning, "尚未允许使用定位，此项暂不生效。")
        XCTAssertEqual(never.action, .requestAccess(title: "允许使用定位"))
        let denied = zh.locationSetting(on, access: .denied)
        XCTAssertEqual(denied.warning, "定位权限已关闭，此项不生效。请在系统设置中允许 CastLink 使用定位。")
        XCTAssertEqual(denied.action, .openSystemSettings(title: "前往设置"))
        for warned in [never, denied] {
            XCTAssertTrue(warned.isOn, "开关照存着的值画：只是说它这会儿不管用")
            XCTAssertEqual(warned.footer, footer)
        }

        XCTAssertEqual(
            en.locationSetting(on, access: .undetermined).warning,
            "Location access hasn’t been allowed yet, so this has no effect.")
        XCTAssertEqual(en.locationSetting(on, access: .undetermined).action?.title, "Allow Location Access")
        XCTAssertEqual(
            en.locationSetting(on, access: .denied).warning,
            "Location access is off, so this has no effect. Allow location for CastLink in Settings.")
        XCTAssertEqual(en.locationSetting(on, access: .denied).action?.title, "Open Settings")
    }

    /// 关着的：权限是什么都不相干，不提醒、不带去处。不知道权限的（没接这件事、还没听到头一次）也照平常画。
    func testTurnedOffOrWithAccessUnknownThereIsNothingToWarnAbout() {
        for access in LocationAccess.allCases {
            let row = zh.locationSetting(CastSettings(locationWhileCasting: false), access: access)
            XCTAssertNil(row.warning, "\(access)")
            XCTAssertNil(row.action, "\(access)")
        }
        let unknown = zh.locationSetting(CastSettings(locationWhileCasting: true), access: nil)
        XCTAssertNil(unknown.warning)
        XCTAssertNil(unknown.action)
    }

    /// 实验功能里原来的「通话期间的处理」撤了：表里没有它，字也撤了。
    func testTheCallHandlingExperimentIsGone() {
        XCTAssertNil(Experiments.find("callFreeze"))
        XCTAssertFalse(zh.experimentRows(ExperimentChoices()).contains { $0.id == "callFreeze" })
        for copy in [CastCopy.chineseSimplified, .english] {
            XCTAssertNil(copy.experimentTitle("callFreeze"))
            XCTAssertNil(copy.experimentNote("callFreeze"))
        }
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// 设置页（只在苹果平台上编）得真照展示层给的那一行画：这里拿源码对着，Linux 上也看得住。开关拨的是
    /// 视图模型的 `setLocationWhileCasting`（开的那一下顺手去问权限），按钮去问权限或者去系统设置；没接定位
    /// 那一头的（裁掉了同机源的包、演示）整组不出现。
    func testTheSettingsPageDrawsTheRowAndOnlyWhenLocationIsWired() throws {
        let page = try read("Sources/AppUI/Views/SettingsView.swift")
        for wired in [
            "if model.locationAccessSource != nil { locationSection }",
            "backgroundSections",
            "model.presentation.locationSetting(model.snapshot.settings, access: model.locationAccess)",
            "set: { model.setLocationWhileCasting($0) })",
            "case .requestAccess: model.requestLocationAccess()",
            "case .openSystemSettings:",
            "if let warning = row.warning {",
        ] {
            XCTAssertTrue(page.contains(wired), "SettingsView.swift 里没有 \(wired)")
        }
        let model = try read("Sources/AppUI/CastViewModel.swift")
        XCTAssertTrue(
            model.contains(
                """
                    public func setLocationWhileCasting(_ on: Bool) {
                        changeSettings { $0.locationWhileCasting = on }
                        if on { locationAccessSource?.request() }
                    }
                """), "开的那一下就去问定位权限：人正在这一页上，知道为什么问")
    }

    /// 苹果端入口接线（Linux 不编 `App/`，拿源码文字钉死）：定位只听控制器那一声「这一遍投屏要不要开着定位」
    /// （`castUsesLocation`）——说「要」就开，说「不要」就关。那一声只在实际开投、收场时来，带的是开投那一刻
    /// 设置里的值（`CastUsesLocationTests`）。保活自己的起止（`castWillStart` / `castDidEnd`）不碰定位：快捷
    /// 指令在后台等车的那一段也叫它们，那时没有投屏；也不自己去读存着的设置——那样读到的是保活办到这一步时的
    /// 值，不是开投那一刻的。定位那一头建一个，保活和设置页用的是同一个。
    func testAppCompositionRootTurnsLocationOnOnlyWhenTheControllerSaysThisCastUsesIt() throws {
        let keepAlive = try read("App/CastLinkApp/LiveKeepAlive.swift")
        XCTAssertTrue(
            keepAlive.contains(
                """
                    func castUsesLocation(_ uses: Bool) {
                        if uses { location.castBegan() } else { location.castEnded() }
                    }
                """), "LiveKeepAlive.swift：定位跟着 castUsesLocation 开关")
        XCTAssertEqual(
            keepAlive.components(separatedBy: "location.castBegan()").count - 1, 1, "开定位只有那一处")
        XCTAssertEqual(
            keepAlive.components(separatedBy: "location.castEnded()").count - 1, 1, "关定位只有那一处")
        XCTAssertFalse(keepAlive.contains("wantsLocation"), "保活不自己判断这一遍开不开定位")
        let environment = try read("App/CastLinkApp/LiveEnvironment.swift")
        XCTAssertTrue(
            environment.contains("location: location ?? CastLocationKeepAlive(notes: notes)"),
            "LiveEnvironment.swift：定位那一头交给保活")
        XCTAssertFalse(environment.contains("locationWhileCasting"), "组合根不去读存着的设置：值由控制器给")
        XCTAssertFalse(environment.contains("wantsLocation"))
        let app = try read("App/CastLinkApp/CastLinkApp.swift")
        for wired in [
            "location = CastLocationKeepAlive(notes: diagnostics?.notes)",
            "testPicture: testPicture, startsSourceEarly: startsSourceEarly, location: location)",
            "locationAccessSource: location,",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
        // 原来实验功能里那两档的接线都撤了。
        for path in [
            "App/CastLinkApp/LiveKeepAlive.swift", "App/CastLinkApp/LiveEnvironment.swift",
            "App/CastLinkApp/CastLinkApp.swift", "App/CastLinkApp/ExperimentalCarPlayRegistration.swift",
        ] {
            XCTAssertFalse(try read(path).contains("callFreeze"), "\(path) 里还有 callFreeze")
        }
    }

    /// 定位要系统认：后台模式里有「定位」，两句权限说明两种语言都有、说的是「投屏期间」。真去开定位的那一头
    /// 守的几条也钉住：开之前照 `CastLocationStart` 问一句（里面先看后台模式里有没有「定位」——没有的话打开
    /// 后台定位那一句会让 App 当场崩）；位置本身一个字都不读；精度、距离过滤、后台定位指示照系统保着 App 不被
    /// 挂起的条件配（苹果工程师在开发者论坛 thread/726945 的答复，iOS 16.4 起；真机上用最粗的精度试过，保不住）。
    func testTheLocationEndKeepsToWhatTheSystemAsksFor() throws {
        let plist = try read("App/CastLinkApp/Info.plist")
        XCTAssertTrue(plist.contains("<string>location</string>"))
        for key in ["NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"] {
            XCTAssertTrue(plist.contains("<key>\(key)</key>"), "Info.plist 里没有 \(key)")
            for language in ["zh-Hans", "en"] {
                let strings = try read("App/CastLinkApp/\(language).lproj/InfoPlist.strings")
                XCTAssertTrue(strings.contains("\"\(key)\" = \""), "\(language) 的权限说明里没有 \(key)")
            }
        }
        XCTAssertTrue(plist.contains("CastLink 在投屏期间借助定位保持后台运行，不读取也不保存位置信息。"))
        XCTAssertFalse(plist.contains("仅在通话期间"), "现在是整个投屏期间都开着")
        XCTAssertFalse(try read("App/CastLinkApp/zh-Hans.lproj/InfoPlist.strings").contains("仅在通话期间"))
        XCTAssertFalse(try read("App/CastLinkApp/en.lproj/InfoPlist.strings").contains("during phone calls"))

        let location = try read("App/CastLinkApp/CastLocationKeepAlive.swift")
        for wired in [
            "CastLocationStart.decide(",
            "declaresBackgroundMode: backgroundModes.contains(\"location\")",
            "created.desiredAccuracy = kCLLocationAccuracyHundredMeters",
            "created.distanceFilter = kCLDistanceFilterNone",
            "created.showsBackgroundLocationIndicator = true",
            "created.pausesLocationUpdatesAutomatically = false",
            "CLBackgroundActivitySession()",
        ] {
            XCTAssertTrue(location.contains(wired), "CastLocationKeepAlive.swift 里没有 \(wired)")
        }
        XCTAssertFalse(location.contains(".coordinate"), "位置本身一个字都不读")
        XCTAssertFalse(location.contains("kCLLocationAccuracyThreeKilometers"), "粗精度保不住 App：不许改回去")
        XCTAssertFalse(location.contains("kCLLocationAccuracyKilometer"), "粗精度保不住 App：不许改回去")
        XCTAssertFalse(location.contains("requestAlwaysAuthorization"), "在前台开的定位「使用 App 期间」就够，不去要「始终」")
    }
}

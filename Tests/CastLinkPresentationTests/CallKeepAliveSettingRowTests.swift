import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

@testable import CastLinkAppCore

/// 设置页「通话期间保持运行」那一组画成什么样（`CastPresentation.callKeepAliveSetting`），和它在 App 里的接法。
final class CallKeepAliveSettingRowTests: XCTestCase {
    private let zh = CastPresentation(copy: .chineseSimplified)
    private let en = CastPresentation(copy: .english)
    private let why = "通话较长时，系统可能暂停在后台运行的 CastLink，投屏画面随之停止。"
    private let tail = "更改将于下次投屏时生效。"
    private let options: [CallKeepAliveSettingRow.Option] = [
        .init(id: .silence, title: "播放静音"), .init(id: .location, title: "使用定位"),
        .init(id: .off, title: "关闭"),
    ]

    private func footer(_ choice: CastSettings.CallKeepAlive) -> String {
        switch choice {
        case .silence:
            return why
                + "「播放静音」在通话期间继续播放用于保持后台运行的静音；通话声音出现异常或投屏画面仍然停止时，可改用「使用定位」。"
                + tail
        case .location:
            return why
                + "「使用定位」在投屏期间使用定位，状态栏会显示定位标记，不读取也不保存位置信息；"
                + "在后台开始的投屏，需在开始后打开一次 CastLink 方可生效。" + tail
        case .off:
            return why + "「关闭」时不作处理：通话较长时投屏画面停止，通话结束后恢复。" + tail
        }
    }

    /// 一行下拉，三档照「播放静音、使用定位、关闭」的先后，默认选着「播放静音」。页脚说清为什么要它、选着的那
    /// 一档做什么、几时算数（下次投屏）：「播放静音」写明通话声音不对、画面照样停时换哪一档，不写成一定管用；「使用定位」
    /// 说状态栏有标记、位置不读不存、在后台开始的投屏几时才灵；「关闭」说后果。
    func testTheRowOffersThreeChoicesAndTheFooterSpeaksOfTheChosenOne() {
        XCTAssertEqual(
            zh.callKeepAliveSetting(CastSettings(), access: .always),
            CallKeepAliveSettingRow(
                title: "通话期间保持运行", options: options, selected: .silence, footer: footer(.silence),
                warning: nil, action: nil))
        for choice in CastSettings.CallKeepAlive.allCases {
            let row = zh.callKeepAliveSetting(CastSettings(callKeepAlive: choice), access: .always)
            XCTAssertEqual(
                row,
                CallKeepAliveSettingRow(
                    title: "通话期间保持运行", options: options, selected: choice, footer: footer(choice),
                    warning: nil, action: nil))
            XCTAssertFalse(row.footer.contains("实验"), "这是设置里的一项，不是实验功能")
        }
        let english = en.callKeepAliveSetting(CastSettings(), access: nil)
        XCTAssertEqual(english.title, "Keep Running During Calls")
        XCTAssertEqual(english.options.map(\.title), ["Play Silent Audio", "Use Location", "Off"])
        XCTAssertEqual(english.options.map(\.id), [.silence, .location, .off])
        let because =
            "During a long call the system may pause CastLink in the background, which stops the cast picture. "
        let then = " Changes take effect on the next cast."
        XCTAssertEqual(
            english.footer,
            because
                + "During calls, Play Silent Audio keeps playing the silent audio that keeps CastLink running "
                + "in the background. If call audio sounds wrong or the picture still stops, try Use "
                + "Location instead." + then)
        XCTAssertEqual(
            en.callKeepAliveSetting(CastSettings(callKeepAlive: .location), access: nil).footer,
            because
                + "Use Location uses location while casting, shows the location indicator in the status bar, "
                + "and never reads or stores the location. For a cast started in the background, it takes "
                + "effect only after CastLink has been opened once during that cast." + then)
        XCTAssertEqual(
            en.callKeepAliveSetting(CastSettings(callKeepAlive: .off), access: nil).footer,
            because
                + "Off does nothing about this: the picture stops during a long call and comes back after the "
                + "call ends." + then)
    }

    /// 选着「使用定位」而没有定位权限：这一档不生效，当场说出来并给去处——还没问过的是「去问」（系统的弹窗），
    /// 不许用的是「去系统设置」。「使用 App 期间」就够（定位是开投时在前台开的），和「始终」一样不提醒。
    func testUseLocationWithoutLocationAccessSaysSoAndOffersTheWayToFixIt() {
        let chosen = CastSettings(callKeepAlive: .location)
        for access in [LocationAccess.whenInUse, .always] {
            let row = zh.callKeepAliveSetting(chosen, access: access)
            XCTAssertNil(row.warning, "\(access)")
            XCTAssertNil(row.action, "\(access)")
        }
        let never = zh.callKeepAliveSetting(chosen, access: .undetermined)
        XCTAssertEqual(never.warning, "尚未允许使用定位，此选项暂不生效。")
        XCTAssertEqual(never.action, .requestAccess(title: "允许使用定位"))
        let denied = zh.callKeepAliveSetting(chosen, access: .denied)
        XCTAssertEqual(denied.warning, "定位权限已关闭，此选项不生效。请在系统设置中允许 CastLink 使用定位。")
        XCTAssertEqual(denied.action, .openSystemSettings(title: "前往设置"))
        for warned in [never, denied] {
            XCTAssertEqual(warned.selected, .location, "选着的照存着的值画：只是说它这会儿不管用")
            XCTAssertEqual(warned.footer, footer(.location))
        }

        XCTAssertEqual(
            en.callKeepAliveSetting(chosen, access: .undetermined).warning,
            "Location access hasn’t been allowed yet, so this has no effect.")
        XCTAssertEqual(
            en.callKeepAliveSetting(chosen, access: .undetermined).action?.title, "Allow Location Access")
        XCTAssertEqual(
            en.callKeepAliveSetting(chosen, access: .denied).warning,
            "Location access is off, so this has no effect. Allow location for CastLink in Settings.")
        XCTAssertEqual(en.callKeepAliveSetting(chosen, access: .denied).action?.title, "Open Settings")
    }

    /// 别的两档用不着定位：权限是什么都不相干，不提醒、不带去处——默认的「播放静音」在没问过定位权限的手机上
    /// 也是干干净净的一行。不知道权限的（没接这件事、还没听到头一次）也照平常画。
    func testTheOtherChoicesOrWithAccessUnknownThereIsNothingToWarnAbout() {
        for choice in [CastSettings.CallKeepAlive.silence, .off] {
            for access in LocationAccess.allCases {
                let row = zh.callKeepAliveSetting(CastSettings(callKeepAlive: choice), access: access)
                XCTAssertNil(row.warning, "\(choice) \(access)")
                XCTAssertNil(row.action, "\(choice) \(access)")
            }
        }
        let unknown = zh.callKeepAliveSetting(CastSettings(callKeepAlive: .location), access: nil)
        XCTAssertNil(unknown.warning)
        XCTAssertNil(unknown.action)
    }

    /// 实验功能里的「通话时继续播放静音」转成了这里的「播放静音」一档：表里没有它，字也撤了。
    func testTheSilenceThroughCallsExperimentIsGone() {
        XCTAssertNil(Experiments.find("silenceThroughCalls"))
        XCTAssertFalse(zh.experimentRows(ExperimentChoices()).contains { $0.id == "silenceThroughCalls" })
        for copy in [CastCopy.chineseSimplified, .english] {
            XCTAssertNil(copy.experimentTitle("silenceThroughCalls"))
            XCTAssertNil(copy.experimentNote("silenceThroughCalls"))
        }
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

    /// 设置页（只在苹果平台上编）得真照展示层给的那一行画：这里拿源码对着，Linux 上也看得住。下拉选的是
    /// 视图模型的 `setCallKeepAlive`（选「使用定位」的那一下顺手去问权限），按钮去问权限或者去系统设置；没接
    /// 定位那一头的（裁掉了同机源的包、演示）整组不出现。原来那个开关不留。
    func testTheSettingsPageDrawsTheRowAndOnlyWhenLocationIsWired() throws {
        let page = try read("Sources/AppUI/Views/SettingsView.swift")
        for wired in [
            "if model.locationAccessSource != nil { callKeepAliveSection }",
            "backgroundSections",
            "let row = model.presentation.callKeepAliveSetting(",
            "model.snapshot.settings, access: model.locationAccess)",
            "get: { row.selected },",
            "set: { model.setCallKeepAlive($0) })",
            "ForEach(row.options) { option in",
            "Text(option.title).tag(option.id)",
            ".pickerStyle(.menu)",
            "case .requestAccess: model.requestLocationAccess()",
            "case .openSystemSettings:",
            "if let warning = row.warning {",
        ] {
            XCTAssertTrue(page.contains(wired), "SettingsView.swift 里没有 \(wired)")
        }
        XCTAssertFalse(page.contains("locationSection"), "原来那一组开关撤了")
        let model = try read("Sources/AppUI/CastViewModel.swift")
        XCTAssertTrue(
            model.contains(
                """
                    public func setCallKeepAlive(_ choice: CastSettings.CallKeepAlive) {
                        changeSettings { $0.callKeepAlive = choice }
                        if choice == .location { locationAccessSource?.request() }
                    }
                """), "选「使用定位」的那一下就去问定位权限：人正在这一页上，知道为什么问")
        XCTAssertFalse(model.contains("setLocationWhileCasting"))
    }

    /// 苹果端入口接线（Linux 不编 `App/`，拿源码文字钉死）：通话期间靠哪一样保持运行只听控制器那一声
    /// （`castKeepsRunningDuringCalls`）——那一档原样交给保活的规则（「播放静音」由它办），说「使用定位」就开
    /// 定位，别的两档就关。那一声只在实际开投、收场时来，带的是开投那一刻设置里的值（`CastCallKeepAliveTests`）。
    /// 保活自己的起止（`castWillStart` / `castDidEnd`）不碰这两样：快捷指令在后台等车的那一段也叫它们，那时
    /// 没有投屏，不该开定位（那一段控制器只说「播放静音」或者「关闭」）；也不自己去读存着的设置——那样读到的
    /// 是保活办到这一步时的值，不是开投那一刻的。定位那一头建一个，保活和设置页用的是同一个。
    func testAppCompositionRootKeepsRunningDuringCallsTheWayTheControllerSaysForThisCast() throws {
        let keepAlive = try read("App/CastLinkApp/LiveKeepAlive.swift")
        XCTAssertTrue(
            keepAlive.contains(
                """
                    func castKeepsRunningDuringCalls(with choice: CastSettings.CallKeepAlive) {
                        rules.castKeepsRunningDuringCalls(with: choice)
                        if choice == .location { location.castBegan() } else { location.castEnded() }
                    }
                """), "LiveKeepAlive.swift：规则和定位都跟着 castKeepsRunningDuringCalls 走")
        XCTAssertEqual(
            keepAlive.components(separatedBy: "location.castBegan()").count - 1, 1, "开定位只有那一处")
        XCTAssertEqual(
            keepAlive.components(separatedBy: "location.castEnded()").count - 1, 1, "关定位只有那一处")
        XCTAssertFalse(keepAlive.contains("wantsLocation"), "保活不自己判断这一遍开不开定位")
        let environment = try read("App/CastLinkApp/LiveEnvironment.swift")
        XCTAssertTrue(
            environment.contains("location: location ?? CastLocationKeepAlive(notes: notes)"),
            "LiveEnvironment.swift：定位那一头交给保活")
        for stale in ["callKeepAlive", "locationWhileCasting", "wantsLocation", "playsThroughCalls"] {
            XCTAssertFalse(environment.contains(stale), "组合根不去读存着的设置：值由控制器给（\(stale)）")
        }
        XCTAssertFalse(keepAlive.contains("playsThroughCalls"), "保活不自己判断通话期间播不播")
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

import CastLinkAppCore
import CastLinkPresentation
import XCTest

/// 设置页「快捷指令」那一行和点进去的那一页（`CastPresentation.shortcutGuide`），和 App 里向系统登记
/// 「快捷指令」操作的那几处（只在 Mac 上编，这里按源码文字核）。
final class ShortcutGuideTests: XCTestCase {
    private var repository: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ file: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(file), encoding: .utf8)
    }

    /// 那一页：一句说明，然后「前台投屏」「后台投屏」各一组——一句这种方式是什么、六步怎么建，最后一句补充。两组
    /// 的步骤只差第五步选哪个操作，各自写全，不叫人照着另一组换着读。触发条件写的是连接车辆蓝牙（上车时最早
    /// 发生的那一件；换成接入车机热点的写在补充里）。第五步里操作的名字就是「快捷指令」里那个操作的名字。
    func testTheChineseGuideReadsAsFollows() throws {
        let guide = CastPresentation(copy: .chineseSimplified).shortcutGuide()
        XCTAssertEqual(guide.title, "快捷指令")
        XCTAssertEqual(
            guide.intro, "在「快捷指令」中创建自动化后，手机连接车辆蓝牙时将自动开始投屏。有前台投屏和后台投屏两种方式，选用一种即可。")
        XCTAssertEqual(guide.ways.map(\.id), ["foreground", "background"])
        XCTAssertEqual(guide.ways.map(\.title), ["前台投屏", "后台投屏"])
        XCTAssertEqual(
            guide.ways.map(\.summary),
            [
                "运行「开始投屏」：打开 CastLink 并开始投屏。手机锁定时，需先解锁。",
                "运行「在后台开始投屏」：不打开 CastLink，在后台开始投屏。手机锁定时也可运行。",
            ])
        let steps: (String) -> [String] = { action in
            [
                "打开「快捷指令」，轻点底部的「自动化」。",
                "轻点右上角的加号，新建自动化。",
                "选择「蓝牙」，并选择车辆的蓝牙设备。",
                "选择「立即运行」。",
                "添加操作，搜索 CastLink，选择「\(action)」。",
                "轻点「完成」。",
            ]
        }
        XCTAssertEqual(guide.ways.map(\.steps), [steps("开始投屏"), steps("在后台开始投屏")])
        XCTAssertEqual(guide.footer, "触发条件也可选择「无线局域网」并选择车机热点。")
    }

    func testTheEnglishGuideReadsAsFollows() throws {
        let guide = CastPresentation(copy: .english).shortcutGuide()
        XCTAssertEqual(guide.title, "Shortcuts")
        XCTAssertEqual(
            guide.intro,
            "After an automation is created in Shortcuts, casting starts automatically when the phone connects "
                + "to the car’s Bluetooth. Casting can start in the foreground or in the background; "
                + "use one of the two.")
        XCTAssertEqual(guide.ways.map(\.title), ["Casting in the Foreground", "Casting in the Background"])
        XCTAssertEqual(
            guide.ways.map(\.summary),
            [
                "Runs Start Casting: opens CastLink and starts casting. While the phone is locked, "
                    + "it has to be unlocked first.",
                "Runs Start Casting in Background: starts casting without opening CastLink. "
                    + "It also runs while the phone is locked.",
            ])
        let steps: (String) -> [String] = { action in
            [
                "Open Shortcuts and tap Automation at the bottom.",
                "Tap the plus button at the top right to create an automation.",
                "Choose Bluetooth, then choose the car’s Bluetooth device.",
                "Choose Run Immediately.",
                "Add an action, search for CastLink, and choose \(action).",
                "Tap Done.",
            ]
        }
        XCTAssertEqual(
            guide.ways.map(\.steps), [steps("Start Casting"), steps("Start Casting in Background")])
        XCTAssertEqual(guide.footer, "The trigger can also be Wi‑Fi: choose the car’s hotspot.")
    }

    /// 那一页在界面上（只在 Mac 上编得到，这里照源文件钉住）：最上面一行说明；两种方式各一组，组头是名字和那一句
    /// 是什么，下面是编了号的几步；最后是补充的那一句和系统给的「在快捷指令中打开」。
    func testThePageShowsBothWaysEachWithItsOwnSteps() throws {
        let settings = try text("Sources/AppUI/Views/SettingsView.swift")
        for wired in [
            "Section {\n                Text(guide.intro)",
            "ForEach(guide.ways) { way in\n                Section {\n"
                + "                    ForEach(Array(way.steps.enumerated()), id: \\.offset) { index, step in",
            "                } header: {\n                    VStack(alignment: .leading, spacing: 4) {\n"
                + "                        Text(way.title)",
            "                        Text(way.summary)",
            "            } header: {\n                Text(guide.footer)",
            "ShortcutsLink()",
        ] {
            XCTAssertTrue(settings.contains(wired), "SettingsView.swift 里没有 \(wired)")
        }
        XCTAssertFalse(settings.contains("guide.steps"), "步骤跟着各自的那一种方式走")
    }

    /// 设置页上那一行的名字和下面那一句；这一项不在「实验功能」里（没有开关，操作一直可用）。
    func testTheSettingsRowIsNamedAndExplainedAndThereIsNoExperimentSwitch() {
        let chinese = CastPresentation(copy: .chineseSimplified).shortcutGuide()
        XCTAssertEqual(chinese.title, CastCopy.chineseSimplified.shortcutsTitle)
        XCTAssertEqual(
            CastCopy.chineseSimplified.shortcutsFooter,
            "可在「快捷指令」中运行「开始投屏」或「在后台开始投屏」，也可创建自动化在上车时自动开始投屏。")
        XCTAssertEqual(
            CastCopy.english.shortcutsFooter,
            "Run Start Casting or Start Casting in Background from Shortcuts, or create an automation that "
                + "starts casting when getting in the car.")
        XCTAssertNil(Experiments.find("shortcutCast"))
        XCTAssertFalse(Experiments.all.contains { $0.id.lowercased().contains("shortcut") })
    }

    /// 向系统登记操作的那个文件里，名字和说明是编进安装包的固定写法（开发语言是中文），英文在
    /// `en.lproj/Localizable.strings`：两边都和 `CastCopy` 一字不差。
    func testTheIntentsCarryTheSameWordsAsTheCopy() throws {
        let (chinese, english) = (CastCopy.chineseSimplified, CastCopy.english)
        let intents = try text("App/CastLinkApp/CastLinkIntents.swift")
        let translations = try text("App/CastLinkApp/en.lproj/Localizable.strings")
        let pairs = [
            (chinese.shortcutCastTitle, english.shortcutCastTitle),
            (chinese.shortcutCastDescription, english.shortcutCastDescription),
            (chinese.shortcutBackgroundCastTitle, english.shortcutBackgroundCastTitle),
            (chinese.shortcutBackgroundCastDescription, english.shortcutBackgroundCastDescription),
        ]
        for (zh, en) in pairs {
            XCTAssertTrue(intents.contains("\"\(zh)\""), "操作里没有「\(zh)」")
            XCTAssertTrue(translations.contains("\"\(zh)\" = \"\(en)\";"), "英文里没有「\(zh)」对应的「\(en)」")
        }
        let declared = "static let title: LocalizedStringResource = "
        XCTAssertTrue(intents.contains("\(declared)\"\(chinese.shortcutCastTitle)\""))
        XCTAssertTrue(intents.contains("\(declared)\"\(chinese.shortcutBackgroundCastTitle)\""))
        // 「后台保活试验」那个操作撤了：登记操作的文件、两份译文里都没有它。
        XCTAssertEqual(intents.components(separatedBy: declared).count - 1, 2, "只登记两个操作")
        let chineseNames = try text("App/CastLinkApp/zh-Hans.lproj/Localizable.strings")
        for file in [intents, translations, chineseNames] {
            XCTAssertFalse(file.contains("保活试验"))
            XCTAssertFalse(file.contains("静音保活 2 分钟"))
            XCTAssertFalse(file.contains("Keep-Alive Test"))
        }

        // 随安装包带的一条现成的快捷指令：口令的英文在 `en.lproj/AppShortcuts.strings`（那个文件里只放口令：短标题
        // 放进去的话构建工具把每一行都报成「没有用到的口令」）；短标题和操作的名字是同样的字，英文在上面那张表里。
        let phrases = try text("App/CastLinkApp/en.lproj/AppShortcuts.strings")
        XCTAssertTrue(intents.contains("phrases: [\"用 \\(.applicationName) 开始投屏\"]"))
        XCTAssertEqual(
            phrases,
            """
            "用 ${applicationName} 开始投屏" = "Start casting with ${applicationName}";

            """)
        XCTAssertTrue(intents.contains("shortTitle: \"\(chinese.shortcutCastTitle)\""))
        XCTAssertFalse(intents.contains("投屏状态"), "「投屏状态」那个操作撤了")
    }

    /// 操作运行时问的是进程里唯一的那一份启动对象（窗口用的也是它），两个操作各问各的那一句；「开始投屏」
    /// 先把 App 带到前台，「在后台开始投屏」不带。
    func testTheIntentsAskTheOneStartupObject() throws {
        let app = try text("App/CastLinkApp/CastLinkApp.swift")
        XCTAssertTrue(app.contains("@StateObject private var startup = Startup.shared"))
        XCTAssertTrue(app.contains("static let shared = Startup()"))
        XCTAssertFalse(app.contains("= Startup()\n\n    var body"), "窗口不另建一份")
        let intents = try text("App/CastLinkApp/CastLinkIntents.swift")
        let asks = "await Startup.shared.answerShortcut { await $0."
        XCTAssertTrue(intents.contains("\(asks)castForShortcut() }"))
        XCTAssertTrue(intents.contains("\(asks)castInBackgroundForShortcut() }"))
        let start = try XCTUnwrap(intents.range(of: "struct StartCastIntent"))
        let background = try XCTUnwrap(intents.range(of: "struct StartCastInBackgroundIntent"))
        XCTAssertNil(intents.range(of: "struct KeepAliveProbeIntent"), "「后台保活试验」那个操作撤了")
        XCTAssertEqual(intents.components(separatedBy: asks).count - 1, 2, "只有这两个操作问它")
        let shortcuts = try XCTUnwrap(intents.range(of: "struct CastLinkShortcuts"))
        XCTAssertLessThan(start.lowerBound, background.lowerBound)
        XCTAssertLessThan(background.lowerBound, shortcuts.lowerBound)
        let startIntent = intents[start.lowerBound..<background.lowerBound]
        XCTAssertTrue(startIntent.contains("static let openAppWhenRun = true"))
        // 「在后台开始投屏」：不把 App 带到前台（锁着屏也运行）；登记成会开始播放声音的操作，系统才许它在后台把
        // 保活点起来；后台里用蓝牙要在 Info.plist 里登记。那个登记法在 iOS 16 上叫 `AudioStartingIntent`，iOS 17
        // 起改名 `AudioPlaybackIntent`：操作本身不设版本下限（App 最低 iOS 16），两个名字都登记，新名字那一个
        // 标 iOS 17 起。
        let backgroundIntent = intents[background.lowerBound..<shortcuts.lowerBound]
        XCTAssertTrue(backgroundIntent.contains("static let openAppWhenRun = false"))
        XCTAssertTrue(intents.contains("\nstruct StartCastInBackgroundIntent: AudioStartingIntent {"))
        XCTAssertFalse(
            intents.contains("*)\nstruct StartCastInBackgroundIntent"), "操作本身不设版本下限")
        XCTAssertTrue(
            backgroundIntent.contains(
                "@available(iOS 17.0, *)\nextension StartCastInBackgroundIntent: AudioPlaybackIntent {}"))
        XCTAssertTrue(
            backgroundIntent.contains(
                "static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed"))
        let plist = try text("App/CastLinkApp/Info.plist")
        XCTAssertTrue(plist.contains("<string>bluetooth-central</string>"))
        XCTAssertTrue(plist.contains("<string>audio</string>"))
        // 蓝牙那一头的接线：「许在后台起」经同一个口子到连接器；在后台起的那一回通道点着服务号听。
        XCTAssertTrue(app.contains("asksInBackground: { askCar.asksInBackground() }"))
        XCTAssertTrue(app.contains("inBackground: { bluetoothCar.permitTheNextAskInBackground() }"))
        XCTAssertTrue(app.contains("listensInBackground: script.listensInBackground"))
        let link = try text("Sources/Adapters/SystemRuntime/BluetoothCarLinkCentral.swift")
        XCTAssertTrue(link.contains("withServices: listensInBackground ? advertised : nil"))
        // 办成了只交回那一句、不弹；没办成的抛出去，「快捷指令」把原因显示出来（自动化在跑的时候不打扰）。
        XCTAssertFalse(intents.contains("ProvidesDialog"))
        let thrown = "if reply.failed { throw ShortcutFailure(line: reply.line) }"
        XCTAssertEqual(intents.components(separatedBy: thrown).count - 1, 2, "两个操作都这样")
        XCTAssertEqual(intents.components(separatedBy: "return .result(value: reply.line)").count - 1, 2)
    }
}

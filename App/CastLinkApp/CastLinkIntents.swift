import AppIntents
import CastLinkAppUI
import Foundation

// 「快捷指令」里 CastLink 名下的操作。App 里对应的是设置页「快捷指令」那一行（建自动化的步骤）；操作一直可用，
// 没有开关。
//
// 名字和说明是系统要的固定写法（开发语言是中文，英文在 `en.lproj/Localizable.strings`），和 `CastCopy` 里
// 的一字不差（`ShortcutGuideTests` 核）；运行之后回的那一句由视图模型照 `CastCopy` 给（`ShortcutReply`）。
//
// 操作运行时 App 可能还没有窗口（系统为了运行操作把 App 叫起来）：控制器由 `Startup.shared` 建，窗口后到的
// 用同一份。

/// 没办成：「快捷指令」把这一句当成出错的原因显示出来（自动化在跑的时候也会提示）。办成了的不抛、不弹，
/// 只把那一句当结果交回。
struct ShortcutFailure: Error, CustomLocalizedStringResourceConvertible {
    let line: String

    var localizedStringResource: LocalizedStringResource { "\(line)" }
}

/// 「开始投屏」：向上次使用的车机开始投屏（`CastController.castForShortcut()`）。先把 App 带到前台再运行——
/// 投屏的那几条路（带着热点请系统换网、经蓝牙向车机取热点）都只在前台走。
struct StartCastIntent: AppIntent {
    static let title: LocalizedStringResource = "开始投屏"
    static let description = IntentDescription("向上次使用的车机开始投屏。")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let reply = await Startup.shared.answerShortcut { await $0.castForShortcut() }
        if reply.failed { throw ShortcutFailure(line: reply.line) }
        return .result(value: reply.line)
    }
}

/// 「在后台开始投屏」：不把 App 带到前台（`CastController.castInBackgroundForShortcut()`），所以手机锁着
/// 也运行，系统不先要解锁。登记成「会开始播放声音的操作」：系统才许 App 在后台把静音保活点起来，进程才活得到
/// 投屏起来。这个登记法在 iOS 16 上叫 `AudioStartingIntent`，iOS 17 起改名 `AudioPlaybackIntent`（老名字标了
/// 弃用）：操作本身照老名字登记、不设版本下限（App 最低 iOS 16），新名字在下面另登记一遍、标 iOS 17 起——
/// 各版本的系统认它自己的那一个。老名字在编译时有一条弃用警告，留着：iOS 16 上只有它。不放进现成的快捷指令里
/// （设置页「快捷指令」那一页写着怎么建自动化；操作列表里搜得到）。
struct StartCastInBackgroundIntent: AudioStartingIntent {
    static let title: LocalizedStringResource = "在后台开始投屏"
    static let description = IntentDescription("不打开 CastLink，在后台向上次使用的车机开始投屏；手机锁定时也可运行。")
    static let openAppWhenRun = false
    static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let reply = await Startup.shared.answerShortcut { await $0.castInBackgroundForShortcut() }
        if reply.failed { throw ShortcutFailure(line: reply.line) }
        return .result(value: reply.line)
    }
}

@available(iOS 17.0, *)
extension StartCastInBackgroundIntent: AudioPlaybackIntent {}

/// 「后台保活试验」：不投屏，只在后台把静音保活点起来保两分钟、每 10 秒记一笔
/// （`CastController.probeKeepAliveForShortcut()`）。拿来在真机上验系统在后台把 App 叫起来之后撑不撑得住；
/// 所以不把 App 带到前台，也不放进现成的快捷指令里（要用的人在操作列表里搜得到）。
struct KeepAliveProbeIntent: AppIntent {
    static let title: LocalizedStringResource = "后台保活试验"
    static let description = IntentDescription("在后台开启静音保活 2 分钟并记入诊断信息，用于验证能否在后台开始投屏。")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let reply = await Startup.shared.answerShortcut { await $0.probeKeepAliveForShortcut() }
        if reply.failed { throw ShortcutFailure(line: reply.line) }
        return .result(value: reply.line)
    }
}

/// 随安装包带的一条现成的快捷指令：装上之后「快捷指令」里 CastLink 那一栏就有，不用用户自己建。
/// 口令的英文在 `en.lproj/AppShortcuts.strings`（那个文件里只放口令）；短标题的英文和操作的名字一起在
/// `en.lproj/Localizable.strings`。
struct CastLinkShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartCastIntent(), phrases: ["用 \(.applicationName) 开始投屏"],
            shortTitle: "开始投屏", systemImageName: "airplayvideo")
    }
}

import Foundation

/// 设置页「快捷指令」那一行点进去的那一页：怎么在系统的「快捷指令」里建一条自动化，让手机连上车辆蓝牙时自己
/// 开始投屏。自动化只能由用户在「快捷指令」里手动建，App 代建不了，所以写成步骤。
///
/// 有两种方式，各用一个操作，那一页上各占一组（`ways`）：前台投屏（「开始投屏」，把 App 带到前台，手机锁着
/// 时要先解锁）和后台投屏（「在后台开始投屏」，不打开 App，手机锁着也运行）。两组的步骤只差选哪个操作，各自
/// 写全。
public struct ShortcutGuide: Equatable, Sendable {
    /// 一种方式：叫什么、一句它是什么、照先后的几步（界面上自己编号）。
    public struct Way: Equatable, Sendable, Identifiable {
        /// `foreground` / `background`。
        public let id: String
        public let title: String
        public let summary: String
        public let steps: [String]

        public init(id: String, title: String, summary: String, steps: [String]) {
            self.id = id
            self.title = title
            self.summary = summary
            self.steps = steps
        }
    }

    /// 设置页上那一行和那一页的标题。
    public let title: String
    public let intro: String
    /// 前台投屏、后台投屏，照这个先后。
    public let ways: [Way]
    public let footer: String

    public init(title: String, intro: String, ways: [Way], footer: String) {
        self.title = title
        self.intro = intro
        self.ways = ways
        self.footer = footer
    }
}

extension CastPresentation {
    /// 设置页「快捷指令」那一行点进去的那一页。
    public func shortcutGuide() -> ShortcutGuide {
        ShortcutGuide(
            title: copy.shortcutsTitle, intro: copy.shortcutGuideIntro,
            ways: [
                ShortcutGuide.Way(
                    id: "foreground", title: copy.shortcutGuideForegroundTitle,
                    summary: copy.shortcutGuideForegroundSummary,
                    steps: copy.shortcutGuideSteps(choosing: copy.shortcutCastTitle)),
                ShortcutGuide.Way(
                    id: "background", title: copy.shortcutGuideBackgroundTitle,
                    summary: copy.shortcutGuideBackgroundSummary,
                    steps: copy.shortcutGuideSteps(choosing: copy.shortcutBackgroundCastTitle)),
            ],
            footer: copy.shortcutGuideFooter)
    }
}

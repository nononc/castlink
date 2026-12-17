import CastLinkAppCore
import CastLinkPorts
import Foundation

/// 设置页「通话期间保持运行」那一组：一行下拉（三档里选一档）、一句页脚；选着「使用定位」而没有定位权限时多
/// 一句提醒和一个去处。
public struct CallKeepAliveSettingRow: Equatable, Sendable {
    /// 下拉里的一档。
    public struct Option: Equatable, Sendable, Identifiable {
        public let id: CastSettings.CallKeepAlive
        public let title: String

        public init(id: CastSettings.CallKeepAlive, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// 选着「使用定位」而这会儿不管用、用户自己治得了的时候，给他的那个去处。
    public enum Action: Equatable, Sendable {
        /// 去问定位权限（系统的弹窗）。
        case requestAccess(title: String)
        /// 去系统设置里这个 App 的那一页。
        case openSystemSettings(title: String)

        /// 按钮上的字。
        public var title: String {
            switch self {
            case .requestAccess(let title), .openSystemSettings(let title): return title
            }
        }
    }

    public let title: String
    /// 三档，照 `CastSettings.CallKeepAlive` 声明的先后。
    public let options: [Option]
    public let selected: CastSettings.CallKeepAlive
    /// 说的是选着的那一档。
    public let footer: String
    /// 选着「使用定位」而没有定位权限时的那一句（这一档这会儿不生效、去哪里改），画成提醒的颜色；别的时候为 nil。
    public let warning: String?
    /// 有 `warning` 时的去处：那一行下面多一个按钮。
    public let action: Action?

    public init(
        title: String, options: [Option], selected: CastSettings.CallKeepAlive, footer: String,
        warning: String?, action: Action?
    ) {
        self.title = title
        self.options = options
        self.selected = selected
        self.footer = footer
        self.warning = warning
        self.action = action
    }
}

extension CastPresentation {
    /// 设置页「通话期间保持运行」一组的呈现。选着的是设置里的值——它对下一次投屏生效（页脚里写着）。
    ///
    /// - Parameter access: 这个 App 的定位权限此刻是哪一种；不知道（还没听到头一次）为 nil，照平常画。选着
    ///   「使用定位」而没权限时这一档不生效：多一句提醒和去处——还没问过的去问，不许用的去系统设置。不说的话
    ///   用户选了、弹窗里点了「不允许」，以为管用。别的两档不提醒：用不着定位，权限是什么都不相干。
    public func callKeepAliveSetting(_ settings: CastSettings, access: LocationAccess?)
        -> CallKeepAliveSettingRow
    {
        let selected = settings.callKeepAlive
        var warning: String?
        var action: CallKeepAliveSettingRow.Action?
        if selected == .location, let access, let sentence = copy.locationAccessWarning(access) {
            warning = sentence
            action =
                access == .undetermined
                ? .requestAccess(title: copy.allowLocationAccess)
                : .openSystemSettings(title: copy.openSettings)
        }
        return CallKeepAliveSettingRow(
            title: copy.callKeepAlive,
            options: CastSettings.CallKeepAlive.allCases.map {
                .init(id: $0, title: copy.callKeepAliveOption($0))
            },
            selected: selected, footer: copy.callKeepAliveFooter(selected), warning: warning, action: action)
    }
}

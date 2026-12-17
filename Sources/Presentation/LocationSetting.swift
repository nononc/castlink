import CastLinkAppCore
import CastLinkPorts
import Foundation

/// 设置页「投屏期间使用定位」那一组：一个开关、一句页脚；开着而没有定位权限时多一句提醒和一个去处。
public struct LocationSettingRow: Equatable, Sendable {
    /// 开着而这会儿不管用、用户自己治得了的时候，给他的那个去处。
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
    public let isOn: Bool
    public let footer: String
    /// 开着而没有定位权限时的那一句（这一项这会儿不生效、去哪里改），画成提醒的颜色；别的时候为 nil。
    public let warning: String?
    /// 有 `warning` 时的去处：开关下面多一个按钮。
    public let action: Action?

    public init(title: String, isOn: Bool, footer: String, warning: String?, action: Action?) {
        self.title = title
        self.isOn = isOn
        self.footer = footer
        self.warning = warning
        self.action = action
    }
}

extension CastPresentation {
    /// 设置页「投屏期间使用定位」一组的呈现。开关画的是设置里的值——它对下一次投屏生效（页脚里写着）。
    ///
    /// - Parameter access: 这个 App 的定位权限此刻是哪一种；不知道（还没听到头一次）为 nil，照平常画。开着而
    ///   没权限时这一项不生效：多一句提醒和去处——还没问过的去问，不许用的去系统设置。不说的话用户开了、
    ///   弹窗里点了「不允许」，以为管用。关着的不提醒：权限是什么都不相干。
    public func locationSetting(_ settings: CastSettings, access: LocationAccess?) -> LocationSettingRow {
        let isOn = settings.locationWhileCasting
        var warning: String?
        var action: LocationSettingRow.Action?
        if isOn, let access, let sentence = copy.locationAccessWarning(access) {
            warning = sentence
            action =
                access == .undetermined
                ? .requestAccess(title: copy.allowLocationAccess)
                : .openSystemSettings(title: copy.openSettings)
        }
        return LocationSettingRow(
            title: copy.locationWhileCasting, isOn: isOn, footer: copy.locationWhileCastingFooter,
            warning: warning, action: action)
    }
}

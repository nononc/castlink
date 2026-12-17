import CastLinkAppCore
import CastLinkCore
import Foundation

/// 设置页「恢复后重新连接」那一组：一个开关、一句页脚。
public struct ReconnectSettingRow: Equatable, Sendable {
    public let title: String
    /// 开关照存着的值画；置灰的那一种也是（存着的值不改）。
    public let isOn: Bool
    /// 平常是那一句说明；置灰时是一句「为什么这会儿拨不了」。
    public let footer: String
    /// 这会儿拨不拨得了。「投屏时传输声音」关着时拨不了：声音不经投屏走，没有「恢复后声音断续」这回事。
    public let isEnabled: Bool

    public init(title: String, isOn: Bool, footer: String, isEnabled: Bool) {
        self.title = title
        self.isOn = isOn
        self.footer = footer
        self.isEnabled = isEnabled
    }
}

extension CastPresentation {
    /// 设置页「恢复后重新连接」一组的呈现。开关画的是设置里的值——它对下一次投屏生效（页脚里写着）。
    ///
    /// 只有车载界面这一种内容源会照它办（`CarPlaySameDeviceConfig.recallsPhoneAfterFreeze`）：组合根没注册这种
    /// 源的（裁掉了同机源的包、演示）为 nil，这一组不出现。
    public func reconnectSetting(_ snapshot: CastSnapshot) -> ReconnectSettingRow? {
        guard snapshot.sources.contains(SourceID("carplay.same-device")) else { return nil }
        let settings = snapshot.settings
        let enabled = settings.sendsAudio
        return ReconnectSettingRow(
            title: copy.reconnectAfterResume, isOn: settings.reconnectsAfterResume,
            footer: enabled ? copy.reconnectAfterResumeFooter : copy.needsSendsAudio, isEnabled: enabled)
    }
}

import CastLinkAppCore
import CastLinkCore
import Foundation

/// 设置页「通话和 Siri 使用车机」那一组：一个开关、一句页脚。
public struct VoiceSettingRow: Equatable, Sendable {
    public let title: String
    /// 开关照存着的值画；置灰的那一种也是（存着的值不改）。
    public let isOn: Bool
    /// 平常是那一句说明；置灰时是一句「为什么这会儿拨不了」。
    public let footer: String
    /// 这会儿拨不拨得了。「投屏时传输声音」关着时拨不了：声音不经投屏走，通话和 Siri 也就不经车机。
    public let isEnabled: Bool

    public init(title: String, isOn: Bool, footer: String, isEnabled: Bool) {
        self.title = title
        self.isOn = isOn
        self.footer = footer
        self.isEnabled = isEnabled
    }
}

extension CastPresentation {
    /// 设置页「通话和 Siri 使用车机」一组的呈现。开关画的是设置里的值——它对下一次投屏生效（页脚里写着）。
    ///
    /// 只有车载界面这一种内容源会照它办（`SourceRequest.carriesVoice`）：组合根没注册这种源的（裁掉了同机源
    /// 的包、演示）为 nil，这一组不出现。
    public func voiceSetting(_ snapshot: CastSnapshot) -> VoiceSettingRow? {
        guard snapshot.sources.contains(SourceID("carplay.same-device")) else { return nil }
        let settings = snapshot.settings
        let enabled = settings.sendsAudio
        return VoiceSettingRow(
            title: copy.voiceThroughCar, isOn: settings.voiceThroughCar,
            footer: enabled ? copy.voiceThroughCarFooter : copy.needsSendsAudio, isEnabled: enabled)
    }
}

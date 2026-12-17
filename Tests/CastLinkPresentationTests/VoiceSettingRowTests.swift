import CastLinkCore
import CastLinkPresentation
import XCTest

@testable import CastLinkAppCore

/// 设置页「通话和 Siri 使用车机」那一组画成什么样（`CastPresentation.voiceSetting`），和它在 App 里的接法。
final class VoiceSettingRowTests: XCTestCase {
    private let zh = CastPresentation(copy: .chineseSimplified)
    private let en = CastPresentation(copy: .english)
    private let inCar = SourceID("carplay.same-device")
    private let footer =
        "开启后通话和 Siri 的声音经车机播放，并使用车机麦克风，车机未声明支持麦克风时仍会尝试；"
        + "手机同时连接车机蓝牙电话时，通话可能无声，需关闭车机的蓝牙电话功能或在通话界面改用蓝牙。更改将于下次投屏时生效。"

    private func snapshot(_ settings: CastSettings, sources: [SourceID]? = nil) -> CastSnapshot {
        let sources = sources ?? [inCar]
        return CastSnapshot(
            receivers: ReceiverList(), session: nil, lastEnding: nil, settings: settings,
            lastReceiver: nil, sources: sources, selectedSource: sources.first,
            receiverProtocols: [SinkID("easyconn.reverse")],
            selectedReceiverProtocol: SinkID("easyconn.reverse"), localAddresses: [])
    }

    /// 默认开。页脚说清开了做什么（通话和 Siri 的声音经车机播放、用车机的麦克风，车机说没有麦克风也照试）、
    /// 几时用不上（手机还连着车机的蓝牙电话）、几时算数（下次投屏）。
    func testTheRowIsOnByDefaultAndSaysWhatItDoesWhenItDoesNotApplyAndWhenItCounts() {
        XCTAssertEqual(
            zh.voiceSetting(snapshot(CastSettings())),
            VoiceSettingRow(title: "通话和 Siri 使用车机", isOn: true, footer: footer, isEnabled: true))
        XCTAssertEqual(
            zh.voiceSetting(snapshot(CastSettings(voiceThroughCar: false))),
            VoiceSettingRow(title: "通话和 Siri 使用车机", isOn: false, footer: footer, isEnabled: true))
        XCTAssertEqual(
            en.voiceSetting(snapshot(CastSettings())),
            VoiceSettingRow(
                title: "Use Car for Calls and Siri", isOn: true,
                footer: "When on, calls and Siri play through the car and use the car’s microphone, which is "
                    + "tried even if the car doesn’t report one; if the phone is also connected to the car’s "
                    + "Bluetooth for calls, a call may have no sound until you turn off Bluetooth calling on the "
                    + "car or switch the call to Bluetooth on the phone. Changes take effect on the next cast.",
                isEnabled: true))
    }

    /// 「投屏时传输声音」关着：声音不经投屏走，通话和 Siri 也就不经车机。开关照存着的值画、拨不动，页脚换成
    /// 原因（和「恢复后重新连接」置灰时是同一句）。
    func testTheRowIsGreyedWithTheReasonWhileAudioIsLeftToThePhone() {
        for stored in [true, false] {
            XCTAssertEqual(
                zh.voiceSetting(snapshot(CastSettings(sendsAudio: false, voiceThroughCar: stored))),
                VoiceSettingRow(
                    title: "通话和 Siri 使用车机", isOn: stored, footer: "需先开启「投屏时传输声音」。",
                    isEnabled: false))
        }
        XCTAssertEqual(
            en.voiceSetting(snapshot(CastSettings(sendsAudio: false)))?.footer,
            "Turn on Send Audio to Car first.")
        XCTAssertEqual(
            zh.voiceSetting(snapshot(CastSettings(sendsAudio: false)))?.footer,
            zh.reconnectSetting(snapshot(CastSettings(sendsAudio: false)))?.footer)
    }

    /// 只有车载界面这一种内容源会照它办。组合根没注册这种源的（裁掉了同机源的包、演示）：这一组不出现。
    func testWithoutTheInCarInterfaceSourceTheRowIsNotShown() {
        XCTAssertNil(zh.voiceSetting(snapshot(CastSettings(), sources: [])))
        XCTAssertNil(zh.voiceSetting(snapshot(CastSettings(), sources: [SourceID("test.picture")])))
        XCTAssertNotNil(
            zh.voiceSetting(snapshot(CastSettings(), sources: [SourceID("test.picture"), inCar])))
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// 设置页（只在苹果平台上编）照展示层给的那一行画，拨的是视图模型的 `setVoiceThroughCar`；置灰的拨不动。
    /// 苹果端入口（Linux 不编 `App/`）：造车载界面的源时照控制器带来的那一句配——带了就把通话连同 Siri 的下行
    /// 转给接收端、上行用接收端的麦克风；车机说没有麦克风的，亿连那一头照样请它录。开没开是控制器在开投那
    /// 一刻定的，入口不自己去读设置。
    func testTheSettingsPageTheSourceAndTheReceiverAreWiredToIt() throws {
        let page = try read("Sources/AppUI/Views/SettingsView.swift")
        for wired in [
            "if let voice = model.presentation.voiceSetting(model.snapshot) {",
            "set: { model.setVoiceThroughCar($0) })",
            ".disabled(!voice.isEnabled)",
        ] {
            XCTAssertTrue(page.contains(wired), "SettingsView.swift 里没有 \(wired)")
        }
        let model = try read("Sources/AppUI/CastViewModel.swift")
        XCTAssertTrue(
            model.contains(
                """
                    public func setVoiceThroughCar(_ on: Bool) {
                        changeSettings { $0.voiceThroughCar = on }
                    }
                """))
        let registration = try read("App/CastLinkApp/ExperimentalCarPlayRegistration.swift")
        XCTAssertTrue(
            registration.contains(
                """
                            if request.carriesVoice {
                                debugConfig.forwardsVoiceAudio = true
                                debugConfig.enablesMicrophoneUplink = true
                            }
                """), "同机源注册须照 request.carriesVoice 打开通话与 Siri 的上下行")
        XCTAssertFalse(registration.contains("enablesSiriMicrophoneUplink"), "只管 Siri 的那一对不再有人开")
        XCTAssertFalse(registration.contains("forwardsSiriAudio"))
        let liveEnvironment = try read("App/CastLinkApp/LiveEnvironment.swift")
        XCTAssertTrue(
            liveEnvironment.contains("asksForMicrophoneEvenIfTheCarSaysNone: true),"),
            "亿连接收端在车机说没有麦克风时照样请它录")
    }
}

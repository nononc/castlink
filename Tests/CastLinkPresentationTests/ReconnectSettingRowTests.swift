import CastLinkCore
import CastLinkPresentation
import XCTest

@testable import CastLinkAppCore

/// 设置页「恢复后重新连接」那一组画成什么样（`CastPresentation.reconnectSetting`），和它在 App 里的接法。
final class ReconnectSettingRowTests: XCTestCase {
    private let zh = CastPresentation(copy: .chineseSimplified)
    private let en = CastPresentation(copy: .english)
    private let inCar = SourceID("carplay.same-device")
    private let footer =
        "通话较长时，系统可能暂停在后台运行的 CastLink，恢复运行后投屏声音会断续一段时间；开启后在恢复运行时重新连接车载界面，"
        + "以消除声音断续，画面将中断数秒。更改将于下次投屏时生效。"

    private func snapshot(_ settings: CastSettings, sources: [SourceID]? = nil) -> CastSnapshot {
        let sources = sources ?? [inCar]
        return CastSnapshot(
            receivers: ReceiverList(), session: nil, lastEnding: nil, settings: settings,
            lastReceiver: nil, sources: sources, selectedSource: sources.first,
            receiverProtocols: [SinkID("easyconn.reverse")],
            selectedReceiverProtocol: SinkID("easyconn.reverse"), localAddresses: [])
    }

    /// 默认开。页脚说清为什么要它（被暂停、恢复之后声音断续）、开了做什么（恢复时重新连接车载界面）、代价
    /// （画面断几秒）、几时算数（下次投屏）。
    func testTheRowSaysWhatItDoesWhatItCostsAndWhenItCounts() throws {
        XCTAssertEqual(
            zh.reconnectSetting(snapshot(CastSettings())),
            ReconnectSettingRow(title: "恢复后重新连接", isOn: true, footer: footer, isEnabled: true))
        XCTAssertEqual(
            zh.reconnectSetting(snapshot(CastSettings(reconnectsAfterResume: false))),
            ReconnectSettingRow(title: "恢复后重新连接", isOn: false, footer: footer, isEnabled: true))
        let english = try XCTUnwrap(en.reconnectSetting(snapshot(CastSettings())))
        XCTAssertEqual(english.title, "Reconnect After Resuming")
        XCTAssertEqual(
            english.footer,
            "During a long call the system may pause CastLink in the background, and cast audio stutters for a "
                + "while after it resumes; when on, CastLink reconnects the in-car interface as it resumes to "
                + "clear the stutter, and the picture stops for a few seconds. Changes take effect on the next "
                + "cast.")
    }

    /// 「投屏时传输声音」关着：声音不经投屏走，没有「恢复后声音断续」这回事，这一项用不上——置灰，开关照存着的
    /// 值画，页脚换成原因。再打开声音，它回到原来的样子、存着的值没动过。
    func testWithCastAudioOffTheSwitchIsGreyedAndSaysWhy() {
        for stored in [true, false] {
            let row = zh.reconnectSetting(
                snapshot(CastSettings(sendsAudio: false, reconnectsAfterResume: stored)))
            XCTAssertEqual(
                row,
                ReconnectSettingRow(
                    title: "恢复后重新连接", isOn: stored, footer: "需先开启「投屏时传输声音」。", isEnabled: false))
        }
        XCTAssertEqual(
            en.reconnectSetting(snapshot(CastSettings(sendsAudio: false)))?.footer,
            "Turn on Send Audio to Car first.")
        // 置灰用的那一句和实验功能里靠投屏声音的那一项是同一句。
        XCTAssertEqual(
            zh.reconnectSetting(snapshot(CastSettings(sendsAudio: false)))?.footer,
            CastCopy.chineseSimplified.experimentDisabledNote(Experiments.carBluetoothAddress))
    }

    /// 只有车载界面这一种内容源会照它办。组合根没注册这种源的（裁掉了同机源的包、演示）：这一组不出现。
    func testWithoutTheInCarInterfaceSourceTheRowIsNotShown() {
        XCTAssertNil(zh.reconnectSetting(snapshot(CastSettings(), sources: [SourceID("test.screen")])))
        XCTAssertNil(zh.reconnectSetting(snapshot(CastSettings(), sources: [])))
        XCTAssertNotNil(
            zh.reconnectSetting(snapshot(CastSettings(), sources: [SourceID("test.screen"), inCar])))
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// 设置页（只在苹果平台上编）照展示层给的那一行画，拨的是视图模型的 `setReconnectsAfterResume`；置灰的拨不动。
    /// 苹果端入口（Linux 不编 `App/`）：造车载界面的源时照控制器带来的那一句配——带了就把「被冻过多久才重建」
    /// 配成源自己定的那个数，没带的不配（`CarPlaySameDeviceConfig.recallsPhoneAfterFreeze` 留着 nil）。
    func testTheSettingsPageAndTheSourceAreWiredToIt() throws {
        let page = try read("Sources/AppUI/Views/SettingsView.swift")
        for wired in [
            "if let row = model.presentation.reconnectSetting(model.snapshot) {",
            "set: { model.setReconnectsAfterResume($0) })",
            ".disabled(!row.isEnabled)",
        ] {
            XCTAssertTrue(page.contains(wired), "SettingsView.swift 里没有 \(wired)")
        }
        let model = try read("Sources/AppUI/CastViewModel.swift")
        XCTAssertTrue(
            model.contains(
                """
                    public func setReconnectsAfterResume(_ on: Bool) {
                        changeSettings { $0.reconnectsAfterResume = on }
                    }
                """))
        let registration = try read("App/CastLinkApp/ExperimentalCarPlayRegistration.swift")
        XCTAssertTrue(
            registration.contains(
                """
                            if request.reconnectsAfterResume {
                                debugConfig.recallsPhoneAfterFreeze = CarPlaySameDeviceConfig.freezeWorthRecalling
                            }
                """), "同机源注册须照 request.reconnectsAfterResume 打开醒来重建")
        // 开没开都看着进程有没有被冻过（手机自己走了、醒来请不回来的同样要重新开始）：不在那个 if 里面。
        XCTAssertTrue(
            registration.contains(
                """
                            }
                            // 那一项开没开，都看着进程有没有被冻过：手机在暂停期间自己把这一通收了、醒来请不回来的，同样早点
                            // 收场、由控制器重新开始（没开的只是不由我们挂断手机）。
                            debugConfig.watchesForFreeze = CarPlaySameDeviceConfig.freezeWorthRecalling
                """), "同机源注册须每一遍都看着进程有没有被冻过")
    }
}

import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

@testable import CastLinkAppCore

/// 设置里「实验功能」那一组画哪几行、每一行上的字。
final class ExperimentRowsTests: XCTestCase {
    private let languages: [CastCopy] = [.chineseSimplified, .english]

    /// 正在试的每一项，两种语言里都有标题和一句说明、而且真的不一样；「几选一」的每一档都有叫法。
    /// 表里加了一行、字没写的，红在这里——不然界面上那一行只剩一个英文标识。
    func testEveryLiveExperimentHasItsWordsInBothLanguages() {
        for experiment in Experiments.all {
            let id = experiment.id
            let titles = languages.map { $0.experimentTitle(id) }
            let notes = languages.map { $0.experimentNote(id) }
            XCTAssertFalse(titles.contains(nil), "\(id) 没有标题")
            XCTAssertFalse(notes.contains(nil), "\(id) 没有说明")
            XCTAssertNotEqual(titles[0], titles[1], "\(id) 的标题两种语言一样")
            XCTAssertNotEqual(notes[0], notes[1], "\(id) 的说明两种语言一样")
            for text in (titles + notes).compactMap({ $0 }) {
                XCTAssertFalse(text.isEmpty, id)
                XCTAssertNotEqual(text, id, "\(id) 的字就是标识本身")
            }
            if case .choice(let options) = experiment.kind {
                for option in options {
                    let labels = languages.map { $0.experimentOption(id, option) }
                    XCTAssertFalse(labels.contains(nil), "\(id) 的「\(option)」那一档没有叫法")
                    XCTAssertNotEqual(labels[0], labels[1], "\(id) 的「\(option)」两种语言一样")
                }
            }
        }
    }

    /// 两种生效时机各有一句，两种语言都有、互不相同。
    func testEachEffectHasItsOwnSentence() {
        let effects: [Experiment.Effect] = [.nextCast, .nextLaunch]
        for copy in languages {
            let sentences = effects.map(copy.experimentEffect)
            XCTAssertEqual(Set(sentences).count, effects.count, "\(sentences)")
        }
        XCTAssertEqual(CastCopy.chineseSimplified.experimentEffect(.nextCast), "下次投屏时生效。")
        XCTAssertEqual(CastCopy.chineseSimplified.experimentEffect(.nextLaunch), "重新打开 CastLink 后生效。")
        XCTAssertEqual(CastCopy.english.experimentEffect(.nextCast), "Takes effect at the next cast.")
        XCTAssertEqual(
            CastCopy.english.experimentEffect(.nextLaunch), "Takes effect after CastLink is reopened.")
    }

    /// 正在试的那几项画出来的样子：照表里的先后一项一行；说明后面接着生效那一句（中文直接接，英文空一格）。
    func testTheLiveRowsCarryTheNoteFollowedByWhenItTakesEffect() throws {
        for (copy, gap) in [(CastCopy.chineseSimplified, 0), (CastCopy.english, 1)] {
            let rows = CastPresentation(copy: copy).experimentRows(ExperimentChoices())
            XCTAssertEqual(rows.map(\.id), Experiments.all.map(\.id))
            for (row, experiment) in zip(rows, Experiments.all) {
                let note = try XCTUnwrap(copy.experimentNote(experiment.id))
                let effect = copy.experimentEffect(experiment.effect)
                XCTAssertEqual(row.title, copy.experimentTitle(experiment.id))
                XCTAssertTrue(row.note.hasPrefix(note), row.note)
                XCTAssertTrue(row.note.hasSuffix(effect), row.note)
                XCTAssertEqual(row.note.count, note.count + effect.count + gap, row.note)
            }
        }
        let chinese = CastPresentation(copy: .chineseSimplified)
        var choices = ExperimentChoices()
        XCTAssertEqual(
            chinese.experimentRows(choices).first { $0.id == Experiments.cornerMasks }?.control,
            .toggle(isOn: false))
        choices.set(Experiments.cornerMasks, on: true)
        XCTAssertEqual(
            chinese.experimentRows(choices).first { $0.id == Experiments.cornerMasks }?.control,
            .toggle(isOn: true))
    }

    /// 拿一张自己摆的表看每一种的画法：开关跟着拨的走；几选一带着各档和当前那一档；字还没写的那一项拿标识顶着、
    /// 说明只剩生效那一句（界面不空着）。一项都没开也是这几行。
    func testATableOfBothKindsIsDrawnInOrderAndMissingWordsFallBackToTheIdentifier() {
        let table = [
            Experiment("alpha", effect: .nextLaunch),
            Experiment("report", choices: ["current", "other"], effect: .nextCast),
            Experiment(Experiments.cornerMasks, effect: .nextLaunch),
        ]
        let presentation = CastPresentation(copy: .chineseSimplified)
        var choices = ExperimentChoices()
        let untouched = presentation.experimentRows(choices, in: table)
        XCTAssertEqual(untouched.map(\.id), ["alpha", "report", Experiments.cornerMasks])
        XCTAssertEqual(untouched[0].title, "alpha", "字还没写：拿标识顶着")
        XCTAssertEqual(untouched[0].note, "重新打开 CastLink 后生效。")
        XCTAssertEqual(untouched[0].control, .toggle(isOn: false))
        XCTAssertEqual(
            untouched[1].control,
            .choice(
                options: [.init(id: "current", label: "current"), .init(id: "other", label: "other")],
                selected: "current"))
        XCTAssertEqual(untouched[1].note, "下次投屏时生效。")
        XCTAssertEqual(untouched[2].title, "屏幕圆角遮罩")
        XCTAssertTrue(untouched[2].note.hasSuffix("重新打开 CastLink 后生效。"), "生效那一句照这张表里写的，不照字")

        choices.set("alpha", on: true, in: table)
        choices.choose("report", "other", in: table)
        let chosen = presentation.experimentRows(choices, in: table)
        XCTAssertEqual(chosen[0].control, .toggle(isOn: true))
        XCTAssertEqual(
            chosen[1].control,
            .choice(
                options: [.init(id: "current", label: "current"), .init(id: "other", label: "other")],
                selected: "other"))
        XCTAssertEqual(chosen[2].control, .toggle(isOn: false))
        XCTAssertEqual(presentation.experimentRows(choices, in: []), [])
    }

    /// 设置页上只有一行「实验功能」，各项在点进去的那一页里。行尾写那一页里开着几个开关——默认开着的也算，
    /// 手动关掉的不算；几选一选了别的档的也算一项；一个都没有时不写。表是空的就没有这一行。
    func testTheSettingsPageShowsOneRowSayingHowManyAreOn() {
        let table = [
            Experiment("alpha", effect: .nextLaunch),
            Experiment("report", choices: ["current", "other"], effect: .nextCast),
            Experiment("beta", effect: .nextCast),
        ]
        let chinese = CastPresentation(copy: .chineseSimplified)
        let english = CastPresentation(copy: .english)
        var choices = ExperimentChoices()
        XCTAssertEqual(
            chinese.experimentsEntry(choices, in: table), ExperimentsEntry(title: "实验功能", value: nil))
        XCTAssertEqual(english.experimentsEntry(choices, in: table)?.title, "Experimental Features")

        choices.set("alpha", on: true, in: table)
        XCTAssertEqual(chinese.experimentsEntry(choices, in: table)?.value, "已开启 1 项")
        choices.choose("report", "other", in: table)
        XCTAssertEqual(chinese.experimentsEntry(choices, in: table)?.value, "已开启 2 项", "几选一选了别的档也算一项")
        XCTAssertEqual(english.experimentsEntry(choices, in: table)?.value, "2 On")
        choices.choose("report", "current", in: table)
        choices.set("alpha", on: false, in: table)
        XCTAssertNil(chinese.experimentsEntry(choices, in: table)?.value, "都拨回默认：不写")

        XCTAssertNil(chinese.experimentsEntry(choices, in: []), "没有在试的功能：那一行不出现")
        XCTAssertNotNil(chinese.experimentsEntry(ExperimentChoices()), "正在试的那张表不空：有这一行")
        // 那一页里开着几个开关，行尾就写几：默认开着的那一项也算。只数「额外打开的」的话，那一页看着 4 个开关
        // 开着、行尾写「已开启 3 项」，对不上。
        XCTAssertEqual(
            chinese.experimentsEntry(ExperimentChoices())?.value, "已开启 1 项", "什么都没拨过：默认开着的那一项算一项")
        var threeMore = ExperimentChoices()
        for id in [Experiments.quietWhenSilent, Experiments.cornerMasks, Experiments.audioFeedbackV2] {
            threeMore.set(id, on: true)
        }
        XCTAssertEqual(chinese.experimentsEntry(threeMore)?.value, "已开启 4 项", "拨开的三项 + 默认开着的一项")
        XCTAssertEqual(english.experimentsEntry(threeMore)?.value, "4 On")

        // 默认开着的那一项手动关掉：不算。别的都关着时不写，不能说「已开启 1 项」。
        var turnedOffIgnoreActivation = ExperimentChoices()
        turnedOffIgnoreActivation.set(Experiments.ignoreActivation, on: false)
        XCTAssertNil(
            chinese.experimentsEntry(turnedOffIgnoreActivation)?.value,
            "仅将默认开的 ignoreActivation 拨关且其余全关时，行尾必须为 nil")
        turnedOffIgnoreActivation.set(Experiments.cornerMasks, on: true)
        XCTAssertEqual(
            chinese.experimentsEntry(turnedOffIgnoreActivation)?.value, "已开启 1 项",
            "只开着 cornerMasks 时计为 1 项")
    }

    /// 行尾的数和点进去那一页画出来的对得上：现在在试的那几项开关，每一种拨法下，那一页画着开的有几个，行尾就写
    /// 几（一个都没有时不写）。置灰的那一行照它开关画的样子算——「投屏时传输声音」关着时，存着开的那一项画着开、
    /// 置灰，照样算一项。
    func testTheCountOnTheSettingsRowMatchesTheSwitchesDrawnOn() {
        let chinese = CastPresentation(copy: .chineseSimplified)
        let toggles = Experiments.all.filter { $0.kind == .toggle }.map(\.id)
        // 几选一的有「车机热点信道」「通话期间的处理」两项：各自选了别的档也各算一项（那一页上它行尾写的不是
        // 默认那一档）。
        XCTAssertEqual(
            Experiments.all.filter { $0.kind != .toggle }.map(\.id),
            [Experiments.wifiChannel, Experiments.callFreeze],
            "前提：现在在试的除了开关只有这两项几选一")
        for mask in 0..<(1 << toggles.count) {
            for channel in ["ch36", "ch161"] {
                for remedy in ["off", "rebuild", "location"] {
                    var choices = ExperimentChoices()
                    for (index, id) in toggles.enumerated() {
                        choices.set(id, on: mask & (1 << index) != 0)
                    }
                    choices.choose(Experiments.wifiChannel, channel)
                    choices.choose(Experiments.callFreeze, remedy)
                    for sendsAudio in [true, false] {
                        let rows = chinese.experimentRows(
                            CastSettings(sendsAudio: sendsAudio, experiments: choices))
                        let picked = rows.filter {
                            guard case .choice(let options, let selected) = $0.control else { return false }
                            return selected != options.first?.id
                        }.count
                        let drawnOn = rows.filter { $0.control == .toggle(isOn: true) }.count + picked
                        XCTAssertEqual(picked, (channel == "ch36" ? 0 : 1) + (remedy == "off" ? 0 : 1))
                        XCTAssertEqual(
                            chinese.experimentsEntry(choices)?.value,
                            drawnOn == 0 ? nil : "已开启 \(drawnOn) 项",
                            "拨法 \(mask)，信道 \(channel)，通话 \(remedy)，传输声音 \(sendsAudio)")
                    }
                }
            }
        }
        var greyed = ExperimentChoices()
        greyed.set(Experiments.ignoreActivation, on: false)
        greyed.set(Experiments.siriCarMic, on: true)
        let row = chinese.experimentRows(CastSettings(sendsAudio: false, experiments: greyed)).first {
            $0.id == Experiments.siriCarMic
        }
        XCTAssertEqual(row?.isEnabled, false, "前提：那一行置灰")
        XCTAssertEqual(row?.control, .toggle(isOn: true), "前提：置灰的那一行画着开")
        XCTAssertEqual(chinese.experimentsEntry(greyed)?.value, "已开启 1 项")
    }

    /// 设置页「声音」那一组只有「投屏时传输声音」一个开关：画的是设置里的
    /// 值，页脚说清「关」是什么（投屏不传声音、手机的声音照它自己的去向走、开投时请车机切到蓝牙音乐）和几时算数
    /// （下次投屏）。不再提实验功能——那一项撤下了；方向盘的切歌键只说「以便使用」，实车上没验过的不写成已经管用。
    func testTheSoundSwitchIsTheOnlyOneAndItsFooterSaysWhatOffMeansAndWhenItCounts() {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        func idle(_ settings: CastSettings) -> CastSnapshot {
            CastSnapshot(
                receivers: ReceiverList(), session: nil, lastEnding: nil, settings: settings,
                lastReceiver: nil, sources: [SourceID("carplay.same-device")],
                selectedSource: SourceID("carplay.same-device"),
                receiverProtocols: [SinkID("easyconn.reverse")],
                selectedReceiverProtocol: SinkID("easyconn.reverse"), localAddresses: [])
        }
        let footer =
            "关闭后投屏不传输声音，手机的声音（包括 Siri 与通话）仍由手机自行播放，已连接车机蓝牙时经车机蓝牙播放；"
            + "开始投屏时会请车机切换到蓝牙音乐，以便使用方向盘的切歌按键。更改将于下次投屏时生效。"
        for sendsAudio in [true, false] {
            let row = zh.audioSetting(idle(CastSettings(sendsAudio: sendsAudio)))
            XCTAssertEqual(
                row,
                AudioSettingRow(header: "声音", title: "投屏时传输声音", isOn: sendsAudio, footer: footer))
        }
        XCTAssertFalse(footer.contains("实验功能"))
        XCTAssertFalse(footer.contains("立即生效"), "原来「关立即生效」那条路没有了")
        let english = en.audioSetting(idle(CastSettings())).footer
        XCTAssertEqual(
            english,
            "When off, casting sends no audio. The phone keeps playing its own sound, including Siri and calls, "
                + "over the car’s Bluetooth when connected. When casting starts, the car is asked to switch to "
                + "Bluetooth audio so the steering wheel’s track buttons can be used. Changes take effect on the "
                + "next cast.")
        XCTAssertNil(CastCopy.chineseSimplified.experimentTitle("audioViaCarBluetooth"), "那一项的字也撤了")
        XCTAssertNil(CastCopy.chineseSimplified.experimentNote("audioViaCarBluetooth"))
        XCTAssertFalse(
            zh.experimentRows(ExperimentChoices()).contains { $0.id == "audioViaCarBluetooth" },
            "实验功能那一页里没有它了")
    }

    /// 「Siri 使用手机麦克风」已撤掉：即便旧存档里存着 `"usePhoneMicForVoice": "on"`，读入不崩、
    /// 实验功能列表里不再出现该项，也不影响其余正常项。
    func testRetiredPhoneMicrophoneForSiriDoesNotAppearEvenWhenSavedInLegacySettings() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let legacyJSON = Data(#"{"usePhoneMicForVoice":"on","cornerMasks":"on"}"#.utf8)
        let choices = try JSONDecoder().decode(ExperimentChoices.self, from: legacyJSON)
        let settings = CastSettings(sendsAudio: false, experiments: choices)
        let rows = zh.experimentRows(settings)
        XCTAssertFalse(rows.contains { $0.id == "usePhoneMicForVoice" }, "已撤掉的项不再出现在实验功能列表里")
        XCTAssertEqual(rows.count, Experiments.all.count)
        XCTAssertTrue(
            rows.filter { $0.id != Experiments.siriCarMic }.allSatisfy(\.isEnabled),
            "其余实验项不随「投屏时传输声音」置灰")
        XCTAssertNil(CastCopy.chineseSimplified.experimentTitle("usePhoneMicForVoice"))
        XCTAssertNil(CastCopy.chineseSimplified.experimentNote("usePhoneMicForVoice"))
    }

    /// 「Siri 使用车机麦克风」默认关；当「投屏时传输声音」关着时该项不生效并置灰，说明换成原因。
    func testSiriCarMicExperimentRowDisablesWhenSendAudioIsOff() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)

        let audioOnRows = zh.experimentRows(CastSettings(sendsAudio: true))
        let onRow = try XCTUnwrap(audioOnRows.first { $0.id == Experiments.siriCarMic })
        XCTAssertEqual(onRow.title, "Siri 使用车机麦克风")
        XCTAssertEqual(onRow.control, .toggle(isOn: false), "默认关")
        XCTAssertTrue(onRow.isEnabled)
        XCTAssertTrue(onRow.note.contains("自动停止"))
        XCTAssertTrue(onRow.note.hasSuffix("下次投屏时生效。"))

        var turnedOn = CastSettings(sendsAudio: false)
        turnedOn.experiments.set(Experiments.siriCarMic, on: true)
        let audioOffRows = zh.experimentRows(turnedOn)
        let offRow = try XCTUnwrap(audioOffRows.first { $0.id == Experiments.siriCarMic })
        XCTAssertFalse(offRow.isEnabled, "「投屏时传输声音」关闭时置灰")
        XCTAssertEqual(offRow.control, .toggle(isOn: true), "置灰仍照存着的值画")
        XCTAssertEqual(offRow.note, "需先开启「投屏时传输声音」。")

        let enOffRow = try XCTUnwrap(
            en.experimentRows(turnedOn).first { $0.id == Experiments.siriCarMic })
        XCTAssertEqual(enOffRow.title, "Use Car Microphone for Siri")
        XCTAssertFalse(enOffRow.isEnabled)
        XCTAssertEqual(enOffRow.note, "Turn on Send Audio to Car first.")
    }

    /// 苹果端入口接线（Linux 不编 `App/`，拿源码文字钉死）：
    /// 实验开关 `siriCarMic` 必须同时接到同机源的 Siri 上下行以及亿连接收端的「车机报无麦也照请」闭包。
    func testAppCompositionRootWiresSiriCarMicExperimentIntoCarPlayAndEasyConn() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let registration = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/ExperimentalCarPlayRegistration.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            registration.contains(
                """
                                if experiments.isOn(Experiments.siriCarMic) {
                                    debugConfig.enablesSiriMicrophoneUplink = true
                                    debugConfig.forwardsSiriAudio = true
                                }
                """),
            "同机源注册须按 siriCarMic 打开 Siri 上下行")
        let liveEnv = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/LiveEnvironment.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            liveEnv.contains(
                "asksForMicrophoneEvenIfTheCarSaysNone: experiments.isOn(Experiments.siriCarMic)"),
            "亿连接收端须按 siriCarMic 每次开投现读决定是否硬请")
    }

    /// 「车机热点信道」那一行：几选一，各档叫「信道 N」，头一档带「（默认）」；说明说的是请手机连车机热点时
    /// 告知的信道、拿来验什么，后面接生效那一句。
    func testTheCarHotspotChannelRowListsItsChannelsWithTheDefaultMarked() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        var choices = ExperimentChoices()
        let row = try XCTUnwrap(zh.experimentRows(choices).first { $0.id == Experiments.wifiChannel })
        XCTAssertEqual(row.title, "车机热点信道")
        XCTAssertEqual(
            row.note,
            "请手机连接车机热点时告知的信道。用于验证与车机热点实际所用信道一致时，能否缩短连接用时。下次投屏时生效。")
        XCTAssertTrue(row.isEnabled)
        XCTAssertEqual(
            row.control,
            .choice(
                options: [
                    .init(id: "ch36", label: "信道 36（默认）"), .init(id: "ch149", label: "信道 149"),
                    .init(id: "ch153", label: "信道 153"), .init(id: "ch157", label: "信道 157"),
                    .init(id: "ch161", label: "信道 161"),
                ], selected: "ch36"))
        XCTAssertEqual(
            Experiments.all.map(\.id).suffix(2), [Experiments.wifiChannel, Experiments.callFreeze],
            "排在「通话期间的处理」前面")

        choices.choose(Experiments.wifiChannel, "ch161")
        let english = try XCTUnwrap(en.experimentRows(choices).first { $0.id == Experiments.wifiChannel })
        XCTAssertEqual(english.title, "Car Hotspot Channel")
        XCTAssertEqual(
            english.note,
            "The channel given to the phone when it is asked to join the car’s hotspot. Used to verify whether "
                + "the phone joins sooner when it matches the channel the hotspot actually uses. "
                + "Takes effect at the next cast.")
        guard case .choice(let options, let selected) = english.control else { return XCTFail("不是几选一") }
        XCTAssertEqual(selected, "ch161")
        XCTAssertEqual(
            options.map(\.label),
            ["Channel 36 (Default)", "Channel 149", "Channel 153", "Channel 157", "Channel 161"])
        XCTAssertNil(CastCopy.chineseSimplified.experimentOption(Experiments.wifiChannel, "ch165"))
        XCTAssertNil(CastCopy.chineseSimplified.experimentOption(Experiments.cornerMasks, "ch36"))
    }

    /// 苹果端入口接线（Linux 不编 `App/`，拿源码文字钉死）：请手机来连的那一包（`0x4301`）里的信道照
    /// 「车机热点信道」选的那一档带；调试启动参数给了信道的盖过它。试投那一包（不带凭据）用的是同一个数。
    func testAppCompositionRootTakesTheHotspotChannelFromTheExperiment() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let registration = try String(
            contentsOf: root.appendingPathComponent("App/CastLinkApp/ExperimentalCarPlayRegistration.swift"),
            encoding: .utf8)
        XCTAssertTrue(
            registration.contains(
                """
                            let channel =
                                debugChannel
                                ?? Experiments.wifiChannelNumber(experiments?.option(Experiments.wifiChannel))
                """), "信道：调试参数给了的用它，否则照实验功能里选的那一档")
        XCTAssertTrue(registration.contains("? IAP2WiFiParameters.probe(channel: channel)"))
        XCTAssertTrue(
            registration.contains(
                "ssid: $0.networkName, password: $0.password, channel: channel,"))
        XCTAssertFalse(registration.contains("channel: debugChannel"), "不再直接拿调试参数那一个数")
        XCTAssertTrue(registration.contains("let debugChannel: UInt8? = nil"), "正式构建里没有调试参数")
    }

    /// 「通话期间的处理」那一行：三选一，头一档「关闭（默认）」；说明说清为什么会有这一项、两档各做什么、各自的
    /// 代价（画面断几秒；要「始终」定位权限、多耗一点电），后面接生效那一句。
    func testTheCallHandlingRowOffersRebuildingOrLocationWithOffAsTheDefault() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        var choices = ExperimentChoices()
        let row = try XCTUnwrap(zh.experimentRows(choices).first { $0.id == Experiments.callFreeze })
        XCTAssertEqual(row.title, "通话期间的处理")
        XCTAssertEqual(
            row.note,
            "通话较长时，系统可能暂停 CastLink，恢复后声音会断续一段时间。可选择恢复后重新连接车载界面（画面将中断数秒），"
                + "或在通话期间使用定位保持运行（需「始终」允许定位，耗电略增）。下次投屏时生效。")
        XCTAssertTrue(row.isEnabled)
        XCTAssertEqual(
            row.control,
            .choice(
                options: [
                    .init(id: "off", label: "关闭（默认）"), .init(id: "rebuild", label: "恢复后重新连接"),
                    .init(id: "location", label: "通话时使用定位"),
                ], selected: "off"))
        XCTAssertTrue(
            zh.experimentRows(CastSettings(sendsAudio: false)).first { $0.id == Experiments.callFreeze }?
                .isEnabled ?? false, "不随「投屏时传输声音」置灰：不传声音的投屏照样会被冻住")

        choices.choose(Experiments.callFreeze, "location")
        let english = try XCTUnwrap(en.experimentRows(choices).first { $0.id == Experiments.callFreeze })
        XCTAssertEqual(english.title, "Call Handling")
        XCTAssertEqual(
            english.note,
            "During a long call the system may pause CastLink, and sound stutters for a while after it resumes. "
                + "Choose to reconnect the in-car interface once CastLink resumes (the picture stops for a few "
                + "seconds), or to keep running during calls by using location (needs Always location access and "
                + "uses slightly more battery). Takes effect at the next cast.")
        guard case .choice(let options, let selected) = english.control else { return XCTFail("不是几选一") }
        XCTAssertEqual(selected, "location")
        XCTAssertEqual(
            options.map(\.label), ["Off (Default)", "Reconnect After Resuming", "Use Location During Calls"])
        XCTAssertNil(CastCopy.chineseSimplified.experimentOption(Experiments.callFreeze, "ch36"))
        XCTAssertNil(CastCopy.chineseSimplified.experimentOption(Experiments.wifiChannel, "rebuild"))
    }

    /// 「通话时使用定位」要「始终」定位权限才管用（电话多半在 App 退到后台之后来，系统只许「始终」的 App 在后台
    /// 新开定位）。选着这一档而权限不是「始终」时，那一行当场说出来：说明整句换成为什么不生效、去哪里改，并带上
    /// 去处——还没问过的是「去问」，「使用 App 期间」和不许用的是「去系统设置」。不说的话用户选了、给了「使用
    /// App 期间」，以为管用，通话时照样被冻住。
    func testChoosingLocationWithoutAlwaysAccessSaysItHasNoEffectAndWhereToFixIt() throws {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        var settings = CastSettings()
        settings.experiments.choose(Experiments.callFreeze, "location")
        func row(_ presentation: CastPresentation, _ access: LocationAccess?) throws -> ExperimentRow {
            try XCTUnwrap(
                presentation.experimentRows(settings, locationAccess: access).first {
                    $0.id == Experiments.callFreeze
                })
        }
        let usual = try row(zh, nil)

        // 「始终」：管用，和平常一样；不知道权限（没接这件事、别的平台）的也照平常画。
        XCTAssertEqual(try row(zh, .always), usual)
        XCTAssertNil(usual.action)
        XCTAssertTrue(usual.note.hasSuffix("下次投屏时生效。"))

        let never = try row(zh, .undetermined)
        XCTAssertEqual(never.note, "尚未授予定位权限，此选项暂不生效。")
        XCTAssertEqual(never.action, .requestLocationAccess(title: "允许使用定位"))
        let whenInUse = try row(zh, .whenInUse)
        XCTAssertEqual(
            whenInUse.note,
            "定位权限为「使用 App 期间」，通话时无法开启定位，此选项不生效。请在系统设置中改为「始终」。")
        XCTAssertEqual(whenInUse.action, .openSystemSettings(title: "前往设置"))
        let denied = try row(zh, .denied)
        XCTAssertEqual(
            denied.note, "定位权限已关闭，此选项不生效。请在系统设置中允许 CastLink 使用定位，并选择「始终」。")
        XCTAssertEqual(denied.action, .openSystemSettings(title: "前往设置"))
        for warned in [never, whenInUse, denied] {
            XCTAssertEqual(warned.title, usual.title)
            XCTAssertEqual(warned.control, usual.control, "选着的还是那一档：只是说它这会儿不管用")
            XCTAssertTrue(warned.isEnabled, "照样选得了别的档")
        }

        XCTAssertEqual(
            try row(en, .undetermined).note,
            "Location access hasn’t been granted yet, so this option has no effect.")
        XCTAssertEqual(try row(en, .undetermined).action?.title, "Allow Location Access")
        XCTAssertEqual(
            try row(en, .whenInUse).note,
            "Location access is set to While Using the App, so location can’t be turned on during calls and this "
                + "option has no effect. Change it to Always in Settings.")
        XCTAssertEqual(
            try row(en, .denied).note,
            "Location access is off, so this option has no effect. Allow location for CastLink in Settings and "
                + "choose Always.")
        XCTAssertEqual(try row(en, .denied).action?.title, "Open Settings")

        // 选的是别的档：权限是什么都不相干，不说、不带去处；别的行也一样。
        for option in ["off", "rebuild"] {
            var other = CastSettings()
            other.experiments.choose(Experiments.callFreeze, option)
            for access in LocationAccess.allCases {
                XCTAssertEqual(
                    zh.experimentRows(other, locationAccess: access), zh.experimentRows(other),
                    "选着 \(option)，权限 \(access)")
            }
        }
        for access in LocationAccess.allCases {
            let rows = zh.experimentRows(settings, locationAccess: access)
            XCTAssertTrue(
                rows.filter { $0.id != Experiments.callFreeze }.allSatisfy { $0.action == nil }, "\(access)")
            XCTAssertEqual(rows.map(\.id), Experiments.all.map(\.id))
        }
    }

    /// 苹果端入口接线（Linux 不编 `App/`，拿源码文字钉死）：「通话期间的处理」的两档各接到它管的那一头——
    /// 「恢复后重新连接」配进同机源（冻过多久才重建用源自己定的那个数），「通话时使用定位」交给保活（规则每次
    /// 现问这一档选没选；定位那一头在开投时备好权限）。两处读的都是同一个盒子，所以互斥。
    func testAppCompositionRootWiresTheCallHandlingChoiceIntoTheSourceAndTheKeepAlive() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let registration = try read("App/CastLinkApp/ExperimentalCarPlayRegistration.swift")
        XCTAssertTrue(
            registration.contains(
                """
                                let remedy = Experiments.callFreezeRemedy(experiments.option(Experiments.callFreeze))
                                if remedy == .rebuild {
                                    debugConfig.recallsPhoneAfterFreeze = CarPlaySameDeviceConfig.freezeWorthRecalling
                                }
                """),
            "同机源注册须按 callFreeze 的「rebuild」档打开醒来重建")
        let environment = try read("App/CastLinkApp/LiveEnvironment.swift")
        for wired in [
            "clock: clock, notes: notes, experiments: experiments,",
            "standIn: location ?? LocationStandIn(notes: notes)",
        ] {
            XCTAssertTrue(
                environment.contains(wired), "LiveEnvironment.swift 里没有 \(wired)：保活须拿到实验功能的盒子和定位那一头")
        }
        let keepAlive = try read("App/CastLinkApp/LiveKeepAlive.swift")
        for wired in [
            "Experiments.callFreezeRemedy(experiments.option(Experiments.callFreeze)) == .location",
            "standIn.attach(isWanted: { LiveKeepAlive.usesLocation(experiments) })",
            "standIn: standIn,",
            "wantsStandIn: { LiveKeepAlive.usesLocation(experiments) })",
            "if LiveKeepAlive.usesLocation(experiments) { await standIn.prepare() }",
        ] {
            XCTAssertTrue(keepAlive.contains(wired), "LiveKeepAlive.swift 里没有 \(wired)")
        }
        // 定位那一头建一个、两边各给一份：保活拿它顶着，设置页拿它知道定位权限够不够（不是同一个的话，界面
        // 问出来的权限变化保活那一头照样收得到，可「用户点出来问过」那一条就接不上了）。
        let app = try read("App/CastLinkApp/CastLinkApp.swift")
        for wired in [
            "let location = LocationStandIn(notes: diagnostics?.notes)",
            "testPicture: testPicture, startsSourceEarly: startsSourceEarly, location: location)",
            "locationAccessSource: location)",
        ] {
            XCTAssertTrue(app.contains(wired), "CastLinkApp.swift 里没有 \(wired)")
        }
        // 定位顶着要系统认：后台模式里有「定位」（没有的话打开后台定位那一句会让 App 当场崩），两句权限说明两种
        // 语言都有。
        let plist = try read("App/CastLinkApp/Info.plist")
        XCTAssertTrue(plist.contains("<string>location</string>"))
        for key in ["NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"] {
            XCTAssertTrue(plist.contains("<key>\(key)</key>"), "Info.plist 里没有 \(key)")
            for language in ["zh-Hans", "en"] {
                let strings = try read("App/CastLinkApp/\(language).lproj/InfoPlist.strings")
                XCTAssertTrue(strings.contains("\"\(key)\" = \""), "\(language) 的权限说明里没有 \(key)")
            }
        }
        let standIn = try read("App/CastLinkApp/LocationStandIn.swift")
        XCTAssertTrue(
            standIn.contains("backgroundModes.contains(\"location\")"), "打开后台定位之前先看后台模式里有没有「定位」")
        XCTAssertFalse(standIn.contains(".coordinate"), "位置本身一个字都不读")
    }

    /// 上一条说的那一行是展示层给的；设置页（只在 Apple 平台上编）得真照它画：拿整份设置去要各行（不是只拿实验功能的
    /// 那几个选择——那样要不到「置灰」），开关照 `isEnabled` 置灰。这里拿源码对着，Linux 上也看得住。
    func testTheSettingsPageDrawsTheExperimentRowsFromTheWholeSettingsAndDisablesTheGreyedOne() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/SettingsView.swift"), encoding: .utf8
        )
        // 「实验功能」那一页和几选一点进去的那一页，都拿整份设置、带着定位权限此刻的情形去要：只拿选择去要的话，
        // 「通话时使用定位」缺权限的那一句出不来。
        XCTAssertEqual(
            source.components(
                separatedBy: """
                    model.presentation.experimentRows(
                                model.snapshot.settings, locationAccess: model.locationAccess
                    """
            ).count, 3, "两处都这么要")
        XCTAssertFalse(source.contains("experimentRows(model.snapshot.settings.experiments)"))
        XCTAssertTrue(source.contains(".disabled(!row.isEnabled)"))
        // 带着去处的那一行：说明画成提醒的颜色；点进去的那一页上有那个按钮，两种去处各有着落。
        XCTAssertTrue(source.contains(".foregroundStyle(row.action == nil ? Color.secondary : Color.orange)"))
        for wired in [
            "if let action = row.action {", "Button(action.title) {", "model.requestLocationAccess()",
            "if let url = SystemSettings.url { openURL(url) }",
        ] {
            XCTAssertTrue(source.contains(wired), "SettingsView.swift 里没有 \(wired)")
        }
        // 选这一档的那一下就去问权限（人正在这一页上）；权限从定位那一头订来。
        let model = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/CastViewModel.swift"), encoding: .utf8)
        for wired in [
            "if id == Experiments.callFreeze, Experiments.callFreezeRemedy(option) == .location {",
            "locationAccessSource?.request()",
            "locationAccessSource?.observe { [weak self] access in",
            "MainActor.assumeIsolated { self?.locationAccess = access }",
        ] {
            XCTAssertTrue(model.contains(wired), "CastViewModel.swift 里没有 \(wired)")
        }
    }

    /// 正投着的时候拨「投屏时传输声音」：这一遍照开投时的走。开关画的是拨成的值；这一遍
    /// 开投时的值和它不一样，页脚后面明说这一遍怎样、几时生效——不然用户拨了没变化，以为这个开关没用。一样的、
    /// 没在投的，不接这一句。
    func testFlippingTheSoundSwitchDuringACastSaysThisCastStaysAsItStarted() {
        let zh = CastPresentation(copy: .chineseSimplified)
        let en = CastPresentation(copy: .english)
        let peer = DiscoveredPeer(id: "car:10930", name: "我的车", sinkID: SinkID("easyconn.reverse"))
        func snapshot(sendsAudio: Bool, castAudio: SessionAudio?) -> CastSnapshot {
            let session = castAudio.map {
                SessionSnapshot(
                    peer: peer, source: SourceID("carplay.same-device"),
                    phase: .streaming(
                        NegotiatedFormat(width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: true)
                    ),
                    reconnects: 0, throughput: .zero, audio: $0)
            }
            return CastSnapshot(
                receivers: ReceiverList(), session: session, lastEnding: nil,
                settings: CastSettings(sendsAudio: sendsAudio),
                lastReceiver: nil, sources: [SourceID("carplay.same-device")],
                selectedSource: SourceID("carplay.same-device"),
                receiverProtocols: [SinkID("easyconn.reverse")],
                selectedReceiverProtocol: SinkID("easyconn.reverse"), localAddresses: [])
        }
        let base = zh.audioSetting(snapshot(sendsAudio: true, castAudio: nil)).footer

        // 1. 开着开的投（在出声、暂无声音、被车机占着、源没有声音——都不是「留给手机」），中途拨成关。
        for carried: SessionAudio in [
            .playing, .idle, .displaced, .off(.sourceHasNone), .off(.receiverTakesNone),
        ] {
            let row = zh.audioSetting(snapshot(sendsAudio: false, castAudio: carried))
            XCTAssertFalse(row.isOn, "开关画的是拨成的值")
            XCTAssertEqual(row.footer, base + "本次投屏仍按开始时的设置进行。", "\(carried)")
            XCTAssertEqual(
                zh.audioSetting(snapshot(sendsAudio: true, castAudio: carried)).footer, base, "没拨：不接")
        }
        XCTAssertTrue(
            en.audioSetting(snapshot(sendsAudio: false, castAudio: .playing)).footer.hasSuffix(
                " Changes take effect on the next cast. This cast continues with the setting it started with."
            ))

        // 2. 关着开的投（声音留给手机），中途拨成开。
        let turnedOn = zh.audioSetting(snapshot(sendsAudio: true, castAudio: .off(.leftToPhone)))
        XCTAssertTrue(turnedOn.isOn)
        XCTAssertEqual(turnedOn.footer, base + "本次投屏仍按开始时的设置进行。")
        XCTAssertEqual(
            zh.audioSetting(snapshot(sendsAudio: false, castAudio: .off(.leftToPhone))).footer, base, "没拨：不接")

        // 3. 没在投：只有平常那一句。
        XCTAssertEqual(zh.audioSetting(snapshot(sendsAudio: false, castAudio: nil)).footer, base)
    }
}

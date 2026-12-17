import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import XCTest

final class HomeSoundTests: XCTestCase {
    private func lane(
        _ kind: AudioFrame.Lane, _ level: PCMLoudness? = .audible, flowing: Bool = true
    ) -> LiveStats.AudioLane {
        // 故意同一个采样率：不能从 48 kHz 或数组下标猜通道。
        .init(lane: kind, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: flowing, level: level)
    }

    private func card(
        _ lanes: [LiveStats.AudioLane], state: SessionAudio = .playing,
        mic: MicrophoneUplink? = nil, copy: CastCopy = .chineseSimplified
    ) -> HomeReadout.Display {
        var readout = HomeReadout()
        readout.receive(
            LiveStats(
                video: .init(bitsPerSecond: 0, framesPerSecond: 0),
                audio: .init(state: state, lanes: lanes, microphone: mic)))
        return CastPresentation(copy: copy).homeReadout(readout)
    }

    func testOnlyCurrentLanesAppearAndOnlyTheirOwnSignalLightsThem() {
        for kind in AudioFrame.Lane.allCases {
            XCTAssertEqual(card([lane(kind)]).audioChannels.map(\.lane), [kind])
        }
        let mixed = card(
            [lane(.main, flowing: false), lane(.alternate, .zero), lane(.mainHigh)],
            mic: .on(sampleRate: 16_000))
        XCTAssertEqual(mixed.audioChannels.map(\.lane), [.alternate, .mainHigh])
        XCTAssertEqual(mixed.audioChannels.map(\.hasSignal), [false, true])
        XCTAssertTrue(mixed.flowing)
        XCTAssertEqual(mixed.audio, "传输中")
        XCTAssertEqual(mixed.microphone, .waiting)
        XCTAssertEqual(
            mixed.spokenAudio,
            "车机声音，传输中，第一路 48 千赫 无数据，第二路 48 千赫 静音，第三路 48 千赫 有信号，麦克风 16 千赫 等待数据")
        XCTAssertEqual(
            card([lane(.mainHigh)], copy: .english).spokenAudio,
            "Car Audio, Sending, Lane 3 48 kilohertz signal")
    }

    func testNoDataIsDifferentFromSilenceAndUnknownLevelsAreNotSilence() {
        let stale = lane(.main, flowing: false)
        for lanes in [[], [stale]] {
            let screen = card(lanes)
            XCTAssertEqual(screen.audio, "无数据")
            XCTAssertFalse(screen.flowing)
            XCTAssertTrue(screen.audioChannels.isEmpty)
            XCTAssertFalse(screen.spokenAudio.contains("正在传输"))
        }
        let quiet = [stale, lane(.alternate, .faint), lane(.mainHigh, .zero)]
        XCTAssertEqual(card(quiet).audio, "电平低")
        XCTAssertEqual(card(quiet).audioChannels.map(\.hasSignal), [false, false])
        XCTAssertEqual(card([lane(.main, .zero), lane(.alternate, nil)]).audio, "有数据")
        XCTAssertEqual(card([lane(.main, .zero), lane(.mainHigh, .zero)]).audio, "静音")
    }

    func testStoppedStatesTakePrecedenceOverRecentPackets() {
        let cases: [(SessionAudio, String, String)] = [
            (.idle, "暂无声音", "Idle"), (.displaced, "其他音源", "Other source"),
            (.off(.sourceHasNone), "内容无声", "Silent content"),
            (.off(.receiverTakesNone), "车机不支持", "Unsupported"),
            (.off(.leftToPhone), "留在手机", "On phone"),
            (.off(.phoneSendsNone), "手机未提供", "Phone not sending"),
        ]
        for (state, zh, en) in cases {
            for (copy, text) in [(CastCopy.chineseSimplified, zh), (.english, en)] {
                let screen = card([lane(.main)], state: state, copy: copy)
                XCTAssertEqual(screen.audio, text)
                XCTAssertTrue(screen.audioChannels.isEmpty)
                XCTAssertFalse(screen.flowing)
                if state != .idle { XCTAssertTrue(screen.spokenAudio.contains(copy.audioState(state))) }
            }
        }
    }

    func testMicrophoneRequestSignalAndWarningsAreIndependentOfTheDownlink() {
        XCTAssertNil(card([]).microphone)
        XCTAssertNil(card([], mic: .off).microphone)
        XCTAssertEqual(card([], mic: .receiverHasNone).microphone, .unavailable("无车麦"))
        XCTAssertEqual(card([], mic: .noData).microphone, .warning("无数据"))
        XCTAssertEqual(card([], mic: .receiverHasNone, copy: .english).microphone, .unavailable("No mic"))
        XCTAssertEqual(card([], mic: .noData, copy: .english).microphone, .warning("No data"))
        for delivery in [MicrophoneDelivery.received, .handedOff, .buffered, .written] {
            for level in [PCMLoudness.zero, .faint, .audible] {
                let mic = MicrophoneUplink.receiving(sampleRate: 16_000, level: level, delivery: delivery)
                let screen = card([], state: .idle, mic: mic)
                XCTAssertEqual(screen.microphone, .receiving(hasSignal: level == .audible))
                XCTAssertEqual(screen.audio, "暂无声音")
                XCTAssertFalse(screen.flowing)
            }
        }
        let failed = MicrophoneUplink.receiving(sampleRate: 16_000, level: .audible, delivery: .failed)
        let screen = card([lane(.main)], mic: failed)
        XCTAssertEqual(screen.microphone, .warning("转发失败"))
        XCTAssertEqual(screen.audio, "传输中")
        XCTAssertTrue(screen.spokenAudio.hasSuffix("麦克风 16 千赫 有信号，转发失败"))
        XCTAssertEqual(card([], mic: failed, copy: .english).microphone, .warning("Failed"))
    }

    func testBeforeFirstSampleAndDuringRecoveryNoAudioIconsOrStaleDetailsRemain() {
        let ui = CastPresentation(copy: .chineseSimplified)
        let first = ui.homeReadout(HomeReadout())
        XCTAssertEqual(first.spokenAudio, "车机声音，暂无")
        XCTAssertEqual(ui.recoveringReadout.spokenAudio, "车机声音，等待恢复")
        for screen in [first, ui.recoveringReadout] {
            XCTAssertTrue(screen.audioChannels.isEmpty)
            XCTAssertNil(screen.microphone)
            XCTAssertFalse(screen.flowing)
        }
    }
}

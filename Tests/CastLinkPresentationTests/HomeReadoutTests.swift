import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import XCTest

final class HomeReadoutTests: XCTestCase {
    private let ui = CastPresentation(copy: .chineseSimplified)

    private func sample(_ frames: Int, second: Int64, number: Int = 1) -> LiveStats {
        LiveStats(
            video: .init(bitsPerSecond: 1_000_000, framesPerSecond: 30, width: 1904, height: 672),
            transport: .init(
                framesSent: frames, framesDropped: 0, queueClears: 0, backlog: .milliseconds(30)),
            audio: .init(state: .idle), sampledAt: Instant(nanos: second * 1_000_000_000), castNumber: number)
    }

    func testProducerTimestampsSurviveDelayedConsumptionAndSkippedUpdates() {
        var readout = HomeReadout()
        readout.receive(sample(0, second: 0), at: 0)
        for (second, delivery) in [(1, 1.9), (2, 2.0), (7, 9.6)] {
            readout.receive(sample(second * 30, second: Int64(second)), at: delivery)
            XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "30")
        }
    }

    func testDuplicateLateAndPreviousTripSamplesNeverReplaceNewerReadings() {
        var readout = HomeReadout()
        readout.receive(sample(10, second: 0))
        let latest = sample(40, second: 1)
        readout.receive(latest)
        for stale in [sample(99, second: 1), sample(1, second: 0)] {
            readout.receive(stale)
            XCTAssertEqual(readout.stats, latest)
            XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "30")
        }
        let new = sample(900, second: 2, number: 2)
        readout.receive(new)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "—", "新会话即使数字更大也要重新取基准")
        readout.receive(sample(70, second: 3))
        XCTAssertEqual(readout.stats, new)
        readout.receive(sample(920, second: 3, number: 2))
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "20")
    }

    func testCountersPastDoublePrecisionAndOddBacklogThresholds() {
        var readout = HomeReadout()
        readout.receive(sample(Int.max - 29, second: 0))
        readout.receive(sample(Int.max, second: 1))
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "29")
        for (n, warn) in [(250, false), (251, true), (Int.max, true)] {
            var value = sample(1, second: 2)
            value.transport?.backlog = .milliseconds(n)
            value.transport?.backlogClearsAt = .milliseconds(501)
            var screen = HomeReadout()
            screen.receive(value)
            XCTAssertEqual(ui.homeReadout(screen).metrics[2].warning, warn)
            XCTAssertEqual(ui.liveStatsLines(value).lines[1].parts.last?.tone == .warning, warn)
        }
    }

    func testInvalidFrameRatesAndChangingClockDomainsNeverBecomeRealNumbers() {
        for rate in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude] {
            var sample = sample(22, second: 1)
            sample.video.framesPerSecond = rate
            var readout = HomeReadout()
            readout.receive(sample)
            XCTAssertEqual(ui.homeReadout(readout).metrics.first?.value, "—")
            XCTAssertEqual(ui.liveStatsLines(sample).lines.first?.value, "—")
        }
        var reading = HomeReadout()
        reading.receive(sample(22, second: 1))
        let old = LiveStats(
            video: .init(bitsPerSecond: 0, framesPerSecond: 0),
            transport: .init(framesSent: 40, framesDropped: 0, queueClears: 0), audio: .init(state: .idle),
            castNumber: 1)
        reading.receive(old, at: 2)
        XCTAssertEqual(ui.homeReadout(reading).metrics[1].value, "—")
    }

    func testMultiLaneAudioAndMicrophoneNeverUseTheSingleLaneShortcut() {
        var value = sample(25, second: 1)
        let lane = LiveStats.AudioLane(
            lane: .main, encoding: .pcm, sampleRate: 44_100, channels: 2, flowing: true)
        let alternate = LiveStats.AudioLane(
            lane: .alternate, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: false)
        for (state, lanes) in [
            (SessionAudio.playing, [lane]), (.playing, [lane, alternate]),
            (.displaced, [lane, alternate]), (.idle, [alternate]),
        ] {
            value.audio = .init(state: state, lanes: lanes, microphone: .on(sampleRate: 16_000))
            var readout = HomeReadout()
            readout.receive(value)
            let result = ui.homeReadout(readout)
            XCTAssertEqual(result.audio, ui.liveStatsLines(value).lines[2].value)
            XCTAssertEqual(result.flowing, state == .playing)
            XCTAssertTrue(result.audio.contains("16 kHz"))
        }
    }

    func testRecoveryKeepsTheThreeSlotsButDoesNotShowOldFiguresOrAudio() {
        for copy in [CastCopy.chineseSimplified, .english] {
            let card = CastPresentation(copy: copy).recoveringReadout
            XCTAssertEqual(card.metrics.map(\.label), [copy.sourceRate, copy.sendingRate, copy.sendBacklog])
            XCTAssertEqual(card.metrics.map(\.value), ["—", "—", "—"])
            XCTAssertTrue(card.metrics.allSatisfy { $0.unit.isEmpty && !$0.warning })
            XCTAssertEqual(card.audio, copy.waitingForRecovery)
            XCTAssertFalse(card.flowing)
            XCTAssertNil(card.viewers)
        }
    }

    func testRatesAreIndependentAndRequireTwoSamplesFromTheSameSubscription() {
        var readout = HomeReadout()
        let empty = ui.homeReadout(readout)
        XCTAssertEqual(empty.metrics.map(\.value), ["—", "—", "—"])
        XCTAssertTrue(empty.metrics.allSatisfy { $0.unit.isEmpty })
        var stats = LiveStats(
            video: .init(bitsPerSecond: 4_000_000, framesPerSecond: 29.9, width: 1904, height: 672),
            transport: .init(framesSent: 300, framesDropped: 0, queueClears: 0, backlog: .milliseconds(28)),
            audio: .init(state: .idle))
        readout.receive(stats, at: 10)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "—", "28"])
        stats.transport?.framesSent = 358
        readout.receive(stats, at: 12)
        let live = ui.homeReadout(readout)
        XCTAssertEqual(live.metrics.map(\.label), ["源帧率", "发送帧率", "发送积压"])
        XCTAssertEqual(live.metrics.map(\.value), ["30", "29", "28"])
        XCTAssertEqual(live.metrics.map(\.unit), ["帧/秒", "帧/秒", "毫秒"])
        stats.transport?.framesSent = 10
        readout.receive(stats, at: 13)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "—")
        readout.receive(stats, at: 13)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "—")
        readout.receive(stats, at: 14)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "0")
        stats.transport = nil
        readout.receive(stats, at: 15)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "—", "—"])
    }

    func testBackpressureShowsCountsWithTheReportedUnitAndKeepsSoundAndViewers() {
        var readout = HomeReadout()
        let stats = LiveStats(
            video: .init(bitsPerSecond: 1_000_000, framesPerSecond: 30, width: 1280, height: 720),
            transport: .init(
                framesSent: 314, framesDropped: 85, queueClears: 1,
                backlog: .bytes(51_200), backlogClearsAt: .bytes(102_400)),
            audio: .init(
                state: .playing,
                lanes: [
                    .init(lane: .main, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: true)
                ]), viewers: 2)
        readout.receive(stats, at: 0)
        let card = ui.homeReadout(readout)
        XCTAssertEqual(card.metrics.map(\.value), ["314", "85", "50"])
        XCTAssertEqual(card.metrics.map(\.unit), ["帧", "帧", "KB"])
        XCTAssertEqual(card.metrics.map(\.warning), [false, true, true])
        XCTAssertEqual(card.audio, "传输中 · 48 kHz")
        XCTAssertEqual(card.viewers, ui.copy.liveViewers(2))
        let english = CastPresentation(copy: .english).homeReadout(readout)
        XCTAssertEqual(english.metrics.map(\.label), ["Sent", "Dropped", "Queued"])
    }
}

import BrowserReceiver
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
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

    func testHomeUsesOneShortStatusEvenWithSeveralLanesAndACarMicrophone() {
        var value = sample(25, second: 1)
        let lane = LiveStats.AudioLane(
            lane: .main, encoding: .pcm, sampleRate: 44_100, channels: 2, flowing: true, level: .audible)
        let alternate = LiveStats.AudioLane(
            lane: .alternate, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: false)
        for (state, lanes, zh, en) in [
            (SessionAudio.playing, [lane], "传输中", "Sending"),
            (.playing, [lane, alternate], "传输中", "Sending"),
            (.displaced, [lane, alternate], "其他音源", "Other source"),
            (.idle, [alternate], "暂无声音", "Idle"),
        ] {
            value.audio = .init(state: state, lanes: lanes, microphone: .on(sampleRate: 16_000))
            var readout = HomeReadout()
            readout.receive(value)
            let result = ui.homeReadout(readout)
            XCTAssertEqual(result.audio, zh)
            XCTAssertEqual(CastPresentation(copy: .english).homeReadout(readout).audio, en)
            XCTAssertEqual(result.flowing, state == .playing)
            XCTAssertTrue(ui.liveStatsLines(value).lines[2].value.contains("16 kHz"), "诊断仍保留采样率")
        }
    }

    func testHomeAudioDoesNotMistakeOldSamplesOrSilentPCMForSendingSignal() {
        var value = sample(25, second: 1)
        var lane = LiveStats.AudioLane(
            lane: .mainHigh, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: true)
        for (flowing, level, expected) in [
            (true, PCMLoudness?.none, "有数据"), (true, .zero, "静音"), (true, .faint, "电平低"),
            (false, .audible, "无数据"),
        ] {
            lane.flowing = flowing
            lane.level = level
            value.audio = .init(state: .playing, lanes: [lane])
            var readout = HomeReadout()
            readout.receive(value)
            let card = ui.homeReadout(readout)
            XCTAssertEqual(card.audio, expected)
            XCTAssertFalse(card.flowing)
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

    func testViewerChangesDoNotTurnAPartialSecondIntoAPerViewerRate() {
        var readout = HomeReadout()
        var stats = LiveStats(
            video: .init(bitsPerSecond: 4_000_000, framesPerSecond: 30, width: 1280, height: 720),
            transport: .init(framesSent: 0, framesDropped: 0, queueClears: 0, backlog: .bytes(0)),
            audio: .init(state: .idle), viewers: 1)
        readout.receive(stats, at: 0)
        for (second, viewers, sent, expected) in [
            (1, 1, 30, "30"), (2, 2, 61, "—"), (3, 2, 121, "30"), (4, 1, 180, "—"), (5, 1, 210, "30"),
        ] {
            stats.viewers = viewers
            stats.transport?.framesSent = sent
            readout.receive(stats, at: Double(second))
            let card = ui.homeReadout(readout)
            XCTAssertEqual(card.metrics.map(\.value), ["30", expected, "0"], "第 \(second) 秒")
            XCTAssertEqual(card.viewers, ui.copy.liveViewers(viewers))
        }
    }

    /// 每次送一秒的量，最后一幅是新的关键帧，新来的观众只会补到这一幅。
    private struct Feed: ProjectionSource {
        let id = SourceID("readout")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, providesAudio: false)
        let output = AsyncStream<MediaFrame>.makeStream()

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            output.stream
        }
        func inject(_ event: InputEvent) async {}
        func stop() async { output.continuation.finish() }

        func sendSecond(_ second: Int) {
            let key = Data([
                0, 0, 1, 0x67, 0x42, 0, 0x1F, 0xAB, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80, 0, 0, 1, 0x65, 0x88,
            ])
            for index in 0..<30 {
                let full = index == 0 || index == 29
                output.continuation.yield(
                    .video(
                        .init(
                            codec: .h264, annexB: full ? key : Data([0, 0, 1, 0x41, 0x9A]),
                            ptsNanos: Int64(second * 30 + index) * 33_333_333, keyframe: full)))
            }
        }
    }

    /// 两次采样都是两位，但这一秒乙刚走、丙到末尾才来：甲收齐 30、丙补 1，不能显示 16。
    func testViewerReplacementBetweenSamplesDoesNotHalveTheRate() async throws {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let listener = InMemoryBrowserListener()
        let sink = BrowserReceiverSink(
            preferred: .hd1080p30, nowMicros: { Double(clock.now().nanos) / 1000 }
        ) { _ in listener }
        let feed = Feed()
        let controller = CastController(
            .init(
                runtime: .init(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                    notes: notes),
                sinks: [sink], sources: [SourceOption(id: feed.id) { feed }], store: InMemoryKeyValueStore()))
        await controller.startDiscovery()
        try await waitUntil("浏览器入口") { await controller.snapshot.receivers.rows.count == 1 }
        let state = await controller.snapshot
        await controller.cast(to: try XCTUnwrap(state.receivers.rows.first))

        func join(_ channel: InMemoryBrowserChannel, _ name: String) async throws -> VirtualCarBrowser {
            let viewer = VirtualCarBrowser(channel: channel, viewerID: name)
            await viewer.start()
            await viewer.sendReady()
            try await waitUntil("观众准备好") { await viewer.formatCount > 0 }
            return viewer
        }
        let a = try await join(listener.connectViewer(), "A")
        let leaving = listener.connectViewer()
        let b = try await join(leaving, "B")
        feed.sendSecond(0)
        try await waitUntil("甲乙各收到一秒") { await (a.videoCount(), b.videoCount()) == (30, 30) }
        await a.picturesAreWritten()
        await b.picturesAreWritten()
        let latest = StateBroadcast<LiveStats>()
        let watch = Task { for await stats in controller.liveStats() { latest.send(stats) } }
        defer { watch.cancel() }
        try await waitUntil("第一份读数") { latest.current != nil }
        var readout = HomeReadout()
        let first = try XCTUnwrap(latest.current)
        XCTAssertEqual(first.viewers, 2)
        XCTAssertEqual(first.transport?.framesSent, 60)
        readout.receive(first)

        leaving.disconnect()
        try await waitUntil("乙离开，累计数已收下") { !notes.notes(about: "browser.viewer.left").isEmpty }
        clock.advance(by: .milliseconds(500))
        feed.sendSecond(1)
        try await waitUntil("甲继续收齐") { await a.videoCount() == 60 }
        await a.picturesAreWritten()
        let c = try await join(listener.connectViewer(), "C")
        try await waitUntil("丙只补到最后一帧") { await c.videoCount() == 1 }
        await c.picturesAreWritten()
        clock.advance(by: .milliseconds(500))
        try await waitUntil("第二份读数") { latest.current?.sampledAt?.nanos == 1_000_000_000 }
        let changed = try XCTUnwrap(latest.current)
        XCTAssertEqual(changed.viewers, 2)
        XCTAssertEqual(changed.transport?.framesSent, 91)
        XCTAssertEqual(changed.transport?.framesDropped, 0)
        readout.receive(changed)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "—", "0"])

        clock.advance(by: .milliseconds(500))
        feed.sendSecond(2)
        try await waitUntil("甲丙稳定收齐") { await (a.videoCount(), c.videoCount()) == (90, 31) }
        await a.picturesAreWritten()
        await c.picturesAreWritten()
        clock.advance(by: .milliseconds(500))
        try await waitUntil("第三份读数") { latest.current?.sampledAt?.nanos == 2_000_000_000 }
        readout.receive(try XCTUnwrap(latest.current))
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "30", "0"])
        await controller.stopCasting()
        await controller.stopDiscovery()
    }

    /// 几位观众同时看的时候（车机浏览器），「发送帧率」是每位观众平均收到的：两位各收 30 帧显示 30，和旁边的
    /// 「源帧率」比得上。原来显示的是写给所有人的总数（60），看着像发得比源还快。
    func testTheSendingRateIsPerViewerWhenSeveralAreWatching() {
        var readout = HomeReadout()
        var stats = LiveStats(
            video: .init(bitsPerSecond: 4_000_000, framesPerSecond: 30, width: 1280, height: 720),
            transport: .init(framesSent: 0, framesDropped: 0, queueClears: 0, backlog: .bytes(1_024)),
            audio: .init(state: .idle), viewers: 2)
        readout.receive(stats, at: 0)
        stats.transport?.framesSent = 60
        readout.receive(stats, at: 1)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "30", "1"], "两位各 30：显示 30")

        // 一位走了：人数稳定之后还是每位 30。
        stats.viewers = 1
        stats.transport?.framesSent = 90
        readout.receive(stats, at: 2)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "—")
        stats.transport?.framesSent = 120
        readout.receive(stats, at: 3)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "30")
        // 说不出几位的接收端（车机）照总数。
        stats.viewers = nil
        stats.transport?.framesSent = 150
        readout.receive(stats, at: 4)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "—")
        stats.transport?.framesSent = 180
        readout.receive(stats, at: 5)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "30")
        // 三位、总数除不尽：四舍五入。
        stats.viewers = 3
        stats.transport?.framesSent = 240
        readout.receive(stats, at: 6)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "—")
        stats.transport?.framesSent += 88
        readout.receive(stats, at: 7)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "29")
    }

    /// 晚来的观众从留着的那一段接上（一口气补给它一百来帧）、卡了一下之后排着的一起发出去：那一秒写出去的比源
    /// 出的多。「发送帧率」不显示得比旁边的「源帧率」还高——高出来的那一截是补的，不是发得比源快。源帧率说不出来
    /// 的时候没有可比的，照算出来的显示。
    func testTheSendingRateIsNeverShownAboveTheSourceRate() {
        var readout = HomeReadout()
        var stats = LiveStats(
            video: .init(bitsPerSecond: 4_000_000, framesPerSecond: 30, width: 1280, height: 720),
            transport: .init(framesSent: 300, framesDropped: 0, queueClears: 0, backlog: .bytes(1_024)),
            audio: .init(state: .idle), viewers: 1)
        readout.receive(stats, at: 10)
        // 第二位连上：人数变了的那一段先不报；下一秒两位各收 30 帧，另补给新来的 120 帧。
        stats.viewers = 2
        stats.transport?.framesSent += 30
        readout.receive(stats, at: 11)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "—", "1"])
        stats.transport?.framesSent += 60 + 120
        readout.receive(stats, at: 12)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["30", "30", "1"], "补的那一截不算发得比源快")
        // 之后照常；比源帧率低的照实显示。
        stats.transport?.framesSent += 60
        readout.receive(stats, at: 13)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "30")
        stats.transport?.framesSent += 40
        readout.receive(stats, at: 14)
        XCTAssertEqual(ui.homeReadout(readout).metrics[1].value, "20")
        // 源帧率说不出来（还不知道画面多大）：不封顶。
        stats.video = .init(bitsPerSecond: 4_000_000, framesPerSecond: 30)
        stats.transport?.framesSent += 200
        readout.receive(stats, at: 15)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value), ["—", "100", "1"])
    }

    /// 丢过帧之后不再丢了、积压也不高：过一会儿（`HomeReadout.dropsLingerFor`）首页回到两格帧率——看得出现在
    /// 不卡了。原来只要累计丢过一帧就一直显示「已发送 / 丢帧」两个总数，分不出是刚丢的还是半小时前丢的。
    /// 累计的那个数在详情里一直有。
    func testCountsGiveWayToRatesOnceNothingHasBeenDroppedForAWhile() {
        var readout = HomeReadout()
        var stats = LiveStats(
            video: .init(bitsPerSecond: 4_000_000, framesPerSecond: 30, width: 1280, height: 720),
            transport: .init(framesSent: 300, framesDropped: 0, queueClears: 0, backlog: .milliseconds(20)),
            audio: .init(state: .idle))
        readout.receive(stats, at: 100)
        stats.transport?.framesSent = 329
        stats.transport?.framesDropped = 1
        readout.receive(stats, at: 101)
        let dropping = ui.homeReadout(readout)
        XCTAssertEqual(dropping.metrics.map(\.label), ["已发送", "丢帧", "发送积压"], "刚丢了一帧：显示两个总数")
        XCTAssertEqual(dropping.metrics.map(\.value), ["329", "1", "20"])
        XCTAssertEqual(dropping.metrics.map(\.warning), [false, true, false])

        // 之后不再丢。还在那一会儿里：照旧。
        stats.transport?.framesSent = 329 + 30 * 10
        readout.receive(stats, at: 101 + HomeReadout.dropsLingerFor)
        XCTAssertEqual(ui.homeReadout(readout).metrics[0].label, "已发送", "刚好到点还不算过")
        // 过了那一会儿：回到帧率。
        stats.transport?.framesSent += 30
        readout.receive(stats, at: 102 + HomeReadout.dropsLingerFor)
        let calm = ui.homeReadout(readout)
        XCTAssertEqual(calm.metrics.map(\.label), ["源帧率", "发送帧率", "发送积压"])
        XCTAssertEqual(calm.metrics.map(\.value), ["30", "30", "20"])
        XCTAssertTrue(calm.metrics.allSatisfy { !$0.warning })
        let details = ui.liveStatsLines(stats).lines.flatMap(\.parts).map(\.text)
        XCTAssertTrue(details.contains { $0.contains("丢帧 1") }, "累计丢的那一帧在详情那几行里还查得到：\(details)")

        // 又丢了：又显示总数。
        stats.transport?.framesDropped = 4
        stats.transport?.framesSent += 27
        readout.receive(stats, at: 103 + HomeReadout.dropsLingerFor)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.value)[1], "4")
        XCTAssertEqual(ui.homeReadout(readout).metrics[0].label, "已发送")
    }

    /// 头一份读数里就带着丢帧数（订阅的时候这一遍已经投了一阵）：说不出是不是刚丢的，积压不高就照帧率显示；
    /// 积压高的照旧显示总数。换了一遍投屏从头算。
    func testDropsFromBeforeTheSubscriptionDoNotCountAsRecent() {
        var readout = HomeReadout()
        func sample(sent: Int, dropped: Int, cast: Int) -> LiveStats {
            LiveStats(
                video: .init(bitsPerSecond: 4_000_000, framesPerSecond: 30, width: 1280, height: 720),
                transport: .init(
                    framesSent: sent, framesDropped: dropped, queueClears: 1, backlog: .milliseconds(20)),
                audio: .init(state: .idle), castNumber: cast)
        }
        readout.receive(sample(sent: 9_000, dropped: 85, cast: 1), at: 0)
        XCTAssertEqual(ui.homeReadout(readout).metrics.map(\.label), ["源帧率", "发送帧率", "发送积压"])
        readout.receive(sample(sent: 9_029, dropped: 86, cast: 1), at: 1)
        XCTAssertEqual(ui.homeReadout(readout).metrics[0].label, "已发送", "眼看着又丢了一帧")

        readout.receive(sample(sent: 9_059, dropped: 3, cast: 2), at: 2)
        XCTAssertEqual(ui.homeReadout(readout).metrics[0].label, "源帧率", "新的一遍：上一遍丢的不算")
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
                    .init(
                        lane: .main, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: true,
                        level: .audible)
                ]), viewers: 2)
        readout.receive(stats, at: 0)
        let card = ui.homeReadout(readout)
        XCTAssertEqual(card.metrics.map(\.value), ["314", "85", "50"])
        XCTAssertEqual(card.metrics.map(\.unit), ["帧", "帧", "KB"])
        XCTAssertEqual(card.metrics.map(\.warning), [false, true, true])
        XCTAssertEqual(card.audio, "传输中")
        XCTAssertEqual(card.viewers, ui.copy.liveViewers(2))
        let english = CastPresentation(copy: .english).homeReadout(readout)
        XCTAssertEqual(english.audio, "Sending")
        XCTAssertEqual(english.metrics.map(\.label), ["Sent", "Dropped", "Queued"])
    }
}

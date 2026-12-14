import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 收不动的观众（积压过了上限、清过队）十秒里一条都没写成，就断开它。
///
/// 出过的事：这一眼只在下一帧媒体到的时候看。画面静着、又没有声音的时候没有帧来，卡死的观众一直挂着——占着
/// 一位观众的名额和它排着的那些字节，要等画面再动才收走。观众每说一句话（页面每两秒的对表、自报）的时候也
/// 看一眼，和「欠着的关键帧到点没有」是同一处、不另挂定时器。一句话都不说的由监听口的静默探测收
/// （`BrowserViewerSilence`）。
final class BrowserStalledViewerWithoutMediaTests: XCTestCase {
    /// 页面对一次表，等会话办完。
    private func ping(_ fixture: ViewerFixture) async throws {
        let before = await fixture.session.pongsSent
        fixture.channel.push(#"{"type":"ping","t0":0}"#)
        try await eventually("这一句办完了") { await fixture.session.pongsSent > before }
    }

    /// 堵住、灌到清队之后再没有帧来。
    private func stalledViewer(decoder: String = "webcodecs") async throws -> ViewerFixture {
        let fixture = ViewerFixture()
        try await fixture.ready(decoder: decoder)
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        fixture.channel.block()
        await fixture.send(ReviewFrames.key(20_000))
        try await eventually("头一帧交给了网络、卡着") { fixture.channel.parkedSends == 1 }
        for _ in 0..<120 { await fixture.send(ReviewFrames.delta(20_000)) }
        let episodes = await fixture.session.congestionEpisodes
        XCTAssertEqual(episodes, 1, "前提：判了一次拥塞、清过队")
        return fixture
    }

    /// 没有下一帧能触发「缓过来了」。页面还在对表，队列已经排空，靠这一眼索取恢复画面。
    func testIdleRecoveryRequestsOneKeyframeAndRestoresTouchesOnlyAfterItIsWritten() async throws {
        for decoder in ["webcodecs", "mse"] {
            let viewer = try await stalledViewer(decoder: decoder)
            let before = viewer.inputs.keyframeRequests
            try await ping(viewer)
            XCTAssertEqual(viewer.inputs.keyframeRequests, before, "还堵着时不要关键帧")
            viewer.channel.unblock()
            try await viewer.settle()
            let held = await viewer.session.mediaHeldBack
            for _ in 0..<20 {
                viewer.clock.advance(seconds: 1)
                try await ping(viewer)
                try await viewer.settle()
            }
            let heldAfter = await viewer.session.mediaHeldBack
            XCTAssertEqual(heldAfter, held, "对表不是丢帧")
            XCTAssertEqual(viewer.channel.closeCount, 0)
            let press = #"{"type":"touches","points":[{"id":1,"x":0.3,"y":0.5}]}"#
            let lift = #"{"type":"touches","points":[]}"#
            viewer.channel.push(press)
            viewer.channel.push(lift)
            try await ping(viewer)
            let ignored = await viewer.session.touchesIgnored
            XCTAssertEqual(ignored, 1, "在等新画面，不放行")
            XCTAssertEqual(viewer.inputs.keyframeRequests - before, 1, "\(decoder)：只补要一次，不靠下一帧")
            try await viewer.settle()
            viewer.channel.block()
            await viewer.send(ReviewFrames.key(100))
            try await eventually("补来的关键帧仍在途") { viewer.channel.parkedSends == 1 }
            viewer.channel.push(press)
            viewer.channel.push(lift)
            try await ping(viewer)
            let stillIgnored = await viewer.session.touchesIgnored
            XCTAssertEqual(stillIgnored, 2, "关键帧入队不算写成")
            viewer.channel.unblock()
            try await viewer.settle()
            viewer.channel.push(press)
            viewer.channel.push(lift)
            try await eventually("新画面写成后点按恢复") { viewer.inputs.touches.count == 2 }
            XCTAssertEqual(viewer.inputs.touches, ["began:0@0.3", "ended:0@0.3"])
            await viewer.channel.close()
        }
    }

    func testAStalledViewerIsDroppedWhenItSpeaksThoughNoMediaArrives() async throws {
        let fixture = try await stalledViewer()
        fixture.clock.advance(seconds: 9)
        try await ping(fixture)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(fixture.channel.closeCount, 0, "还没卡够十秒：不断")

        fixture.clock.advance(seconds: 2)
        fixture.channel.push(#"{"type":"ping","t0":0}"#)
        // 断开的那一下卡着的发送跟着报错，发送任务再关一遍：不止一次。
        try await eventually("卡够了十秒、它说了一句话：断开", seconds: 5) { fixture.channel.closeCount >= 1 }
        let account = await fixture.session.account
        XCTAssertTrue(account.kicked, "记成是我们断开的")
    }

    /// 没到清队那一步的（只是慢）、缓过来了的观众：说多少句话都不断。
    func testAViewerThatIsNotCongestedIsLeftAlone() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        fixture.clock.advance(seconds: 60)
        try await ping(fixture)

        let recovered = try await stalledViewer()
        recovered.channel.unblock()
        try await recovered.settle()
        recovered.clock.advance(seconds: 60)
        try await ping(recovered)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(fixture.channel.closeCount, 0)
        XCTAssertEqual(recovered.channel.closeCount, 0, "排着的都写成了：不是卡死")
    }

    /// 清过队、之后缓过来的观众隔十几秒才开口要一次关键帧：没有东西在等它收，不算卡死；
    /// 这句话自己就要了关键帧，恢复时不再替它要一回。
    func testARecoveredViewerWithNothingQueuedIsNotDroppedHoweverQuietItIs() async throws {
        let fixture = try await stalledViewer()
        fixture.channel.unblock()
        try await fixture.settle()
        XCTAssertEqual(fixture.session.pendingOutboundBytes, 0, "前提：排着的都写成了")

        let before = fixture.inputs.keyframeRequests
        for round in 1...2 {
            fixture.clock.advance(seconds: 11)
            fixture.channel.push(#"{"type":"keyframe"}"#)
            try await eventually("第 \(round) 句办完了") {
                await fixture.session.account.viewerKeyframesAsked == round
            }
        }
        fixture.channel.hangUp()
        try await eventually("输入都记完了") { fixture.inputs.finished }
        XCTAssertEqual(fixture.inputs.keyframeRequests - before, 2, "页面每次开口只应一次")
        let account = await fixture.session.account
        XCTAssertFalse(account.kicked, "手里没有等它收的东西：不算卡死")
        XCTAssertEqual(fixture.channel.closeCount, 0)
    }
}

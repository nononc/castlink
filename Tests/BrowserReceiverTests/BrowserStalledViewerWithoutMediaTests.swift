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
    private func stalledViewer() async throws -> ViewerFixture {
        let fixture = ViewerFixture()
        try await fixture.ready()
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

    /// 清过队、之后缓过来了的观众（排着的都写成了，手里没有等它收的东西）：画面静着、没有帧来的时候「拥塞」
    /// 那个记号还立着（要等下一帧媒体到了才放下）。这当中它隔十几秒说一句不用回话的（自报、要关键帧——后台的
    /// 标签页定时器被浏览器拖慢，对表要一分钟才一次），不能被当成卡死断开：没有东西在等它收，「十秒没写成一条」
    /// 说明不了什么。
    func testARecoveredViewerWithNothingQueuedIsNotDroppedHoweverQuietItIs() async throws {
        let fixture = try await stalledViewer()
        fixture.channel.unblock()
        try await fixture.settle()
        XCTAssertEqual(fixture.session.pendingOutboundBytes, 0, "前提：排着的都写成了")

        // 两句不用回话的，隔着十一秒。
        for round in 1...2 {
            fixture.clock.advance(seconds: 11)
            fixture.channel.push(#"{"type":"keyframe"}"#)
            try await eventually("第 \(round) 句办完了") {
                await fixture.session.account.viewerKeyframesAsked == round
            }
        }
        for _ in 0..<200 { await Task.yield() }
        let account = await fixture.session.account
        XCTAssertFalse(account.kicked, "手里没有等它收的东西：不算卡死")
        XCTAssertEqual(fixture.channel.closeCount, 0)
    }
}

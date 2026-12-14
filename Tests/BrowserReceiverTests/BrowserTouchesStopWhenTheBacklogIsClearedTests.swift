import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 一位收不动的观众，排着没发的画面被清掉的那一刻起（积压过了 1 MiB，`ViewerCongestionGate` 判了拥塞），它屏上
/// 就停在旧图上了：之后的画面不给它，要等它缓过来、再从一个关键帧接上。这一整段里它的触摸都不转给内容源——
/// 转了就是在手机上点了一下，点的是它没看见的地方。
///
/// 出过的事：会话只在「缓过来、等关键帧」那一段才拦触摸。清队的那一下、还堵着的那几秒里（最长十秒），按着的
/// 手指接着拖、新按下去的照样转给手机。
///
/// 三段都不转：刚清队、还堵着、缓过来等关键帧。清队的那一刻按着的手指当场取消，只取消一次；新画面给了它、
/// 手指也全抬起来之后的下一下才转。没到清队那一步的观众（只是慢一点）不受影响。
final class BrowserTouchesStopWhenTheBacklogIsClearedTests: XCTestCase {
    /// 页面报一次触点；`xs` 是按着的各根手指的横坐标（从触点 1 起编号），空的是全抬起来了。随后报一次对表、
    /// 等会话办完它——那时这一次触点一定办完了（一条连接上的消息照先后办）。
    private func touch(
        _ fixture: ViewerFixture, _ xs: [Double], file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let points = xs.enumerated().map { #"{"id":\#($0.offset + 1),"x":\#($0.element),"y":0.5}"# }
        let before = await fixture.session.pongsSent
        fixture.channel.push(#"{"type":"touches","points":[\#(points.joined(separator: ","))]}"#)
        fixture.channel.push(#"{"type":"ping","t0":0}"#)
        try await eventually("前面的消息都办完了", file: file, line: line) {
            await fixture.session.pongsSent > before
        }
    }

    /// 转给内容源的触摸此刻是不是这些。输入事件走到记录那里还要一步，留一点工夫再比。
    private func assertTouches(
        _ fixture: ViewerFixture, _ expected: [String], _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(2)
        while fixture.inputs.touches != expected, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(fixture.inputs.touches, expected, what, file: file, line: line)
    }

    /// 把通道堵住、灌到清队（判了一次拥塞），接着堵着。
    private func congest(
        _ fixture: ViewerFixture, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        fixture.channel.block()
        let done = CompletionFlag()
        let sending = Task {
            await fixture.send(ReviewFrames.key(20_000))
            // 等头一帧确实交给了网络（卡在堵住的通道上）再灌其余的，之后的断言才不取决于调度。
            while fixture.channel.parkedSends == 0, !Task.isCancelled { await Task.yield() }
            for _ in 0..<120 { await fixture.send(ReviewFrames.delta(20_000)) }
            done.set()
        }
        do {
            try await eventually("对端不收数据时 send 也要立刻返回", seconds: 10, file: file, line: line) {
                done.isSet
            }
        } catch {
            sending.cancel()
            fixture.channel.unblock()
            await sending.value
            throw error
        }
        let episodes = await fixture.session.congestionEpisodes
        XCTAssertEqual(episodes, 1, "前提：判了一次拥塞、清过队", file: file, line: line)
    }

    /// 有新画面、手指按着的观众。
    private func viewerWithAFingerDown() async throws -> ViewerFixture {
        let fixture = ViewerFixture()
        try await fixture.ready()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await touch(fixture, [0.25])
        await assertTouches(fixture, ["began:0@0.25"], "前提：有新画面，手指按着")
        return fixture
    }

    /// 清队的那一刻按着的手指取消；还堵着的时候接着拖、抬起、再按都不转；缓过来等关键帧的那一段也不转；
    /// 关键帧给了它之后的下一下才转。从头到尾只取消那一次。
    func testTouchesStopFromTheMomentTheBacklogIsClearedUntilANewKeyframe() async throws {
        let fixture = try await viewerWithAFingerDown()
        let cancelled = ["began:0@0.25", "cancelled:0@0.25"]

        try await congest(fixture)
        await assertTouches(fixture, cancelled, "清队的那一刻：按着的那一根取消（不是抬起）")

        // 还堵着。
        await fixture.send(ReviewFrames.delta(20_000))
        try await touch(fixture, [0.3])
        try await touch(fixture, [])
        try await touch(fixture, [0.5])
        try await touch(fixture, [])
        await assertTouches(fixture, cancelled, "还堵着：接着拖、抬起、再按一下都不转")

        // 缓过来了，等关键帧。
        fixture.channel.unblock()
        try await fixture.settle()
        await fixture.send(ReviewFrames.delta(100))
        try await touch(fixture, [0.6])
        try await touch(fixture, [])
        await assertTouches(fixture, cancelled, "缓过来了、关键帧还没给它：不转")

        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await touch(fixture, [0.75])
        try await touch(fixture, [])
        await assertTouches(
            fixture, cancelled + ["began:0@0.75", "ended:0@0.75"], "新画面给了它：下一下照常转")
        let ignored = await fixture.session.touchesIgnored
        XCTAssertEqual(ignored, 3, "没转的触摸数着：拖的那一下、堵着时按的、等关键帧时按的")
    }

    /// 堵着的时候按下去、一直按到新画面来：这一下还是不算（按下去时看到的是旧图），全抬起来之后再按才算。
    func testAPressThatBeganWhileBehindIsIgnoredUntilEveryFingerLifts() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await congest(fixture)

        try await touch(fixture, [0.5])
        fixture.channel.unblock()
        try await fixture.settle()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await touch(fixture, [0.55])
        try await touch(fixture, [])
        await assertTouches(fixture, [], "按下去的时候屏上是旧图：到抬起为止都不算")

        try await touch(fixture, [0.7])
        await assertTouches(fixture, ["began:0@0.7"], "全抬起来之后的下一下照常转")
        try await touch(fixture, [])
    }

    /// 缓过来之后的那幅关键帧交给了发送队列、还卡在发送里（对端没收到）：它屏上还是旧图，这时按的不转。写成了、
    /// 手指也全抬起来之后的下一下才转。两条解码路径一样。
    ///
    /// 出过的事：关键帧一放进发送队列就算「有新画面」了。现有的那几条都是等队列发空了才去点，正好越过这一段。
    func testTouchesStayStoppedWhileTheRecoveryKeyframeIsStillBeingWritten() async throws {
        for decoder in ["webcodecs", "mse"] {
            let fixture = ViewerFixture()
            try await fixture.ready(decoder: decoder)
            await fixture.send(ReviewFrames.key(100))
            try await fixture.settle()
            try await congest(fixture)
            fixture.channel.unblock()
            try await fixture.settle()
            // 缓过来了，等关键帧。
            await fixture.send(ReviewFrames.delta(100))

            fixture.channel.block()
            let pictures = fixture.channel.deliveredVideoKinds.count
            await fixture.send(ReviewFrames.key(100))
            try await eventually("\(decoder)：恢复用的关键帧交给了网络、卡着") {
                fixture.channel.parkedSends == 1
            }
            try await touch(fixture, [0.4])
            try await touch(fixture, [])
            XCTAssertEqual(
                fixture.channel.deliveredVideoKinds.count, pictures, "\(decoder)：前提：对端还没收到那幅关键帧")
            await assertTouches(fixture, [], "\(decoder)：关键帧还卡在发送里，屏上是旧图：不转")

            fixture.channel.unblock()
            try await fixture.settle()
            try await touch(fixture, [0.75])
            try await touch(fixture, [])
            await assertTouches(
                fixture, ["began:0@0.75", "ended:0@0.75"], "\(decoder)：写成了：下一下照常转")
        }
    }

    /// 关键帧卡在发送里的当口按下去、一直按到它写成：这一下还是不算（按下去时屏上是旧图），全抬起来再按才算。
    func testAPressDuringTheWriteOfTheRecoveryKeyframeIsIgnoredUntilEveryFingerLifts() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await congest(fixture)
        fixture.channel.unblock()
        try await fixture.settle()
        await fixture.send(ReviewFrames.delta(100))

        fixture.channel.block()
        await fixture.send(ReviewFrames.key(100))
        try await eventually("恢复用的关键帧交给了网络、卡着") { fixture.channel.parkedSends == 1 }
        try await touch(fixture, [0.4])
        fixture.channel.unblock()
        try await fixture.settle()
        try await touch(fixture, [0.45])
        try await touch(fixture, [])
        await assertTouches(fixture, [], "按下去的时候屏上是旧图：到抬起为止都不算")

        try await touch(fixture, [0.7])
        await assertTouches(fixture, ["began:0@0.7"], "全抬起来之后的下一下照常转")
        try await touch(fixture, [])
    }

    /// 刚连上的观众同一条规矩：头一幅关键帧还卡在发送里，它屏上什么都没有，这时按的不转。
    func testAViewerThatJustJoinedHasNoPictureUntilItsFirstKeyframeIsWritten() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        fixture.channel.block()
        await fixture.send(ReviewFrames.key(100))
        try await eventually("头一幅关键帧交给了网络、卡着") { fixture.channel.parkedSends == 1 }
        try await touch(fixture, [0.4])
        try await touch(fixture, [])
        await assertTouches(fixture, [], "头一幅还没到它那里：不转")

        fixture.channel.unblock()
        try await fixture.settle()
        try await touch(fixture, [0.75])
        await assertTouches(fixture, ["began:0@0.75"], "写成了：照常转")
        try await touch(fixture, [])
    }

    /// 只是慢一点、没到清队那一步的观众（排着的不到 1 MiB）：它的画面一帧没丢，触摸照常转。
    func testAViewerThatIsOnlyALittleBehindKeepsItsTouches() async throws {
        let fixture = try await viewerWithAFingerDown()
        fixture.channel.block()
        for _ in 0..<5 { await fixture.send(ReviewFrames.delta(20_000)) }
        let episodes = await fixture.session.congestionEpisodes
        XCTAssertEqual(episodes, 0, "前提：没判拥塞")

        try await touch(fixture, [0.3])
        try await touch(fixture, [])
        await assertTouches(
            fixture, ["began:0@0.25", "moved:0@0.3", "ended:0@0.3"], "没丢过画面：照常转")
        fixture.channel.unblock()
        try await fixture.settle()
    }
}

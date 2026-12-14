import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 同一条连接上页面要重建解码器的那一下（码流中途换了编码：WebCodecs 这条路补发一条纠正的 `format`，MSE
/// 这条路新的 init 段带着另一个 codec 串）：这位观众屏上从这一刻起是旧解码器的最后一幅，新的一幅还没上屏。
/// 它正按着的手指当场取消——不是抬起（抬起会被当成点完了一下），这一下到全抬起来为止都不再转。
///
/// 出过的事：会话只在「准备好了」「收不动」「播不了这路编码」时取消正按着的手指；补发 `format` 的这一下不动，
/// 按着的手指接着拖、照样转给手机。页面那一头同一件事另有它自己的一道（新的一幅上屏之前触摸不发，见
/// `BrowserReceiverPageTests` 和真浏览器里的 `touches-stop-when-the-decoder-is-rebuilt`）。
///
/// codec 没变的 init 段（码流只是换了尺寸，页面沿用现有缓冲、画面不断）不取消。
final class BrowserTouchesStopWhenTheDecoderIsRebuiltTests: XCTestCase {
    private static let startCode = Data([0, 0, 0, 1])

    /// 自带参数集的 H.264 关键帧；`sps` 不一样，MSE 那条路上的 codec 串就不一样。
    private static func key(sps: [UInt8]) -> MediaFrame {
        var annexB = Data()
        for unit in [
            Data(sps), Data([0x68, 0xCE, 0x3C, 0x80]), Data([0x65]) + Data(repeating: 0xAA, count: 64),
        ] {
            annexB.append(startCode)
            annexB.append(unit)
        }
        return .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: true))
    }

    private static let baseline: [UInt8] = [0x67, 0x42, 0x00, 0x1F, 0xAB]
    private static let high: [UInt8] = [0x67, 0x64, 0x00, 0x28, 0xAB]
    /// 和 `baseline` 同一个档次、级别（codec 串一样），里面的内容不一样：码流只是换了尺寸的那一种。
    private static let baselineOtherPicture: [UInt8] = [0x67, 0x42, 0x00, 0x1F, 0xAC]

    /// 页面报一次触点，再对一次表等会话办完它（一条连接上的消息照先后办）。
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

    private func formats(_ fixture: ViewerFixture) -> [String] {
        fixture.channel.deliveredTexts(ofType: "format").map { $0["codec"] as? String ?? "?" }
    }

    /// 换了编码的那幅关键帧（连同纠正的 `format` / 新的 init 段）交给了发送队列、还卡在发送里：页面还没开始
    /// 重建解码器，屏上是旧解码器的最后一幅。这时新按下去的不转；写成了之后的下一下照常。
    func testANewPressIsNotForwardedWhileTheNewDecodersFirstPictureIsStillBeingWritten() async throws {
        for decoder in ["webcodecs", "mse"] {
            let fixture = ViewerFixture()
            try await fixture.ready(decoder: decoder)
            await fixture.send(Self.key(sps: Self.baseline))
            try await fixture.settle()

            fixture.channel.block()
            let other = decoder == "mse" ? Self.key(sps: Self.high) : ReviewFrames.h265(key: true)
            await fixture.send(other)
            try await eventually("\(decoder)：换了编码的那一幅交给了网络、卡着") {
                fixture.channel.parkedSends == 1
            }
            try await touch(fixture, [0.4])
            try await touch(fixture, [])
            await assertTouches(fixture, [], "\(decoder)：新解码器的头一幅还卡在发送里：不转")

            fixture.channel.unblock()
            try await fixture.settle()
            try await touch(fixture, [0.75])
            try await touch(fixture, [])
            await assertTouches(
                fixture, ["began:0@0.75", "ended:0@0.75"], "\(decoder)：写成了：下一下照常转")
        }
    }

    /// WebCodecs：码流从 H.264 换成了 H.265，会话补发一条纠正的 `format`（页面据此重建解码器）。按着的手指
    /// 取消；这一下之后的拖动不转；全抬起来之后的下一下照常。
    func testACorrectedFormatCancelsTheGestureInFlight() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await touch(fixture, [0.25])
        await assertTouches(fixture, ["began:0@0.25"], "前提：有画面，手指按着")
        XCTAssertEqual(formats(fixture), ["h264"], "前提：只在准备好了的时候说过一次格式")

        await fixture.send(ReviewFrames.h265(key: true))
        try await fixture.settle()
        XCTAssertEqual(formats(fixture), ["h264", "hvc1"], "前提：补发了一条纠正的格式")
        let cancelled = ["began:0@0.25", "cancelled:0@0.25"]
        await assertTouches(fixture, cancelled, "页面要重建解码器：按着的那一根取消（不是抬起）")

        try await touch(fixture, [0.3])
        await assertTouches(fixture, cancelled, "这一下到抬起为止都不算")
        try await touch(fixture, [])
        try await touch(fixture, [0.5])
        try await touch(fixture, [])
        await assertTouches(fixture, cancelled + ["began:0@0.5", "ended:0@0.5"], "全抬起来之后的下一下照常转")
    }

    /// MSE：新的 init 段带着另一个 codec 串（页面据此重建缓冲）。按着的手指取消。
    func testAnInitSegmentWithAnotherCodecCancelsTheGestureInFlight() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready(decoder: "mse")
        await fixture.send(Self.key(sps: Self.baseline))
        try await fixture.settle()
        try await touch(fixture, [0.25])
        await assertTouches(fixture, ["began:0@0.25"], "前提：有画面，手指按着")
        let first = formats(fixture)
        XCTAssertEqual(first.count, 1, "前提：头一个关键帧带出一条格式")

        await fixture.send(Self.key(sps: Self.high))
        try await fixture.settle()
        let both = formats(fixture)
        XCTAssertEqual(both.count, 2, "前提：换了参数集，又带出一条格式")
        XCTAssertNotEqual(both.first, both.last, "前提：codec 串不一样")
        await assertTouches(
            fixture, ["began:0@0.25", "cancelled:0@0.25"], "页面要重建缓冲：按着的那一根取消")
    }

    /// MSE：新的 init 段 codec 串没变（页面沿用现有缓冲，画面不断）：按着的手指不动，接着拖照常转。
    func testAnInitSegmentWithTheSameCodecLeavesTheGestureAlone() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready(decoder: "mse")
        await fixture.send(Self.key(sps: Self.baseline))
        try await fixture.settle()
        try await touch(fixture, [0.25])
        await assertTouches(fixture, ["began:0@0.25"], "前提：有画面，手指按着")

        await fixture.send(Self.key(sps: Self.baseline))
        try await fixture.settle()
        try await touch(fixture, [0.3])
        try await touch(fixture, [])
        await assertTouches(
            fixture, ["began:0@0.25", "moved:0@0.3", "ended:0@0.3"], "画面没断：照常转")
    }

    /// MSE：参数集换了、codec 串没变（码流只是换了尺寸）：又带出一条格式，可页面沿用现有缓冲、画面不断——
    /// 按着的手指不动，接着拖照常转。
    func testANewInitSegmentWithTheSameCodecStringLeavesTheGestureAlone() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready(decoder: "mse")
        await fixture.send(Self.key(sps: Self.baseline))
        try await fixture.settle()
        try await touch(fixture, [0.25])
        await assertTouches(fixture, ["began:0@0.25"], "前提：有画面，手指按着")

        await fixture.send(Self.key(sps: Self.baselineOtherPicture))
        try await fixture.settle()
        let both = formats(fixture)
        XCTAssertEqual(both.count, 2, "前提：换了参数集，又带出一条格式")
        XCTAssertEqual(both.first, both.last, "前提：codec 串一样")
        try await touch(fixture, [0.3])
        try await touch(fixture, [])
        await assertTouches(
            fixture, ["began:0@0.25", "moved:0@0.3", "ended:0@0.3"], "画面没断：照常转")
    }

    /// WebCodecs：编码一直没变，一个接一个的关键帧不补发格式，按着的手指不动。
    func testKeyframesOfTheSameCodecDoNotTouchTheGesture() async throws {
        let fixture = ViewerFixture()
        try await fixture.ready()
        await fixture.send(ReviewFrames.key(100))
        try await fixture.settle()
        try await touch(fixture, [0.25])
        await fixture.send(ReviewFrames.key(100))
        await fixture.send(ReviewFrames.delta(100))
        try await fixture.settle()
        try await touch(fixture, [0.3])
        try await touch(fixture, [])
        XCTAssertEqual(formats(fixture), ["h264"])
        await assertTouches(fixture, ["began:0@0.25", "moved:0@0.3", "ended:0@0.3"], "照常转")
    }
}

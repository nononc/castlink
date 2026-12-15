import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 观众屏上没有新画面的时候（刚连上、换了解码器、收不动之后在等关键帧），它按下去的是旧图或者一片空白：
/// 这样的触摸不转给内容源——转了就是在手机上点了一下，点的是人没看见的地方。
///
/// 这一头不靠页面自觉（旧版页面、别人写的客户端都管得住）：给这位观众发出关键帧之前的触摸直接丢；画面是在
/// 手指按着的当口没的，按着的那几根当场取消（不是抬起：抬起会被当成点完了一下）；没有新画面时按下的那一下
/// 从头到尾不算，全抬起来之后的下一下才算。只拦触摸（滚轮在页面上也是折成触摸发的），`ready`、`report`、
/// `ping` 照常——跟屏出流要靠它们报窗口多大。
final class BrowserTouchesNeedAFreshPictureTests: XCTestCase {
    private typealias F = H264Fixtures

    /// 记下会话发出的消息的通道；用例从「浏览器那一头」推消息进来。
    private final class Channel: BrowserChannel, @unchecked Sendable {
        let incoming: AsyncStream<BrowserMessage>
        private let inContinuation: AsyncStream<BrowserMessage>.Continuation
        private let lock = NSLock()
        private var sent: [BrowserMessage] = []

        init() {
            (incoming, inContinuation) = AsyncStream<BrowserMessage>.makeStream()
        }

        func send(_ message: BrowserMessage) async throws { lock.withLock { sent.append(message) } }
        func push(_ json: String) { inContinuation.yield(.text(Data(json.utf8))) }
        func finishBrowser() { inContinuation.finish() }

        /// 发出去的文本消息各是哪一种。
        var textTypes: [String] {
            lock.withLock { sent }.compactMap { message in
                guard case .text(let data) = message else { return nil }
                return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["type"] as? String
            }
        }
    }

    private final class Inputs: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [InputEvent] = []
        func add(_ event: InputEvent) { lock.withLock { events.append(event) } }
        var keyframeRequests: Int { lock.withLock { events }.filter { $0 == .keyframeRequest }.count }
        /// 触摸事件，写成「相位:槽位@横坐标」。
        var touches: [String] {
            lock.withLock { events }.compactMap { event in
                guard case .touch(let touch) = event else { return nil }
                return "\(touch.phase):\(touch.pointerID)@\(touch.point.x)"
            }
        }
    }

    private final class Views: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ view: BrowserWire.ViewPixels) {
            lock.withLock { seen.append("\(view.width)x\(view.height)") }
        }
        var all: [String] { lock.withLock { seen } }
    }

    private struct Timeout: Error {}

    /// 轮询等待；超时即失败（不跳过、不挂死）。
    private static func waitUntil(
        _ what: String, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("等待超时：\(what)", file: file, line: line)
                throw Timeout()
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private struct Rig {
        let channel = Channel()
        let inputs = Inputs()
        let views = Views()
        let session: BrowserReceiverSession
        let running: Task<Void, Never>

        init() {
            let format = BrowserReceiverSession.VideoFormat(
                codec: "h264", descriptionBase64: "", width: 1920, height: 1080, fps: 30, name: "CastLink")
            let (views, inputs) = (views, inputs)
            let session = BrowserReceiverSession(
                channel: channel, format: format, videoBytes: .annexB, nowMicros: { 1_000 },
                onView: { views.add($0) })
            self.session = session
            running = Task { await session.run() }
            Task { for await event in session.inputEvents { inputs.add(event) } }
        }

        func finish() async {
            channel.finishBrowser()
            await running.value
        }

        /// 页面说「准备好了」（每换一个解码器说一次），等会话办完。
        func ready(decoder: String = "webcodecs") async throws {
            let before = inputs.keyframeRequests
            channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"v"}"#)
            let (session, inputs) = (session, inputs)
            try await BrowserTouchesNeedAFreshPictureTests.waitUntil("会话办完了「准备好了」") {
                await session.readyReceived && inputs.keyframeRequests > before
            }
        }

        /// 页面报一次触点；`xs` 是按着的各根手指的横坐标（从触点 1 起编号），空的是全抬起来了。用例随后报一次
        /// 对表，等到回话——那时这一次触点一定办完了（一条连接上的消息照先后办）。
        func touch(_ xs: [Double]) async throws {
            let points = xs.enumerated().map { #"{"id":\#($0.offset + 1),"x":\#($0.element),"y":0.5}"# }
            channel.push(#"{"type":"touches","points":[\#(points.joined(separator: ","))]}"#)
            try await handled()
        }

        /// 等会话把到此刻为止收到的消息都办完。
        func handled() async throws {
            let (session, before) = (session, await session.pongsSent)
            channel.push(#"{"type":"ping","t0":0}"#)
            try await BrowserTouchesNeedAFreshPictureTests.waitUntil("前面的消息都办完了") {
                await session.pongsSent > before
            }
        }

        /// 手机出了一个关键帧，给了这位观众：等它写到了通道上（放进发送队列不算「有新画面」）。
        func keyframe() async throws {
            try await send(F.video(F.keyframe64x48, keyframe: true))
        }

        /// 给这位观众一帧，等发送队列发空。
        func send(_ frame: MediaFrame) async throws {
            await session.send(frame)
            let session = session
            try await BrowserTouchesNeedAFreshPictureTests.waitUntil("这一帧写给了它") {
                session.pendingOutboundBytes == 0
            }
        }
    }

    /// 刚连上、关键帧还没给它：按下、拖动、抬起都不转。关键帧给了之后的下一下才转。
    func testTouchesBeforeTheViewerHasAPictureAreNotPassedOn() async throws {
        let rig = Rig()
        try await rig.ready()
        try await rig.touch([0.25])
        try await rig.touch([0.5])
        try await rig.touch([])
        XCTAssertEqual(rig.inputs.touches, [], "屏上还没有画面：按的是一片空白")

        try await rig.keyframe()
        try await rig.touch([0.75])
        try await rig.touch([])
        XCTAssertEqual(rig.inputs.touches, ["began:0@0.75", "ended:0@0.75"], "有画面了：照常转")
        await rig.finish()
    }

    /// 没有画面的时候按下的那一下，按着的当口画面来了：这一下还是不算（它按下去的时候看到的不是这幅），要全
    /// 抬起来之后再按才算。
    func testAPressThatBeganWithoutAPictureIsIgnoredUntilEveryFingerLifts() async throws {
        let rig = Rig()
        try await rig.ready()
        try await rig.touch([0.25])
        try await rig.keyframe()
        try await rig.touch([0.5])
        try await rig.touch([0.5, 0.75])
        XCTAssertEqual(rig.inputs.touches, [], "按下去的时候没有画面：拖动、加一根手指都不算")
        try await rig.touch([])
        XCTAssertEqual(rig.inputs.touches, [], "抬起也不补（没有按下过）")

        try await rig.touch([0.25])
        XCTAssertEqual(rig.inputs.touches, ["began:0@0.25"])
        try await rig.touch([])
        await rig.finish()
    }

    /// 标着关键帧、里面却只有参数集没有画面的一帧（MSE 这条路）：初始化段照发、照样写成，片段封不出来——它屏上
    /// 还是没有新画面，触摸不转。算数的是**那一幅画面**写给了它，不是这一帧带出来的随便哪一条消息；真带画面的
    /// 关键帧写给了它之后的下一下才转。
    func testAKeyframeThatCarriesNoPictureDoesNotCountAsAFreshPicture() async throws {
        let rig = Rig()
        try await rig.ready(decoder: "mse")
        try await rig.send(F.video(F.annexB([F.sps64x48, F.pps64x48]), keyframe: true))
        XCTAssertEqual(rig.channel.textTypes.filter { $0 == "format" }.count, 1, "前提：格式和初始化段发出去了")
        try await rig.touch([0.25])
        try await rig.touch([])
        XCTAssertEqual(rig.inputs.touches, [], "只有初始化段，没有画面")

        try await rig.keyframe()
        try await rig.touch([0.5])
        XCTAssertEqual(rig.inputs.touches, ["began:0@0.5"])
        try await rig.touch([])
        await rig.finish()
    }

    func testWebCodecsDoesNotAcceptTouchesOnParameterSetsEvenAfterTheyAreWritten() async throws {
        let rig = Rig()
        try await rig.ready(decoder: "webcodecs")
        let parameters = F.video(F.annexB([F.sps64x48, F.pps64x48]), keyframe: true)
        try await rig.send(parameters)
        try await rig.touch([0.25])
        try await rig.touch([])
        try await rig.touch([0.5])
        try await rig.keyframe()
        try await rig.touch([0.625])
        try await rig.touch([])
        try await rig.touch([0.75])
        try await rig.touch([])
        try await Self.waitUntil("正常画面上的点击已经送达") { rig.inputs.touches.last == "ended:0@0.75" }
        await rig.finish()
        XCTAssertEqual(rig.inputs.touches, ["began:0@0.75", "ended:0@0.75"], "只有出图后新按下的才转发")
    }

    /// 手指按着的当口页面换了解码器（重连、换了尺寸重来，又说了一次「准备好了」）：按着的那几根当场取消——不是
    /// 抬起。之后在新关键帧来之前的拖动不转；这一下全抬起来、新画面也到了之后的下一下才转。
    func testFingersDownWhenThePictureGoesAwayAreCancelledNotLifted() async throws {
        let rig = Rig()
        try await rig.ready()
        try await rig.keyframe()
        try await rig.touch([0.25, 0.75])
        XCTAssertEqual(rig.inputs.touches, ["began:0@0.25", "began:1@0.75"])

        try await rig.ready()
        let cancelled = ["began:0@0.25", "began:1@0.75", "cancelled:0@0.25", "cancelled:1@0.75"]
        XCTAssertEqual(rig.inputs.touches, cancelled, "画面没了：按着的两根取消")
        try await rig.touch([0.3, 0.8])
        try await rig.keyframe()
        try await rig.touch([0.35, 0.85])
        try await rig.touch([])
        XCTAssertEqual(rig.inputs.touches, cancelled, "那一下到抬起为止都不算")

        try await rig.touch([0.5])
        XCTAssertEqual(rig.inputs.touches, cancelled + ["began:0@0.5"])
        try await rig.touch([])
        await rig.finish()
    }

    /// 只拦触摸。没有画面的时候「准备好了」、自报里的窗口大小、对表照常办：跟屏出流要先知道窗口多大才出得了
    /// 第一幅画面，这几样被挡住就永远没有画面。
    func testReportsAndClockSyncAreStillHandledWithoutAPicture() async throws {
        let rig = Rig()
        try await rig.ready()
        rig.channel.push(#"{"type":"report","viewW":1280,"viewH":720,"dpr":1}"#)
        try await rig.handled()
        XCTAssertEqual(rig.views.all, ["1280x720"], "窗口大小照收")
        XCTAssertTrue(rig.channel.textTypes.contains("pong"), "对表照回")
        try await rig.touch([0.5])
        XCTAssertEqual(rig.inputs.touches, [])
        let ignored = await rig.session.touchesIgnored
        XCTAssertEqual(ignored, 1, "没转的触摸数着")
        await rig.finish()
    }
}

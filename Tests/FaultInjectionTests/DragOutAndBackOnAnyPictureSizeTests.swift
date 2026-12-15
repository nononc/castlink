import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 手指按下、拖出去一点又回到原地、抬起——内容源收不动（回注口卡着）的时候，排着的移动要并，可不能把这一下并成
/// 「原地按下、原地抬起」（点了一下）。「拖出去多远才算离开过原地」在回注队列（`InputBacklog`）和内容源自己那一头
/// （车载界面那条通道的手指账）得是一个口径：**照画面的像素量，超过 8 个像素才算**。
///
/// 出过的事：回注队列照归一化坐标的 1% 量，内容源那一头照 8 个像素量。拖出去 12 个像素又回来，画面宽 800、1024
/// 时队列留着拖到最远的那一下；宽 1280、1920 时 12 个像素不到 1%，队列把它并没了——同一个手势，画面大一点就成了
/// 点一下。反过来画面小的时候（高 480），抖 8 个像素也被当成离开过原地。
///
/// 台子和 `SessionPreviewTouchTests` 一套：照脚本出帧的内容源（回注口可以卡住、放开，记下回注给它的每一个事件）、
/// 谈成的画面多大由用例定的接收端。手势从预览那一头送（当场排进回注队列，不用等谁转）。
final class DragOutAndBackOnAnyPictureSizeTests: XCTestCase {
    /// 画面的几种大小：小的、常见的、大的，横的竖的都有。
    private static let sizes = [
        (800, 480), (1024, 600), (1280, 720), (1920, 1080), (3840, 2160), (720, 1280),
    ]

    private struct Rig {
        let world = FaultWorld()
        let source = ScriptedSource()
        let sink: PuppetSink
        let log = SessionLog()
        let coordinator = SessionCoordinator()
        let run: Outcome<Void>
        let (width, height): (Int, Int)

        init(width: Int, height: Int) {
            (self.width, self.height) = (width, height)
            sink = PuppetSink(width: width, height: height)
            let (source, sink, log, env, coordinator) = (source, sink, log, world.env, coordinator)
            let peer = sink.peer
            run = Outcome {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 3,
                    backoff: .milliseconds(2), onEvent: { log.record($0) })
            }
        }

        func streaming() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("开始推流") { log.count("streaming") >= 1 && sink.sessions.count >= 1 }
        }

        /// 预览送一下触摸：离 `origin`（归一化）横着 `dx`、竖着 `dy` 个像素的地方。
        func touch(
            _ phase: TouchEvent.Phase, finger: Int = 0, from origin: NormalizedPoint, dx: Int = 0, dy: Int = 0
        ) {
            let point = NormalizedPoint(
                x: origin.x + Double(dx) / Double(width), y: origin.y + Double(dy) / Double(height))
            let outcome = coordinator.previewTouch(TouchEvent(phase: phase, point: point, pointerID: finger))
            XCTAssertEqual(outcome, .delivered)
        }

        /// 回注给内容源的触摸，写成「相位 手指 横偏移,竖偏移」（偏移是离 `origin` 多少个像素）。
        func touches(from origins: [Int: NormalizedPoint]) -> [String] {
            source.inputs.compactMap { event in
                guard case .touch(let touch) = event, let origin = origins[touch.pointerID] else {
                    return nil
                }
                let dx = Int(((touch.point.x - origin.x) * Double(width)).rounded())
                let dy = Int(((touch.point.y - origin.y) * Double(height)).rounded())
                return "\(touch.phase) \(touch.pointerID) \(dx),\(dy)"
            }
        }

        func end() async {
            run.cancel()
            await source.stop()
        }
    }

    private static let centre = NormalizedPoint(x: 0.5, y: 0.5)

    /// 回注口卡着的时候：按下、拖出去 `pixels` 个像素、回到原地、抬起；放开之后内容源收到的是什么。
    private func outAndBackWhileStuck(
        width: Int, height: Int, pixels: Int, vertically: Bool
    ) async throws -> [String] {
        let rig = Rig(width: width, height: height)
        try await rig.streaming()
        let source = rig.source
        source.blockInjection()
        rig.touch(.began, from: Self.centre)
        try await waitUntil("按下的那一下卡在回注口里") { source.stuckInjectionCount == 1 }
        rig.touch(.moved, from: Self.centre, dx: vertically ? 0 : pixels, dy: vertically ? pixels : 0)
        rig.touch(.moved, from: Self.centre)
        rig.touch(.ended, from: Self.centre)
        source.releaseInjection()
        try await waitUntil("抬起到了内容源") {
            source.inputs.contains {
                guard case .touch(let touch) = $0 else { return false }
                return touch.phase == .ended
            }
        }
        let got = rig.touches(from: [0: Self.centre])
        await rig.end()
        return got
    }

    /// 拖出去 12 个像素又回来：哪一种画面大小、横着竖着，都留最远的那一下和仍按着的真实回程末点。
    func testTwelvePixelsOutAndBackIsNotMergedIntoATapOnAnyPictureSize() async throws {
        for (width, height) in Self.sizes {
            let across = try await outAndBackWhileStuck(
                width: width, height: height, pixels: 12, vertically: false)
            XCTAssertEqual(
                across, ["began 0 0,0", "moved 0 12,0", "moved 0 0,0", "ended 0 0,0"], "\(width)×\(height) 横着"
            )
            let down = try await outAndBackWhileStuck(
                width: width, height: height, pixels: 12, vertically: true)
            XCTAssertEqual(
                down, ["began 0 0,0", "moved 0 0,12", "moved 0 0,0", "ended 0 0,0"], "\(width)×\(height) 竖着")
        }
    }

    /// 门槛两边：9 个像素算离开过原地（留着），8 个像素算手指按着时的抖动（并成最新的那一下）——哪一种画面
    /// 大小都是这两个数，和内容源那一头一个口径。
    func testNinePixelsCountAsLeavingAndEightAsJitterOnAnyPictureSize() async throws {
        for (width, height) in Self.sizes {
            for vertically in [false, true] {
                let which = "\(width)×\(height) " + (vertically ? "竖着" : "横着")
                let nine = try await outAndBackWhileStuck(
                    width: width, height: height, pixels: 9, vertically: vertically)
                XCTAssertEqual(
                    nine,
                    [
                        "began 0 0,0", vertically ? "moved 0 0,9" : "moved 0 9,0", "moved 0 0,0",
                        "ended 0 0,0",
                    ],
                    "\(which)：9 个像素")
                let eight = try await outAndBackWhileStuck(
                    width: width, height: height, pixels: 8, vertically: vertically)
                XCTAssertEqual(eight, ["began 0 0,0", "moved 0 0,0", "ended 0 0,0"], "\(which)：8 个像素")
            }
        }
    }

    /// 两根手指各拖出去 12 个像素又回来、先后抬起：各留各的最远的那一下，抬起前面不排长串移动。
    func testTwoFingersEachKeepTheirFarthestPointOnAnyPictureSize() async throws {
        let origins = [0: NormalizedPoint(x: 0.3, y: 0.5), 1: NormalizedPoint(x: 0.7, y: 0.5)]
        for (width, height) in Self.sizes {
            let rig = Rig(width: width, height: height)
            try await rig.streaming()
            let source = rig.source
            source.blockInjection()
            rig.touch(.began, finger: 0, from: origins[0]!)
            try await waitUntil("头一根按下卡在回注口里") { source.stuckInjectionCount == 1 }
            rig.touch(.began, finger: 1, from: origins[1]!)
            rig.touch(.moved, finger: 0, from: origins[0]!, dx: 12)
            rig.touch(.moved, finger: 1, from: origins[1]!, dy: 12)
            rig.touch(.moved, finger: 0, from: origins[0]!)
            rig.touch(.moved, finger: 1, from: origins[1]!)
            rig.touch(.ended, finger: 0, from: origins[0]!)
            rig.touch(.ended, finger: 1, from: origins[1]!)
            source.releaseInjection()
            try await waitUntil("两根都抬起到了内容源") {
                source.inputs.filter {
                    guard case .touch(let touch) = $0 else { return false }
                    return touch.phase == .ended
                }.count == 2
            }
            XCTAssertEqual(
                rig.touches(from: origins),
                [
                    "began 0 0,0", "began 1 0,0", "moved 0 12,0", "moved 1 0,12",
                    "moved 0 0,0", "ended 0 0,0", "moved 1 0,0", "ended 1 0,0",
                ], "\(width)×\(height)")
            await rig.end()
        }
    }

    /// 内容源收得上的时候（队列是空的）一条都不并，也不另添移动。
    func testWithoutABacklogEveryMoveReachesTheSourceOnAnyPictureSize() async throws {
        for (width, height) in Self.sizes {
            let rig = Rig(width: width, height: height)
            try await rig.streaming()
            let source = rig.source
            let steps: [(TouchEvent.Phase, Int)] = [(.began, 0), (.moved, 12), (.moved, 0), (.ended, 0)]
            for (index, step) in steps.enumerated() {
                rig.touch(step.0, from: Self.centre, dx: step.1)
                try await waitUntil("第 \(index + 1) 下到了内容源") {
                    source.inputs.filter {
                        guard case .touch = $0 else { return false }
                        return true
                    }.count == index + 1
                }
            }
            XCTAssertEqual(
                rig.touches(from: [0: Self.centre]),
                ["began 0 0,0", "moved 0 12,0", "moved 0 0,0", "ended 0 0,0"], "\(width)×\(height)")
            await rig.end()
        }
    }
}

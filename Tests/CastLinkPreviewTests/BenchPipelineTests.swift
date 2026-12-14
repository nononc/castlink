import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPreview

/// `castlink-preview bench` 的「整条管道」那一段：几位进程内的观众都就绪了才开始发帧、发完等它们都收齐。
///
/// 出过的事：「都就绪了」是数向内容源要关键帧的次数数出来的——几位观众报的是同一个页面编号（`bench`），而同一个
/// 编号五秒之内只为「刚连上」要一次（`BrowserJoinAskSpacing`，产品里防的是同一个浏览器开几个标签），四位观众
/// 只数得到一次，一直等下去：`bench --frames 600` 跑完单观众那一行就不动了，要靠外面的时限掐掉。
final class BenchPipelineTests: XCTestCase {
    private func stream(_ frames: Int) -> [VideoFrame] {
        (0..<frames).map { BenchCommand.syntheticFrame(key: $0 % 60 == 0, bytes: 2_000, index: $0) }
    }

    /// 这一段跑完没有；没跑完的由用例限时，不跟着挂住。
    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<BenchCommand.Timing, any Error>?
        func set(_ value: Result<BenchCommand.Timing, any Error>) { lock.withLock { result = value } }
        var value: Result<BenchCommand.Timing, any Error>? { lock.withLock { result } }
    }

    private func run(
        decoder: String, viewers: Int, sameBrowser: Bool, frames: Int = 120
    ) async throws -> BenchCommand.Timing {
        let finished = Finished()
        let stream = stream(frames)
        let running = Task {
            do {
                finished.set(
                    .success(
                        try await BenchCommand.pipeline(
                            stream: stream, decoder: decoder, viewers: viewers, sameBrowser: sameBrowser)))
            } catch {
                finished.set(.failure(error))
            }
        }
        let deadline = Date().addingTimeInterval(20)
        while finished.value == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        guard let result = finished.value else {
            running.cancel()
            XCTFail("\(decoder) × \(viewers) 位观众：20 秒没跑完")
            throw CancellationError()
        }
        return try result.get()
    }

    /// 两种解码器、一位和四位观众，都跑得完，每位观众每一帧都收到了。四位观众各报各的页面编号（几台设备）、
    /// 报同一个编号（同一个浏览器的几个标签）都一样。
    func testEveryDecoderAndViewerCountRunsToTheEnd() async throws {
        for sameBrowser in [false, true] {
            for (decoder, viewers) in [("webcodecs", 1), ("webcodecs", 4), ("mse", 1), ("mse", 4)] {
                let timing = try await run(decoder: decoder, viewers: viewers, sameBrowser: sameBrowser)
                let which = "\(decoder) × \(viewers)" + (sameBrowser ? "（同一个页面编号）" : "")
                XCTAssertEqual(timing.delivered, Array(repeating: 120, count: viewers), which)
                XCTAssertGreaterThan(timing.bytesOut, 120 * 2_000 * viewers, which)
            }
        }
    }

    /// 等不到的时候到点失败，说得出等的是什么、现场是什么样——不一直等下去。等到了的不耽搁。
    func testWaitingGivesUpAfterItsLimitAndSaysWhatItSaw() async throws {
        let began = Date()
        do {
            try await BenchCommand.wait(upTo: 0.05, for: "mse × 4 位观众就绪") {
                false
            } otherwise: {
                "就绪了 1 位"
            }
            XCTFail("该到点失败")
        } catch let error as ToolError {
            XCTAssertTrue(error.description.contains("mse × 4 位观众就绪"), error.description)
            XCTAssertTrue(error.description.contains("就绪了 1 位"), error.description)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        try await BenchCommand.wait(upTo: 0.05, for: "已经成立的") {
            true
        } otherwise: {
            XCTFail("成立的不问现场")
            return ""
        }
    }
}

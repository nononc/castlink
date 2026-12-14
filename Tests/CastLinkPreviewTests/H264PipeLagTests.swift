import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import SystemRuntime
import XCTest

@testable import CastLinkPreview

/// `castlink-preview serve --h264 -`（读编码器的管道）：帧一帧一帧到的时候，滞后几帧出来。真的管道、真的读线程。
///
/// 字节流没有帧界，一帧要等下一帧开了头才知道它完了：滞后一帧，省不掉。早先是两帧——下一帧要整个读完（再下一帧
/// 的起始码到了）才认它开了新的一帧，没有分隔符的单片码流里第 N 帧要等第 N+2 帧开头才出来。切帧的规矩在
/// `H264AccessUnitSplitterTests`，这里核的是管道这一路真的照它走。
final class H264PipeLagTests: XCTestCase {
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [VideoFrame] = []
        private var done = false
        func add(_ frame: VideoFrame) { lock.withLock { frames.append(frame) } }
        func finish() { lock.withLock { done = true } }
        var all: [VideoFrame] { lock.withLock { frames } }
        var isFinished: Bool { lock.withLock { done } }
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private static let startCode = Data([0, 0, 0, 1])
    /// 单片的一帧，没有分隔符；头一帧带参数集、是关键帧。最后一个字节是帧的编号加一（NAL 末尾的零会被当成
    /// 补零去掉，不拿零收尾）。
    private static func frame(_ number: UInt8) -> Data {
        guard number == 0 else { return startCode + Data([0x41, 0xE0, number + 1]) }
        return startCode + Data([0x67, 0x42, 0x00, 0x1F]) + startCode + Data([0x68, 0xCE, 0x3C, 0x80])
            + startCode + Data([0x65, 0x88, number + 1])
    }

    func testFramesWrittenOneByOneComeOutOneFrameBehind() async throws {
        let pipe = Pipe()
        let source = H264StreamSource(
            input: .pipe(pipe.fileHandleForReading), fps: 30, onInput: { _ in }, onFrame: { _, _ in },
            onWarning: { _ in })
        let env = RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: PosixTransportFabric())
        let format = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
        let stream = try await source.start(prefer: format, env: env)
        let collected = Collected()
        let reading = Task {
            for await frame in stream {
                if case .video(let video) = frame { collected.add(video) }
            }
            collected.finish()
        }

        let writer = pipe.fileHandleForWriting
        try writer.write(contentsOf: Self.frame(0))
        // 只有头一帧：还不知道它完没完。
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(collected.all.count, 0, "下一帧还没开头，头一帧不该出来")
        for number in UInt8(1)...5 {
            try writer.write(contentsOf: Self.frame(number))
            // 第 number 帧一到，第 number-1 帧就出来（滞后一帧）。
            try await eventually("写了第 \(number) 帧，第 \(number - 1) 帧出来了") {
                collected.all.count == Int(number)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(collected.all.count, Int(number), "第 \(number) 帧自己要等下一帧开头")
        }
        try writer.close()
        try await eventually("管道关了：最后一帧出来，流结束") { collected.isFinished }
        let frames = collected.all
        XCTAssertEqual(frames.map(\.annexB), (UInt8(0)...5).map(Self.frame), "一帧不少，先后不变")
        XCTAssertEqual(frames.map(\.keyframe), [true, false, false, false, false, false])
        reading.cancel()
        await source.stop()
    }
}

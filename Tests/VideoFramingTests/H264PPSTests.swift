import Foundation
import XCTest

@testable import VideoFraming

/// 图像参数集读得全不全（`H264PPS`）。字节取自 x264 的输出，各档各一份。
final class H264PPSTests: XCTestCase {
    /// High 档：必需字段后面还有 8×8 变换开关、缩放矩阵开关、第二个色度偏移，然后才是结束位。
    private static let high = Data([0x68, 0xEB, 0xC3, 0xCB, 0x22, 0xC0])
    /// Main、Baseline 档：必需字段后面就是结束位。
    private static let main = Data([0x68, 0xEB, 0xC3, 0xCB, 0x20])
    private static let baseline = Data([0x68, 0xCB, 0x83, 0xCB, 0x20])

    func testACompleteParameterSetOfEachProfileIsRead() throws {
        for (name, pps) in [("high", Self.high), ("main", Self.main), ("baseline", Self.baseline)] {
            let read = try? H264PPS(pps)
            XCTAssertEqual(read?.id, 0, name)
            XCTAssertEqual(read?.sequence, 0, name)
        }
        XCTAssertEqual((try? H264PPS(Self.high))?.cabac, true)
        XCTAssertEqual((try? H264PPS(Self.baseline))?.cabac, false)
    }

    /// 扩展读到一半就没了的不是一份完整的 PPS：必需字段后面碰巧还剩一个 1，不等于扩展读得完。出过的事：
    /// 少了最后一个字节的 High 档 PPS 照样算读得出，带着它的关键帧发给了车机，解出来的画面是错的。
    func testAHighProfileParameterSetCutInsideItsExtensionIsNotRead() {
        XCTAssertNil(try? H264PPS(Data(Self.high.dropLast())))
    }

    /// 后面补着零字节的照读（结束位之后只有零）。
    func testZeroBytesAfterTheStopBitDoNotMatter() {
        XCTAssertNotNil(try? H264PPS(Self.high + Data([0, 0])))
        XCTAssertNotNil(try? H264PPS(Self.main + Data([0])))
    }
}

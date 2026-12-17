import CastLinkCore
import Foundation
import XCTest

/// 一包 PCM 里最响的样本有多大（`PCMLoudness.peak`）：麦克风的诊断拿它分「只有底噪」和「有人在说话」。
final class PCMLoudnessPeakTests: XCTestCase {
    private func pcm(_ samples: [Int16]) -> Data {
        var bytes: [UInt8] = []
        for sample in samples {
            let bits = UInt16(bitPattern: sample)
            bytes.append(UInt8(bits & 0xFF))
            bytes.append(UInt8(bits >> 8))
        }
        return Data(bytes)
    }

    func testThePeakIsTheLargestMagnitudeOnEitherSide() {
        XCTAssertEqual(PCMLoudness.peak(of: Data()), 0)
        XCTAssertEqual(PCMLoudness.peak(of: pcm([0, 0, 0])), 0)
        XCTAssertEqual(PCMLoudness.peak(of: pcm([3, -7, 5])), 7)
        XCTAssertEqual(PCMLoudness.peak(of: pcm([100, -2000, 1999])), 2000)
        XCTAssertEqual(PCMLoudness.peak(of: pcm([Int16.max])), 32767)
        XCTAssertEqual(PCMLoudness.peak(of: pcm([Int16.min])), 32768, "最负的那个样本不溢出")
    }

    /// 末尾落单的一个字节按它自己的大小算，和三档的那个读法一样。
    func testAStrayLastByteCountsAsItsOwnSize() {
        XCTAssertEqual(PCMLoudness.peak(of: pcm([2]) + Data([9])), 9)
        XCTAssertEqual(PCMLoudness.peak(of: Data([200])), 200)
    }

    /// 「够得上人声」的门槛比「有信号」高得多：底噪过得了后一个，过不了前一个。
    func testTheSpeechThresholdIsFarAboveTheNoiseFloorThreshold() {
        XCTAssertEqual(PCMLoudness.speechPeak, 1024)
        XCTAssertGreaterThan(PCMLoudness.speechPeak, PCMLoudness.faintPeak * 100)
        let hum = pcm([200, -200, 150])
        XCTAssertEqual(PCMLoudness.of(hum), .audible, "底噪也算「有信号」")
        XCTAssertLessThan(PCMLoudness.peak(of: hum), PCMLoudness.speechPeak)
    }
}

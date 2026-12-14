#if canImport(AVFoundation) && canImport(CoreMedia)
import AVFoundation
import CastLinkPorts
import CoreMedia
import Foundation
import XCTest

@testable import AppleMedia

/// 一帧该送、可送不成（建不出格式描述、建不出样本）：显示这一头要说得出来（`.lostReference`），不能和「静默
/// 跳过」一个说法。
///
/// 出过的事：这两种都答 `.skipped`——和「只有参数集的那一条」「本来就在等关键帧的增量帧」一个样。可这两种之后
/// 到下一个关键帧之间的都接不上，屏上停着之前的那一幅；界面照 `.skipped` 什么都不做，照着旧的一幅照样许操作，
/// 也没有人去要关键帧。
///
/// 真的 CoreMedia 不会听话地失败，所以把建格式、建样本的那两下换成假的（`SampleBufferMaking`）。
@MainActor
final class SampleBufferVideoDisplayLostReferenceTests: XCTestCase {
    private final class FakeLayer {
        var events: [String] = []
    }

    /// 建格式、建样本各能不能成，由用例拨。
    private final class Making {
        var formatFails = false
        var sampleFails = false
    }

    private func display(_ fake: FakeLayer, _ making: Making) -> SampleBufferVideoDisplay {
        let surface = SampleBufferDisplaySurface(
            hasFailed: { false }, requiresFlush: { false }, isReadyForMore: { true },
            flush: { fake.events.append("flush") }, flushAndRemoveImage: { fake.events.append("clear") },
            enqueue: { _ in fake.events.append("enqueue") })
        let live = SampleBufferMaking.live
        return SampleBufferVideoDisplay(
            layer: AVSampleBufferDisplayLayer(), surface: surface,
            making: SampleBufferMaking(
                format: { making.formatFails ? nil : live.format($0, $1) },
                sample: { making.sampleFails ? nil : live.sample($0, $1) }))
    }

    // 真实 libx265 1920×1080 的参数集（同 `SampleBufferVideoDisplayRecoveryTests`），后面跟一个假的切片。
    private var parameterSets: Data {
        let vps = hex("40010c01ffff022000000300900000030000030078928090")
        let sps = hex("420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04")
        let pps = hex("4401c172b46240")
        let start = Data([0x00, 0x00, 0x00, 0x01])
        return start + vps + start + sps + start + pps
    }

    private var keyframe: VideoFrame {
        VideoFrame(
            codec: .h265,
            annexB: parameterSets + Data([0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF, 0x05, 0x06, 0x07]),
            ptsNanos: 1_000_000, keyframe: true)
    }

    /// 带着**另一份**参数集的关键帧（多一条不一样的图像参数集）：参数集变了，显示这一头要重建格式描述。
    private var keyframeWithOtherParameterSets: VideoFrame {
        let start = Data([0x00, 0x00, 0x00, 0x01])
        let other = start + hex("4401c172b46241")
        let slice = start + Data([0x26, 0x01, 0xAF, 0x05, 0x06, 0x07])
        return VideoFrame(
            codec: .h265, annexB: parameterSets + other + slice, ptsNanos: 3_000_000, keyframe: true)
    }

    /// 只有参数集、没有画面的那一条。
    private var configuration: VideoFrame {
        VideoFrame(codec: .h265, annexB: parameterSets, ptsNanos: 0, keyframe: false)
    }

    private var delta: VideoFrame {
        VideoFrame(
            codec: .h265, annexB: Data([0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xD0, 0x05, 0x06, 0x07]),
            ptsNanos: 2_000_000, keyframe: false)
    }

    private func hex(_ text: String) -> Data {
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// 屏上已经有画面了，来了一个换了参数集的关键帧、它的格式描述建不出来：说「接不上了」。之后的增量帧是
    /// 静默跳过（已经说过了）；格式建得出来的下一个关键帧照常送。参数集没变的关键帧不重建格式，照常送。
    func testAKeyframeWhoseFormatCannotBeBuiltSaysTheReferenceIsLost() {
        let (fake, making) = (FakeLayer(), Making())
        let display = display(fake, making)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(display.enqueue(delta), .enqueued)

        making.formatFails = true
        XCTAssertEqual(display.enqueue(keyframe), .enqueued, "参数集没变：用的是原来那一份格式，不重建")
        fake.events = ["enqueue", "enqueue"]
        XCTAssertEqual(display.enqueue(keyframeWithOtherParameterSets), .lostReference)
        XCTAssertEqual(display.enqueue(delta), .skipped, "已经说过了：之后等关键帧的是静默跳过")
        XCTAssertEqual(fake.events, ["enqueue", "enqueue"], "没有再送进去什么")

        making.formatFails = false
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(display.enqueue(delta), .enqueued)
    }

    /// 头一个关键帧的格式描述就建不出来（屏上还什么都没有）：一样说「接不上了」——上层据此去要关键帧、要了
    /// 几回还不成就停手，不是一直悄悄地等。
    func testAFirstKeyframeWhoseFormatCannotBeBuiltIsNotSkippedQuietly() {
        let (fake, making) = (FakeLayer(), Making())
        let display = display(fake, making)
        making.formatFails = true
        XCTAssertEqual(display.enqueue(keyframe), .lostReference)
        XCTAssertEqual(display.enqueue(keyframe), .lostReference, "每一个建不出来的关键帧都说")
        XCTAssertEqual(fake.events, [])
        making.formatFails = false
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
    }

    /// 样本建不出来的那一帧（关键帧、增量帧都一样）：说「接不上了」，之后等关键帧。
    func testAFrameWhoseSampleCannotBeBuiltSaysTheReferenceIsLost() {
        let (fake, making) = (FakeLayer(), Making())
        let display = display(fake, making)
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)

        making.sampleFails = true
        XCTAssertEqual(display.enqueue(delta), .lostReference)
        making.sampleFails = false
        XCTAssertEqual(display.enqueue(delta), .skipped, "参考链断了：增量帧不送")
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)

        making.sampleFails = true
        XCTAssertEqual(display.enqueue(keyframe), .lostReference, "关键帧的样本建不出来也一样")
        XCTAssertEqual(fake.events, ["enqueue", "enqueue"])
    }

    /// 只有参数集的那一条、头一个关键帧来之前的增量帧：屏上的画面没有落后，照旧是静默跳过；它们之后的增量帧
    /// 照常送（参考链没断）。
    func testUnitsThatCarryNoPictureOrComeBeforeTheFirstKeyframeAreStillSkippedQuietly() {
        let (fake, making) = (FakeLayer(), Making())
        let display = display(fake, making)
        XCTAssertEqual(display.enqueue(delta), .skipped, "还没有关键帧：等着")
        XCTAssertEqual(display.enqueue(configuration), .skipped, "只有参数集：没有可送的")
        XCTAssertEqual(display.enqueue(keyframe), .enqueued)
        XCTAssertEqual(display.enqueue(configuration), .skipped)
        XCTAssertEqual(display.enqueue(delta), .enqueued, "中间夹着一条只有参数集的：参考链没断")
        XCTAssertEqual(fake.events, ["enqueue", "enqueue"])
    }
}
#endif

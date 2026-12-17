#if canImport(SwiftUI) && canImport(AppKit)
import AppKit
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI
import XCTest

@testable import CastLinkAppUI

@MainActor
final class HomeSoundLayoutTests: XCTestCase {
    /// 320 点手机左右各留 16 点，状态卡宽 288；声音一行实际还要扣掉卡内的两侧各 19 点。
    /// 同一组视频数字，插入三路声音和车麦不应再撑高卡片。
    func testAudioChannelsAndMicrophoneStayOnOneRowAtOrdinarySizes() {
        let lanes = AudioFrame.Lane.allCases.map {
            LiveStats.AudioLane(
                lane: $0, encoding: .pcm, sampleRate: 44_100, channels: 2, flowing: true, level: .audible)
        }
        for copy in [CastCopy.chineseSimplified, .english] {
            for width in [CGFloat(288), 358] {
                func height(_ audio: LiveStats.Audio) -> CGFloat {
                    var readout = HomeReadout()
                    readout.receive(
                        LiveStats(video: .init(bitsPerSecond: 0, framesPerSecond: 0), audio: audio))
                    let card = HomeMetrics(
                        readout: CastPresentation(copy: copy).homeReadout(readout), copy: copy
                    )
                    .frame(width: width)
                    return NSHostingView(rootView: card).fittingSize.height
                }
                let reference = height(.init(state: .idle))
                XCTAssertGreaterThan(reference, 0)
                for mic in [
                    MicrophoneUplink.on(sampleRate: 16_000), .noData, .receiverHasNone,
                    .receiving(sampleRate: 48_000, level: .audible, delivery: .written),
                    .receiving(sampleRate: 48_000, level: .audible, delivery: .failed),
                ] {
                    let measured = height(.init(state: .playing, lanes: lanes, microphone: mic))
                    XCTAssertEqual(measured, reference, accuracy: 1, "\(copy.carAudio) \(width) \(mic)")
                }
            }
        }
    }

    // 渲染真实声音行，只看亮起的像素。三个通道共用同一采样率、同一句文字，图标必须非空且各不相同。
    private func rendered(
        _ lanes: [AudioFrame.Lane], level: PCMLoudness = .audible, mic: MicrophoneUplink? = nil,
        size: DynamicTypeSize = .large, copy: CastCopy = .chineseSimplified
    ) throws -> (height: Int, green: Set<Int>) {
        let channels = lanes.map {
            LiveStats.AudioLane(
                lane: $0, encoding: .pcm, sampleRate: 48_000, channels: 2, flowing: true, level: level)
        }
        var readout = HomeReadout()
        readout.receive(
            LiveStats(
                video: .init(bitsPerSecond: 0, framesPerSecond: 0),
                audio: .init(state: .playing, lanes: channels, microphone: mic)))
        let row = HomeAudioRow(
            readout: CastPresentation(copy: copy).homeReadout(readout), title: copy.carAudio
        )
        .padding(.horizontal, 19).frame(width: 288)
        .environment(\.dynamicTypeSize, size)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: row)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 576)
        let pixels = NSBitmapImageRep(cgImage: image)
        var green = Set<Int>()
        for y in 0..<image.height {
            for x in 0..<image.width {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                    color.alphaComponent > 0.4
                else { continue }
                if color.greenComponent - color.redComponent > 0.3 {
                    green.insert(y * image.width + x)
                }
            }
        }
        XCTAssertTrue(green.allSatisfy { (36..<540).contains($0 % image.width) }, "图标不能占到卡片边距")
        return (image.height, green)
    }

    func testEveryChannelDrawsItsOwnIconAndSilentDataDoesNotLightUp() throws {
        let shapes = try AudioFrame.Lane.allCases.map { try rendered([$0]).green }
        XCTAssertTrue(shapes.allSatisfy { $0.count > 30 })
        XCTAssertEqual(Set(shapes).count, 3)
        let quiet = try rendered([.main], level: .zero, mic: .on(sampleRate: 16_000))
        XCTAssertTrue(quiet.green.isEmpty)
        let mic = MicrophoneUplink.receiving(sampleRate: 16_000, level: .audible, delivery: .received)
        XCTAssertGreaterThan(try rendered([.main], level: .zero, mic: mic).green.count, 30)
    }

    func testAccessibilitySizesKeepAllTheIconsAndGiveTheWarningRoom() throws {
        let mic = MicrophoneUplink.receiving(sampleRate: 16_000, level: .audible, delivery: .failed)
        for copy in [CastCopy.chineseSimplified, .english] {
            let normal = try rendered(AudioFrame.Lane.allCases, mic: mic, copy: copy)
            let large = try rendered(AudioFrame.Lane.allCases, mic: mic, size: .accessibility5, copy: copy)
            XCTAssertEqual(normal.height, 122)
            XCTAssertGreaterThan(large.height, normal.height)
            XCTAssertGreaterThan(large.green.count, 100)
        }
    }
}
#endif

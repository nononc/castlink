#if canImport(SwiftUI)
import CoreGraphics
import SwiftUI
import XCTest

@testable import CastLinkAppUI

/// 真渲染 SwiftUI 的资源查找与分层，不只检查仓库里有没有同名 PNG。
@MainActor
final class CastArtworkInAppTests: XCTestCase {
    private func pixels(_ view: some View, _ scheme: ColorScheme) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.frame(width: 280).environment(\.colorScheme, scheme))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 560)
        XCTAssertEqual(image.height, 198)
        var output = [UInt8](repeating: 0, count: 560 * 198 * 4)
        try output.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(
                CGContext(
                    data: bytes.baseAddress, width: 560, height: 198, bitsPerComponent: 8,
                    bytesPerRow: 560 * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 560, height: 198))
        }
        return output
    }

    func testBothAppearancesHaveArtworkAndTransparentEdges() throws {
        for (day, night) in [
            (try pixels(WelcomeArtwork(), .light), try pixels(WelcomeArtwork(), .dark)),
            (try pixels(SignalDrawing(), .light), try pixels(SignalDrawing(), .dark)),
        ] {
            XCTAssertFalse(day.elementsEqual(night), "日夜两套插画应能区分")
            for image in [day, night] {
                XCTAssertEqual(image[3], 0)
                XCTAssertGreaterThan(image[(99 * 560 + 320) * 4 + 3], 245)
            }
        }
    }

    func testOnlyThePhoneWavesAndCarMoveAndTheAnimationReturnsToRest() throws {
        for scheme in [ColorScheme.light, .dark] {
            let rest = try pixels(SignalDrawing(), scheme)
            func changed(_ seconds: Double, in range: Range<Int>) throws -> Int {
                let frame = try pixels(SignalDrawing(seconds: seconds), scheme)
                var count = 0
                for row in 0..<198 {
                    for column in range {
                        let offset = (row * 560 + column) * 4
                        let pixel = offset..<(offset + 4)
                        if rest[pixel] != frame[pixel] { count += 1 }
                    }
                }
                return count
            }
            XCTAssertGreaterThan(try changed(0.27, in: 58..<154), 100)
            XCTAssertGreaterThan(try changed(0.38, in: 164..<196), 50)
            XCTAssertGreaterThan(try changed(0.55, in: 196..<220), 50)
            XCTAssertGreaterThan(try changed(0.72, in: 220..<260), 50)
            XCTAssertGreaterThan(try changed(0.96, in: 300..<455), 100)
            XCTAssertEqual(try changed(0.27, in: 280..<560), 0)
            XCTAssertEqual(try changed(1.4, in: 0..<560), 0)
        }
    }
}
#endif

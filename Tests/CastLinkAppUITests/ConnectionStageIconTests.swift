#if canImport(SwiftUI)
import CastLinkPresentation
import CoreGraphics
import SwiftUI
import XCTest

@testable import CastLinkAppUI

@MainActor
final class ConnectionStageIconTests: XCTestCase {
    private func pixels(_ step: HomeDeck.Stage.Step, phase: Double? = nil) throws -> [UInt8] {
        let icon = ConnectionStageSymbol(step: step, phase: phase).foregroundStyle(.white)
        let renderer = ImageRenderer(content: icon)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 56)
        XCTAssertEqual(image.height, 56)
        var values = [UInt8](repeating: 0, count: 56 * 56)
        try values.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(
                CGContext(
                    data: buffer.baseAddress, width: 56, height: 56, bitsPerComponent: 8, bytesPerRow: 56,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 56, height: 56))
        }
        return values
    }

    func testAllThreeIconsMoveWithoutChangingTheirFootprintOrFlashingAtTheLoopBoundary() throws {
        for step in [HomeDeck.Stage.Step.joinHotspot, .findCar, .waitForPicture] {
            let early = try pixels(step, phase: 0.25)
            let late = try pixels(step, phase: 0.75)
            for frame in [try pixels(step), early, late] {
                XCTAssertGreaterThan(frame.filter { $0 > 32 }.count, 50, "\(step)")
            }
            XCTAssertGreaterThan(zip(early, late).filter { abs(Int($0) - Int($1)) > 20 }.count, 20, "\(step)")
            XCTAssertTrue(try pixels(step, phase: 0).elementsEqual(pixels(step, phase: 1)), "\(step)")
        }
    }

    func testTheScanStaysInsideTheScreenAndLeavesTheCastingArrowAlone() throws {
        let still = try pixels(.waitForPicture)
        for phase in [0.25, 0.5, 0.75] {
            let frame = try pixels(.waitForPicture, phase: phase)
            let changes = frame.indices.filter { frame[$0] != still[$0] }
            XCTAssertFalse(changes.isEmpty)
            XCTAssertTrue(changes.allSatisfy { (12...43).contains($0 % 56) && (12...29).contains($0 / 56) })
        }
    }
}
#endif

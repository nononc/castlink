#if canImport(SwiftUI) && canImport(AppKit)
import AppKit
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI
import XCTest

@testable import CastLinkAppUI

/// 实时三行里一行的值放不下的时候：在两段之间折行，不截尾巴。
///
/// 原来平常字号下值只给一行、最多缩到七成、还放不下就从尾巴截——传输那一行的丢帧、积压正排在尾巴上。横放、
/// 正在投、有预览时列表挤在预览左边那一栏里，那一格很窄（原型里量到过：英文、1.35 倍字号要 317 像素，只有 212）。
///
/// 这里把那一格的视图真的排一遍（在 Mac 上托管，量它排出来多高）：给它一个放不下的宽度，排出来的要比一行高
/// ——折行了；宽度够的时候还是一行。Mac 上的字号和手机上不一样，量的是「放不下时折不折」，不是具体哪一档字号
/// 在哪一台手机上放不放得下。
@MainActor
final class LiveStatsValueLayoutTests: XCTestCase {
    /// 传输那一行，英文：「1,234 frames sent · 85 dropped · 420 ms queued」。
    private var transport: LiveStatsLines.Line {
        let stats = LiveStats(
            video: LiveStats.Video(bitsPerSecond: 3_240_000, framesPerSecond: 29.6, width: 1904, height: 672),
            transport: LiveStats.Transport(
                framesSent: 1234, framesDropped: 85, queueClears: 2, backlog: .milliseconds(420)),
            audio: LiveStats.Audio(state: .idle, lanes: []), viewers: nil)
        return CastPresentation(copy: .english).liveStatsLines(stats).lines[1]
    }

    /// 那一格的值在这么宽的地方排出来多大。
    private func size(of line: LiveStatsLines.Line, width: CGFloat) -> CGSize {
        let view = LiveStatsValue(line: line)
            .font(.footnote.monospacedDigit())
            .frame(width: width, alignment: .leading)
        return NSHostingView(rootView: view).fittingSize
    }

    func testAValueTooWideForItsCellWrapsBetweenPartsInsteadOfBeingCutOff() {
        let line = transport
        XCTAssertEqual(line.value, "1,234 frames sent · 85 dropped · 420 ms queued", "前提")
        let roomy = size(of: line, width: 2000)
        XCTAssertGreaterThan(roomy.height, 0)

        // 一行要多宽：给它足够的地方、不限宽，排出来的宽度。
        let ideal = NSHostingView(
            rootView: Text(line.value).font(.footnote.monospacedDigit()).lineLimit(1).fixedSize()
        ).fittingSize.width
        XCTAssertGreaterThan(ideal, 100, "前提：量得到一行要多宽")

        // 只给六成的宽度（缩到七成也放不下）：折成两行以上，不是还一行。
        let tight = size(of: line, width: ideal * 0.6)
        XCTAssertGreaterThanOrEqual(
            tight.height, roomy.height * 1.8, "放不下：应折行（排出来 \(tight.height)，一行是 \(roomy.height)）")
        // 再窄（每一段都得自己占一行）：三段三行，不截。
        let narrow = size(of: line, width: ideal * 0.42)
        XCTAssertGreaterThanOrEqual(narrow.height, roomy.height * 2.7, "三段各一行")
    }

    func testAValueThatFitsStaysOnOneLine() {
        let line = transport
        let ideal = NSHostingView(
            rootView: Text(line.value).font(.footnote.monospacedDigit()).lineLimit(1).fixedSize()
        ).fittingSize
        let fits = size(of: line, width: ideal.width + 24)
        XCTAssertEqual(fits.height, ideal.height, accuracy: 1, "放得下：还是一行")
    }
}
#endif

import Foundation
import XCTest

/// 实时三行里一行的值（`LiveStatsValue`，在 AppUI 里，Linux 上编不到）怎么排的：一行放得下就一行，放不下就在两段
/// 之间折行，不缩字、不截尾巴。排出来的样子在 Mac 上有用例真的排一遍（`LiveStatsValueLayoutTests`）；这里钉住
/// 写法，Linux 的门禁上改坏了也看得见。
final class LiveStatsValueWiringTests: XCTestCase {
    func testTheValueWrapsBetweenPartsWhenItDoesNotFitAndIsNeverTruncated() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/HomeView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(raw.range(of: "struct LiveStatsValue: View {"))
        let end = try XCTUnwrap(raw.range(of: "static func toned(", range: start.upperBound..<raw.endIndex))
        let code = raw[start.upperBound..<end.lowerBound]
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertTrue(code.contains("ViewThatFits(in: .horizontal) {"), "平常字号：一行放得下才用一行的那一种")
        XCTAssertTrue(code.contains("Text(Self.toned(line, wraps: false)).lineLimit(1)"))
        XCTAssertTrue(code.contains("Text(Self.toned(line, wraps: true))"), "放不下、辅助字号：断行只落在两段之间")
        XCTAssertTrue(code.contains(".fixedSize(horizontal: false, vertical: true)"), "要几行给几行")
        XCTAssertFalse(code.contains("truncationMode"), "不截尾巴")
        XCTAssertFalse(code.contains("minimumScaleFactor"), "不缩字")
        XCTAssertEqual(code.components(separatedBy: ".lineLimit(").count - 1, 1, "只有一行的那一种限行数")
    }
}

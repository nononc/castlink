import Foundation
import XCTest

/// 手机预览（`LivePreviewView`，在 AppUI 里、只在 iOS 上编得到）里显示层的桥（`DisplayBridge`）是视图用
/// `@StateObject` 持着的。桥和桥手里的显示（`SampleBufferVideoDisplay`）**存着的**闭包不能抓着视图：视图的值里
/// 就有桥，抓了是一个环——视图撤掉之后桥、显示层连同它的解码会话都放不掉，预览每重建一回漏一份。
///
/// 机制在 Mac 上拿真的 SwiftUI 核过：对象存着一个抓了视图值的闭包，视图撤掉之后对象还在；不存就放掉了。这一页
/// 在 Linux 和 Mac 的测试里都编不到，这里钉住写法：系统通知「显示层要先清一下」的那一声由桥自己接（只弱抓桥）、
/// 公布成一个次数，视图盯着这个次数办事。
final class LivePreviewOwnershipWiringTests: XCTestCase {
    func testNothingTheDisplayBridgeStoresCapturesTheView() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Sources/AppUI/Views/LivePreviewView.swift")
        let raw = try String(contentsOf: file, encoding: .utf8)
        let code = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }
            .joined(separator: "\n")

        XCTAssertTrue(
            code.contains("onFlushedOnNotice: { [weak self] in self?.flushesOnNotice &+= 1 }"),
            "显示存着的那个回调是桥自己给的，只弱抓桥")
        XCTAssertTrue(code.contains("@Published private(set) var flushesOnNotice = 0"), "桥把这件事公布成次数")
        XCTAssertTrue(code.contains(".onChange(of: bridge.flushesOnNotice)"), "视图盯着次数办")
        XCTAssertEqual(
            code.components(separatedBy: "SampleBufferVideoDisplay(").count - 1, 1, "显示只在桥里造这一处")
        XCTAssertFalse(code.contains("let onFlushedOnNotice"), "视图不把自己的闭包交给桥去存")
        XCTAssertFalse(code.contains("onFlushedOnNotice: onFlushedOnNotice"), "视图不把自己的闭包交给桥去存")
    }
}

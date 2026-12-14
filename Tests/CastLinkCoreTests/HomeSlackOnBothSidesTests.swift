import XCTest

@testable import CarPlayLoopback
@testable import CastLinkCore

/// 「手指离按下的地方多远才算离开过原地」有两处在量：回注队列（`InputBacklog`，内容源收不动时并排着的移动）
/// 和车载界面那条事件通道的手指账（`TouchContactTable`，通道写不动时并排着的报告）。两处得是同一个数、同一种
/// 量法（照画面的像素，横竖各自量）——不然同一个手势排过队和没排过队意思不一样。
final class HomeSlackOnBothSidesTests: XCTestCase {
    func testTheInputQueueAndTheTouchTableUseTheSameSlack() {
        XCTAssertEqual(InputBacklog.homeSlackPixels, TouchContactTable.homeSlack)
    }
}

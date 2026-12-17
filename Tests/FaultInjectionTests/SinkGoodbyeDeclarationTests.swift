import BrowserReceiver
import CarLifeSink
import CastLinkCore
import EasyConnSink
import Simulation
import XCTest

/// 手机的网络马上要断一下的时候（内容源让手机重新连一次 Wi‑Fi），哪种接收端要先正常收场
/// （`ProjectionSink.wantsGoodbyeBeforeLinkLoss`）。答错的后果都在真机上见过：
/// - 亿连车机答「不要」：它收不到告别，握着旧会话自己数满 10 秒，14.7 秒才出画面；
/// - 车机浏览器答「要」：接收页被踢掉一次，还显示「这一次投屏没能开始，请在手机上再点一次」。
final class SinkGoodbyeDeclarationTests: XCTestCase {
    func testOnlyTheReceiverThatHoldsOnToAStaleSessionAsksForAGoodbye() {
        XCTAssertTrue(EasyConnReverseSink().wantsGoodbyeBeforeLinkLoss, "亿连车机：要")
        let browser = BrowserReceiverSink(makeListener: { _ in InMemoryBrowserListener() })
        XCTAssertFalse(browser.wantsGoodbyeBeforeLinkLoss, "车机浏览器：不要，页面自己会重连")
        XCTAssertFalse(CarLifeSink().wantsGoodbyeBeforeLinkLoss, "CarLife：没有量过，先按默认不动")
        // 亿连的这一项构造时关得掉：只给调试用（看不先收场的话会话自己撑不撑得过断网的那一下）。
        XCTAssertFalse(EasyConnReverseSink(goodbyeBeforeLinkLoss: false).wantsGoodbyeBeforeLinkLoss)
    }

    /// 哪种接收端录得了它那头的麦克风（`ProjectionSink.recordsMicrophone`）：只有亿连。答错的后果：录不了的答
    /// 「录得了」，设置里「通话和 Siri 使用车机」开着（默认）时车载界面会答应手机「有麦克风」，可没有人录得出
    /// 声音——Siri 听不到，通话对方听不到。
    func testOnlyTheReceiverThatCanRecordSaysItRecordsAMicrophone() {
        XCTAssertTrue(EasyConnReverseSink().recordsMicrophone, "亿连车机：请得动它录")
        let browser = BrowserReceiverSink(makeListener: { _ in InMemoryBrowserListener() })
        XCTAssertFalse(browser.recordsMicrophone, "车机浏览器：接收页没有往回送声音的路")
        XCTAssertFalse(CarLifeSink().recordsMicrophone, "CarLife：没接麦克风")
    }
}

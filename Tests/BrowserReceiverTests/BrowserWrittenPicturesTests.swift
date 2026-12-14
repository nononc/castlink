import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 观众名下的「已发送」数的是**写成了**的画面，不是发送任务从队里取走的。
///
/// 原来在取走的那一刻就记「已发送」。往一条已经坏了的连接上写的那一幅——写失败了，随后连接被关掉——照样
/// 记成已发送，「没给它的」里没有它。现在写成了（发送任务回来取下一条）才算已发送，写失败的算没给它的；
/// 正写着的那一幅两边都还不算。
final class BrowserWrittenPicturesTests: XCTestCase {
    private func picture(_ marker: UInt8) -> BrowserMessage { .binary(Data(repeating: marker, count: 8)) }

    /// 取走了、还没写完：不算已发送。回来取下一条（上一条写成了）才算。
    func testAPictureIsCountedAsSentOnlyOnceItsWriteReturned() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(picture(1), droppable: true, picture: true)
        outbox.enqueue(picture(2), droppable: true, picture: true)
        let first = await outbox.next()
        XCTAssertEqual(first, picture(1))
        XCTAssertEqual(outbox.flow, BrowserOutbox.Flow(), "正写着的那一幅：还不算已发送")

        let second = await outbox.next()
        XCTAssertEqual(second, picture(2))
        XCTAssertEqual(outbox.flow, BrowserOutbox.Flow(picturesSent: 1), "上一幅写成了；这一幅正写着")
        outbox.close()
    }

    /// 写失败的那一幅：不算已发送，算没给它的。
    func testAPictureWhoseWriteFailedIsNotSentButDropped() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(picture(1), droppable: true, picture: true)
        outbox.enqueue(picture(2), droppable: true, picture: true)
        _ = await outbox.next()
        _ = await outbox.next()
        outbox.sendFailed()
        outbox.close()
        XCTAssertEqual(outbox.flow, BrowserOutbox.Flow(picturesSent: 1, picturesDropped: 1))
    }

    /// 不是画面的（声音、控制消息）写成、写失败都不动这两个数。
    func testOtherMessagesAreNotPictures() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(.text(Data("hello".utf8)), droppable: false)
        outbox.enqueue(picture(9), droppable: true)
        _ = await outbox.next()
        _ = await outbox.next()
        outbox.sendFailed()
        outbox.close()
        XCTAssertEqual(outbox.flow, BrowserOutbox.Flow())
    }

    /// 正写着的时候这一次投屏收场了（队列关了）：那一幅写没写成说不准，两边都不算。
    func testAPictureInFlightWhenTheCastEndsIsNeither() async throws {
        let outbox = BrowserOutbox()
        outbox.enqueue(picture(1), droppable: true, picture: true)
        _ = await outbox.next()
        outbox.close()
        XCTAssertEqual(outbox.flow, BrowserOutbox.Flow())
    }
}

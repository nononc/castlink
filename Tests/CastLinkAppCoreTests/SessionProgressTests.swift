import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkAppCore

final class SessionProgressTests: XCTestCase {
    private let sink = SinkID("easyconn.reverse")
    private let format = NegotiatedFormat(
        width: 1904, height: 672, fps: 30, videoCodec: .h264, hasAudio: false)

    private func car(_ address: String = "192.168.43.77") -> DiscoveredPeer {
        DiscoveredPeer(id: "\(address):10930", name: "车机", sinkID: sink, identity: "HU-1")
    }

    private func streaming() -> SessionProgress {
        var progress = SessionProgress(peer: car())
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        return progress
    }

    func testFirstConnectionWalksThroughThePhases() {
        var progress = SessionProgress(peer: car())
        XCTAssertEqual(progress.phase, .connecting)
        XCTAssertFalse(progress.isPastHandshake)

        progress.apply(.connecting(peer: car(), attempt: 0))
        XCTAssertEqual(progress.phase, .connecting)
        progress.apply(.connected(format))
        XCTAssertEqual(progress.phase, .starting(format))
        XCTAssertTrue(progress.isPastHandshake, "连上之后出的错属于媒体阶段")
        XCTAssertFalse(progress.hasStreamed)

        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertTrue(progress.hasStreamed)
        XCTAssertEqual(progress.reconnects, 0, "首连不算重连")
    }

    // MARK: 启动之后画面才来的内容源

    /// 车载界面的源：启动调用返回时手机的系统还没连过来。编排器报了「出画面」也还只是「等第一帧」，
    /// 第一帧画面到手才算正在出画面。
    func testASourceWhosePicturesComeLaterIsStartingUntilItsFirstPicture() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .starting(format), "内容源起来了，画面还没有")
        XCTAssertFalse(progress.hasStreamed)
        XCTAssertTrue(progress.isPastHandshake)

        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertTrue(progress.hasStreamed)
        XCTAssertEqual(progress.reconnects, 0, "首连不算重连")

        progress.pictureArrived()
        XCTAssertEqual(progress.reconnects, 0, "只有第一帧算数")
    }

    /// 两条消息谁先到都一样：画面先记下，等编排器报「出画面」。
    func testAPictureThatArrivesBeforeTheSessionSaysItIsStreamingIsRemembered() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .starting(format), "编排器还没报出画面")
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
    }

    /// 等第一帧的时候断了：是重连，不是出画面；迟到的那一帧不能把断着的会话说成正在出画面。
    func testAnInterruptionWhileWaitingForTheFirstPictureIsNotStreaming() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        progress.apply(.interrupted(TransportError.closed))
        let lost = CastFailure(stage: .media, reason: .connectionLost, detail: "TransportError.closed")
        XCTAssertEqual(progress.phase, .reconnecting(attempt: 1, cause: lost))

        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .reconnecting(attempt: 1, cause: lost), "会话断着")
        XCTAssertFalse(progress.hasStreamed)

        progress.apply(.connecting(peer: car(), attempt: 1))
        progress.apply(.connected(format))
        XCTAssertEqual(progress.phase, .starting(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format), "画面早就有了，接上就是出画面")
        XCTAssertEqual(progress.reconnects, 0, "这是第一次出画面，不算重连")
    }

    /// 等第一帧的时候断了、重连上了，画面还是没来：接着等。
    func testReconnectingBeforeAnyPictureKeepsWaitingForIt() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        progress.apply(.interrupted(TransportError.closed))
        progress.apply(.connecting(peer: car(), attempt: 1))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .starting(format))
        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .streaming(format))
    }

    /// 等第一帧的时候断了、重连上了，画面赶在新会话报「出画面」之前到：先记下，等它报。
    /// （上一条会话报过的「出画面」不能算到新会话头上。）
    func testAPictureArrivingRightAfterAReconnectWaitsForTheNewSessionToSayItIsStreaming() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        // 网络闪了一下：没有「中断」，直接重连。
        progress.apply(.connecting(peer: car(), attempt: 1))
        progress.apply(.connected(format))
        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .starting(format), "新会话还没报出画面")
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.reconnects, 0)
    }

    /// 出过画面之后的重连不用再等一帧：内容源一直在出。
    func testReconnectsAfterTheFirstPictureStreamRightAway() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        progress.pictureArrived()
        progress.apply(.interrupted(TransportError.closed))
        progress.apply(.connecting(peer: car(), attempt: 1))
        progress.apply(.connected(format))
        XCTAssertEqual(progress.phase, .starting(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.reconnects, 1)
    }

    /// 等第一帧的时候接收端换了格式：等的那一步跟着换，第一帧到了用的是新格式。
    func testAFormatChangeWhileWaitingForTheFirstPictureIsKept() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        let wider = NegotiatedFormat(width: 2400, height: 900, fps: 30, videoCodec: .h264, hasAudio: false)
        progress.formatChanged(wider)
        XCTAssertEqual(progress.phase, .starting(wider))
        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .streaming(wider))
    }

    /// 等第一帧的时候网络断了：等网络，不是出画面。
    func testLosingTheLinkWhileWaitingForTheFirstPictureWaitsForTheLink() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        progress.apply(.waitingForLink)
        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .waitingForLink)
    }

    /// 别的内容源照旧：编排器报「出画面」就是出画面，多报一声「第一帧到了」也不改变什么。
    func testSourcesThatDoNotDeclareItStreamAsSoonAsTheSessionSaysSo() {
        var progress = streaming()
        XCTAssertEqual(progress.phase, .streaming(format))
        progress.pictureArrived()
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.reconnects, 0)
    }

    func testInterruptionThenReconnectCountsOnce() {
        var progress = streaming()
        progress.apply(.interrupted(TransportError.closed))
        let lost = CastFailure(stage: .media, reason: .connectionLost, detail: "TransportError.closed")
        XCTAssertEqual(progress.phase, .reconnecting(attempt: 1, cause: lost))
        XCTAssertTrue(progress.isPastHandshake, "出过画面之后的错都算媒体阶段")

        progress.apply(.connecting(peer: car(), attempt: 1))
        XCTAssertEqual(progress.phase, .reconnecting(attempt: 1, cause: lost))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.reconnects, 1)
    }

    /// 重连时连不上：尝试次数往上数，原因换成最近一次的。
    func testFailedReconnectAttemptsCountUpAndShowTheLatestCause() {
        var progress = streaming()
        progress.apply(.interrupted(TransportError.closed))
        progress.apply(.connecting(peer: car(), attempt: 1))
        progress.apply(.interrupted(TransportError.refused))
        let refused = CastFailure(
            stage: .media, reason: .receiverUnreachable, detail: "TransportError.refused")
        XCTAssertEqual(progress.phase, .reconnecting(attempt: 2, cause: refused))
        progress.apply(.connecting(peer: car(), attempt: 2))
        XCTAssertEqual(progress.phase, .reconnecting(attempt: 2, cause: refused))
        progress.apply(.interrupted(TransportError.timedOut))
        guard case .reconnecting(let attempt, let cause) = progress.phase else { return XCTFail("应在重连") }
        XCTAssertEqual(attempt, 3)
        XCTAssertEqual(cause.reason, .receiverNotResponding)
        XCTAssertEqual(progress.reconnects, 0, "还没接上，不算数")
    }

    /// 失败之后重连连上了、第一帧还没到，链路又掉了：链路回来之后再连，界面上不再带着那个早就过去的原因
    /// （那一次失败已经连回来过了）。
    func testACauseDoesNotOutliveTheReconnectThatFollowedIt() {
        var progress = SessionProgress(peer: car(), waitsForFirstPicture: true)
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.apply(.streaming)
        progress.apply(.interrupted(TransportError.closed))
        progress.apply(.connecting(peer: car(), attempt: 1))
        guard case .reconnecting = progress.phase else { return XCTFail("正在重连，带着原因") }
        progress.apply(.connected(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .starting(format), "连上了，还在等第一帧")

        progress.apply(.waitingForLink)
        progress.apply(.connecting(peer: car(), attempt: 1))
        XCTAssertEqual(progress.phase, .connecting, "不再说那个已经过去的原因")
        progress.apply(.interrupted(TransportError.refused))
        guard case .reconnecting(_, let cause) = progress.phase else { return XCTFail("新的失败照常带原因") }
        XCTAssertEqual(cause.reason, .receiverUnreachable)
    }

    func testReconnectFollowsThePeerToItsNewAddress() {
        var progress = streaming()
        progress.apply(.interrupted(TransportError.closed))
        progress.apply(.connecting(peer: car("192.168.43.91"), attempt: 1))
        XCTAssertEqual(progress.peer.id, "192.168.43.91:10930")
    }

    func testLinkLossIsShownAsWaitingNotAsFailure() {
        var progress = streaming()
        progress.apply(.waitingForLink)
        XCTAssertEqual(progress.phase, .waitingForLink)
        // 链路恢复后的重连没有失败原因可报，接上之前继续显示在等。
        progress.apply(.connecting(peer: car(), attempt: 0))
        XCTAssertEqual(progress.phase, .waitingForLink)
        progress.apply(.connected(format))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.reconnects, 1)
    }

    func testWaitingForLinkBeforeTheFirstConnection() {
        var progress = SessionProgress(peer: car())
        progress.apply(.waitingForLink)
        XCTAssertEqual(progress.phase, .waitingForLink)
        progress.apply(.connecting(peer: car(), attempt: 0))
        XCTAssertEqual(progress.phase, .connecting)
    }

    func testRenegotiatedFormatAfterReconnectIsReported() {
        var progress = streaming()
        progress.apply(.interrupted(TransportError.closed))
        progress.apply(.connecting(peer: car(), attempt: 1))
        let smaller = NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
        progress.apply(.connected(smaller))
        XCTAssertEqual(progress.phase, .starting(smaller))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(smaller))
    }

    // MARK: 接收端在会话中途改了格式

    private let wide = NegotiatedFormat(width: 2336, height: 816, fps: 30, videoCodec: .h264, hasAudio: false)

    /// 出着画面的时候改：当场换成新格式，别的都不动（不算重连，接收端还是那一台）。
    func testAFormatChangeWhileStreamingShowsAtOnce() {
        var progress = streaming()
        progress.formatChanged(wide)
        XCTAssertEqual(progress.phase, .streaming(wide))
        XCTAssertEqual(progress.reconnects, 0)
        XCTAssertTrue(progress.hasStreamed)
        XCTAssertEqual(progress.peer, car())
    }

    /// 连上了、还在等第一帧的时候改：出画面时报的是新格式。
    func testAFormatChangeBeforeTheFirstPictureIsKept() {
        var progress = SessionProgress(peer: car())
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.formatChanged(wide)
        XCTAssertEqual(progress.phase, .starting(wide))
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(wide))
    }

    /// 那条会话已经没了（正在重连、等链路、还没连上）才到的通知：不动。下一次连上时带的才是新会话的格式，
    /// 迟到的通知不该把旧会话的格式写回来。
    func testALateFormatChangeDoesNotTouchASessionThatIsGone() {
        var reconnecting = streaming()
        reconnecting.apply(.interrupted(TransportError.closed))
        let before = reconnecting
        reconnecting.formatChanged(wide)
        XCTAssertEqual(reconnecting, before, "正在重连：整个进度一点没变")
        reconnecting.apply(.connecting(peer: car(), attempt: 1))
        reconnecting.apply(.connected(format))
        reconnecting.apply(.streaming)
        XCTAssertEqual(reconnecting.phase, .streaming(format), "新会话谈成的是原来的格式，就报原来的")

        var waiting = streaming()
        waiting.apply(.waitingForLink)
        waiting.formatChanged(wide)
        XCTAssertEqual(waiting.phase, .waitingForLink)

        var connecting = SessionProgress(peer: car())
        connecting.formatChanged(wide)
        XCTAssertEqual(connecting.phase, .connecting)
        connecting.apply(.streaming)
        XCTAssertEqual(connecting.phase, .connecting, "没连上过：没有格式可报")
    }

    /// 「出画面」只接在「已连上」后面才算数：重复来一次，不当成又重连上了一回。
    func testARepeatedStreamingEventIsNotCountedAsAReconnect() {
        var progress = streaming()
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.reconnects, 0)
    }

    func testStreamingBeforeConnectedIsIgnored() {
        var progress = SessionProgress(peer: car())
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .connecting)
        XCTAssertFalse(progress.hasStreamed)
    }

    // MARK: 车机在不在投屏页面

    /// 出着画面时车机切到别的界面、正在恢复画面、回来：照报来的记；阶段和重连次数都不动。
    func testPresenceFollowsWhatTheCoordinatorReportsWhileConnected() {
        var progress = streaming()
        XCTAssertEqual(progress.presence, .presenting, "没报过就是在显示")
        for presence in [SinkPresence.away, .recovering, .away, .presenting, .recovering] {
            progress.presenceChanged(presence)
            XCTAssertEqual(progress.presence, presence)
            XCTAssertEqual(progress.phase, .streaming(format), "连接还在：阶段照旧是出着画面")
            XCTAssertEqual(progress.reconnects, 0)
        }
    }

    /// 刚连上、第一帧还没出的时候车机就切走了：也记；随后「出画面」不把它抹掉。
    func testPresenceIsKeptAcrossTheFirstPicture() {
        var progress = SessionProgress(peer: car())
        progress.apply(.connecting(peer: car(), attempt: 0))
        progress.apply(.connected(format))
        progress.presenceChanged(.away)
        XCTAssertEqual(progress.presence, .away)
        progress.apply(.streaming)
        XCTAssertEqual(progress.phase, .streaming(format))
        XCTAssertEqual(progress.presence, .away, "同一条会话往下走，不归回去")
    }

    /// 会话没了（中断、等链路）或者新建了一条（开始连、连上了）：都从「在显示」重新算起。
    func testPresenceStartsOverWhenTheSessionIsGoneOrReplaced() {
        let events: [(String, SessionEvent)] = [
            ("中断", .interrupted(TransportError.closed)), ("等链路", .waitingForLink),
            ("开始连", .connecting(peer: car(), attempt: 1)), ("连上了", .connected(format)),
        ]
        for (what, event) in events {
            for presence in [SinkPresence.away, .recovering] {
                var progress = streaming()
                progress.presenceChanged(presence)
                progress.apply(event)
                XCTAssertEqual(progress.presence, .presenting, "\(what)（之前是 \(presence)）")
            }
        }
    }

    /// 没连着的时候（还没连上、正在重连、等链路）迟到的「不在显示」不记：那条会话已经没了。
    func testALatePresenceReportDoesNotTouchASessionThatIsGone() {
        var connecting = SessionProgress(peer: car())
        var reconnecting = streaming()
        reconnecting.apply(.interrupted(TransportError.closed))
        var waiting = streaming()
        waiting.apply(.waitingForLink)
        for presence in [SinkPresence.away, .recovering] {
            connecting.presenceChanged(presence)
            reconnecting.presenceChanged(presence)
            waiting.presenceChanged(presence)
            XCTAssertEqual(connecting.presence, .presenting)
            XCTAssertEqual(reconnecting.presence, .presenting)
            XCTAssertEqual(waiting.presence, .presenting)
        }
        XCTAssertEqual(connecting.phase, .connecting, "阶段不受影响")
    }

    // MARK: 重连去试的那一行没有编号

    /// 这一次投屏认定了是哪一台（它自己宣告的，或者试连到之后照握手里报的认下的）；重连时去试的是它原来那个
    /// 地址，报上来的是没有编号的那一行。认定的那一台不因此变回一行没名没姓的地址：编号、名字留着，地址照
    /// 去试的那一个。带着编号来的（它换了地址宣告出来、别的协议的）照来的算。
    func testReconnectingToARowWithoutAnIdentityKeepsWhoTheCastIsFor() {
        let row = DiscoveredPeer(
            id: "192.168.43.1:10930", name: "192.168.43.1", sinkID: sink, origin: .probed)
        var probed = SessionProgress(peer: row)
        probed.apply(.connecting(peer: row, attempt: 0))
        probed.identified(as: "HU-MINE", name: "我的车")
        probed.apply(.connected(format))
        probed.apply(.streaming)
        XCTAssertEqual(probed.peer.identity, "HU-MINE")

        probed.apply(.interrupted(TransportError.closed))
        probed.apply(.connecting(peer: row, attempt: 1))
        XCTAssertEqual(probed.peer.identity, "HU-MINE", "重连的当中还是认定的那一台")
        XCTAssertEqual(probed.peer.name, "我的车")
        XCTAssertEqual(probed.peer.id, row.id)
        if case .reconnecting = probed.phase {} else { XCTFail("阶段照常：正在重连，是 \(probed.phase)") }

        // 它自己宣告的那一台，重连时清单里它那儿是一行没有编号的：同样留着。
        var announced = streaming()
        announced.apply(.interrupted(TransportError.closed))
        let unnamedAtItsAddress = DiscoveredPeer(
            id: car().id, name: "192.168.43.77", sinkID: sink, origin: .probed)
        announced.apply(.connecting(peer: unnamedAtItsAddress, attempt: 1))
        XCTAssertEqual(announced.peer.identity, "HU-1")
        XCTAssertEqual(announced.peer.name, "车机")

        // 带着编号来的照来的算：换了地址的同一台、编号不同的另一台都是。
        let moved = car("192.168.43.91")
        announced.apply(.connecting(peer: moved, attempt: 2))
        XCTAssertEqual(announced.peer, moved)
        let other = DiscoveredPeer(id: car().id, name: "另一台", sinkID: sink, identity: "HU-2")
        announced.apply(.connecting(peer: other, attempt: 3))
        XCTAssertEqual(announced.peer, other)

        // 头一次连接、还没认定是谁的照旧：来的是什么就是什么。
        var fresh = SessionProgress(peer: row)
        fresh.apply(.connecting(peer: row, attempt: 0))
        XCTAssertEqual(fresh.peer, row)
    }
}

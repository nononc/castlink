import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 诊断页跟的是点进来的那台车和那一遍投屏。名字、当前列表行、记录在文件里的序号都不稳定。
final class CastHistoryTargetTests: XCTestCase {
    private let ui = CastPresentation(copy: .chineseSimplified)
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func car(
        _ identity: String?, at address: String = "192.0.2.1:5", name: String = "我的车",
        sink: String = "easyconn.reverse"
    ) -> DiscoveredPeer {
        DiscoveredPeer(id: address, name: name, sinkID: SinkID(sink), identity: identity)
    }

    private func records(_ peer: DiscoveredPeer, _ number: Int, at offset: TimeInterval)
        -> [DiagnosticsRecord]
    {
        var start = DiagnosticsRecord(time: epoch + offset, process: .app, kind: .note)
        start.note = .init(
            topic: "cast.start",
            fields: [
                .init(name: "n", value: String(number)), .init(name: "sink", value: peer.sinkID.raw),
                .init(name: "peer", value: peer.id),
            ])
        var live = DiagnosticsRecord(time: epoch + offset + 0.1, process: .app, kind: .sessionStarted)
        live.session = .init(peer: DiagnosticsRecorder.peer(peer), source: "demo", launch: "inApp")
        return [start, live]
    }

    func testSameNameIsNeverEnoughToAttachAnotherCarsLog() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let first = car("first")
        let other = car("other", at: "192.0.2.2:5")
        snapshot.session?.peer = other
        let entry = try XCTUnwrap(ui.castHistory(records(other, 2, at: 1), now: epoch + 2).first)
        for listed in [true, false] {
            let page = ui.castDetail(
                snapshot, history: entry, receiver: ReceiverRow(peer: first, isLastUsed: false),
                receiverIsListed: listed)
            XCTAssertNil(page.history)
            XCTAssertTrue(page.numbers.isEmpty)
        }
        await world.controller.stopCasting()
        await world.controller.stopDiscovery()
    }

    func testHistoryFollowsAnIdentityAcrossRenamesAndMovesButNotAnotherSink() throws {
        let first = car("stable")
        let target = CastHistoryTarget(peer: first)
        let moved = car("stable", at: "192.0.2.3:5", name: "新车名")
        let log =
            records(moved, 7, at: 1) + records(car("stable", sink: "carlife"), 8, at: 2)
            + records(car("other"), 9, at: 3)
        for copy in [CastCopy.chineseSimplified, .english] {
            let result = CastPresentation(copy: copy).historyEntry(in: log, target: target, now: epoch + 4)
            XCTAssertEqual(result?.detail.started, epoch + 1)
            XCTAssertEqual(result?.title, moved.name)
        }
    }

    func testAnUnidentifiedRowCannotStandInForAnIdentifiedHistory() {
        let unidentified = car(nil)
        let log = records(unidentified, 1, at: 1)
        XCTAssertNil(ui.historyEntry(in: log, target: .init(peer: car("A")), now: epoch))
        XCTAssertNotNil(ui.historyEntry(in: log, target: .init(peer: unidentified), now: epoch))
        let elsewhere = car(nil, at: "192.0.2.2:5")
        XCTAssertNil(ui.historyEntry(in: log, target: .init(peer: elsewhere), now: epoch))
        XCTAssertNil(
            ui.historyEntry(in: records(car("A"), 1, at: 1), target: .init(peer: unidentified), now: epoch))
    }

    func testAProvisionalStartAcquiresOnlyTheIdentityConfirmedDuringThatCast() {
        let actual = car("A")
        let log =
            records(car(nil, at: "bluetooth"), 1, at: 1)
            + records(actual, 1, at: 2).suffix(1)
        XCTAssertNotNil(ui.historyEntry(in: log, target: .init(peer: actual), now: epoch))
        XCTAssertNil(ui.historyEntry(in: log, target: .init(peer: car("B")), now: epoch))
    }

    func testPinnedRecordDoesNotJumpToAnotherTripOrFallBackAfterClear() throws {
        let peer = car("A")
        let first = records(peer, 3, at: 1)
        let second = records(peer, 4, at: 3)
        var target = CastHistoryTarget(peer: peer, number: 3)
        let entry = try XCTUnwrap(ui.historyEntry(in: first + second, target: target, now: epoch + 5))
        XCTAssertEqual(entry.detail.started, epoch + 1)
        target.pin(entry)
        XCTAssertEqual(ui.historyEntry(in: first + second, target: target, now: epoch + 5), entry)
        XCTAssertNil(ui.historyEntry(in: second, target: target, now: epoch + 5))
        XCTAssertNil(ui.historyEntry(in: [], target: target, now: epoch + 5))
        XCTAssertNil(ui.historyEntry(in: records(peer, 3, at: 6), target: target, now: epoch + 7))
    }

    func testAReusedNumberDoesNotPickUpThePreviousLaunch() {
        let peer = car("A")
        let launch = DiagnosticsRecord(time: epoch + 5, process: .app, kind: .launched)
        let earlier = records(peer, 1, at: 1) + [launch]
        let target = CastHistoryTarget(peer: peer, number: 1)
        XCTAssertNil(ui.historyEntry(in: earlier, target: target, now: epoch + 6))
        let two = earlier + records(peer, 1, at: 10)
        XCTAssertEqual(ui.historyEntry(in: two, target: target, now: epoch + 11)?.detail.started, epoch + 10)
    }

    func testAnAmbiguousStartTimeDoesNotExportSomeOtherRecord() {
        let log = records(car("A"), 3, at: 1) + records(car("B"), 4, at: 1)
        XCTAssertTrue(ui.castExport(log, startedAt: epoch + 1).isEmpty)
    }

    func testLiveReadingsFollowAMovedPeerOnlyForTheSameCast() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        var session = try XCTUnwrap(snapshot.session)
        let n = try XCTUnwrap(session.castNumber)
        let expected = CastHistoryTarget(peer: session.peer, number: n)
        XCTAssertFalse(expected.follows(nil))
        XCTAssertTrue(expected.follows(session))
        XCTAssertTrue(CastHistoryTarget(peer: nil, number: n).follows(session))
        XCTAssertFalse(CastHistoryTarget(peer: session.peer).follows(session))
        session.peer = car(session.peer.identity, at: "192.0.2.99:5")
        XCTAssertTrue(expected.follows(session))
        session.castNumber = n + 1
        XCTAssertFalse(expected.follows(session))
        session.castNumber = n
        session.peer = car("another", at: session.peer.id)
        XCTAssertFalse(expected.follows(session))
        await world.controller.stopCasting()
        await world.controller.stopDiscovery()
    }

    func testAnIdleDetailCanUseOnlyTheSelectedHistoryEvenIfTheDisplayNameChanged() async throws {
        let world = try await DemoWorld.freeze(at: .firstLaunch)
        let snapshot = await world.controller.snapshot
        let old = try XCTUnwrap(ui.castHistory(records(car("A"), 1, at: 2), now: epoch + 5).first)
        let renamed = ReceiverRow(peer: car("A", name: "新名称"), isLastUsed: true)
        let own = ui.castDetail(snapshot, history: old, receiver: renamed, receiverIsListed: false)
        XCTAssertEqual(own.history?.started, old.detail.started)
        let unbound = ui.castDetail(snapshot, history: old)
        XCTAssertEqual(unbound.status, old.detail.summary)
        XCTAssertEqual(ui.castDetail(snapshot, history: nil).title, ui.copy.recentCasts)
        await world.controller.stopDiscovery()
    }

    func testMissingIdentityConflictsAndRejectedPinsStayUnbound() throws {
        var target = CastHistoryTarget(peer: car("A"))
        let wrong = try XCTUnwrap(ui.castHistory(records(car("B"), 1, at: 2), now: epoch + 5).first)
        target.pin(wrong)
        XCTAssertNil(target.started)
        let incomplete = Array(records(car("A"), 2, at: 4).prefix(1))
        XCTAssertNil(ui.historyEntry(in: incomplete, target: target, now: epoch + 6))
        XCTAssertNotNil(ui.historyEntry(in: incomplete, target: .init(peer: nil), now: epoch + 6))
    }
}

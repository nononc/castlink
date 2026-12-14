import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import Foundation
import XCTest

@testable import CastLinkPresentation

/// 从首页一行点进去的那一页详情，一直是点的那一台的：那一台下线了、换了地址、地址被别的车占了，这一页的那一句、
/// 按钮、名下的设置说的都还是它（不在了就照「不在」说），不跟着换成正在投的另一台。
///
/// 出过的事：甲在投，打开乙那一页（「开始投屏」灰着），乙撤了宣告——那一页认不出乙了，改说正在投的那一次，灰着的
/// 开始变成了点得了的「停止投屏」，停的是甲。
final class DetailsBelongToTheTappedCarTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let other = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "另一台车", sinkID: easyConn, identity: "HU-OTHER")
    private static let otherMoved = DiscoveredPeer(
        id: "192.168.43.60:10930", name: "另一台车", sinkID: easyConn, identity: "HU-OTHER")
    private static let third = DiscoveredPeer(
        id: other.id, name: "第三台车", sinkID: easyConn, identity: "HU-THIRD")

    /// 那一页上的几样，照 `CastDetailView` 的取法问展示层。
    private struct Page: Equatable {
        var title: String
        var status: String?
        var action: CastHomeRow.Action?
        var canAct: Bool
        /// 「开始投屏」投的是哪个地址；没有可投的为 nil。
        var castsTo: String?
        /// 名下那几组设置（车机热点、屏幕 DPI、自动连接）读写的是哪一台的。
        var settingsOf: String?
    }

    private func page(openedFor tapped: DiscoveredPeer, _ snapshot: CastSnapshot) -> Page {
        let opened = chinese.receiverDetails(openedFor: tapped, in: snapshot)
        let receiver = opened.hostsTheCast ? nil : opened.row
        let detail = chinese.castDetail(
            snapshot, history: nil, receiver: receiver, receiverIsListed: opened.isListed)
        let owner = receiver ?? opened.row
        let settings = chinese.settingsCar(about: owner, in: snapshot)
        return Page(
            title: detail.title, status: detail.status, action: detail.action, canAct: detail.canAct,
            castsTo: detail.action == .start ? receiver?.peer.id : nil,
            settingsOf: settings.map { CastPresentation.wifiKey(for: $0.peer) })
    }

    /// 甲在投，清单里还有乙。
    private func castingWithAnotherCarListed() async throws -> (
        snapshot: CastSnapshot, casting: DiscoveredPeer
    ) {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let casting = try XCTUnwrap(snapshot.session?.peer)
        XCTAssertNotNil(casting.identity, "前提：正在投的那一台有编号")
        snapshot.receivers.apply(.appeared(Self.other), from: Self.easyConn)
        return (snapshot, casting)
    }

    private var otherKey: String { CastPresentation.wifiKey(for: Self.other) }

    /// 乙那一页：乙撤了宣告，说的还是乙——没在投、没有按钮，设置还是乙名下的；不变成「停止投屏」。
    func testThePageOfACarThatWentOfflineStaysItsOwnWhileAnotherCarIsBeingCast() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        XCTAssertEqual(
            page(openedFor: Self.other, snapshot),
            Page(
                title: "另一台车", status: "未在投屏", action: .start, canAct: false, castsTo: Self.other.id,
                settingsOf: otherKey), "前提：乙在清单里，甲在投：开始灰着")

        snapshot.receivers.apply(.disappeared(id: Self.other.id), from: Self.easyConn)
        XCTAssertEqual(
            page(openedFor: Self.other, snapshot),
            Page(
                title: "另一台车", status: "未在投屏", action: nil, canAct: true, castsTo: nil,
                settingsOf: otherKey), "乙不在了：这一页还是乙的，没有可点的开始，更不是停止")
    }

    /// 乙换了地址：这一页跟着乙，开始投的是它现在的地址。
    func testThePageFollowsItsCarToANewAddress() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        snapshot.receivers.apply(.disappeared(id: Self.other.id), from: Self.easyConn)
        snapshot.receivers.apply(.appeared(Self.otherMoved), from: Self.easyConn)
        snapshot.session = nil
        XCTAssertEqual(
            page(openedFor: Self.other, snapshot),
            Page(
                title: "另一台车", status: "未在投屏", action: .start, canAct: true,
                castsTo: Self.otherMoved.id, settingsOf: otherKey))
    }

    /// 乙原来的地址上换成了丙（编号不同）：这一页不变成丙的——乙照不在说，设置还是乙名下的。
    func testAnotherCarAtTheSameAddressDoesNotTakeOverThePage() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        snapshot.receivers.apply(.updated(Self.third), from: Self.easyConn)
        XCTAssertEqual(
            snapshot.receivers.rows.filter { $0.peer.id == Self.other.id }.map(\.peer), [Self.third])
        snapshot.session = nil
        XCTAssertEqual(
            page(openedFor: Self.other, snapshot),
            Page(
                title: "另一台车", status: "未在投屏", action: nil, canAct: true, castsTo: nil,
                settingsOf: otherKey), "丙占了那个地址：这一页还是乙的，不给投丙的开始")
    }

    /// 清单里记着乙和丙。乙不在，它原来的地址上宣告着的是丙：车机表里丙那一项挂着那个地址上的那一行。
    private func withAnotherRememberedCarAtTheAddress(_ snapshot: inout CastSnapshot) {
        snapshot.receivers.apply(.updated(Self.third), from: Self.easyConn)
        let thirdKey = CastPresentation.wifiKey(for: Self.third)
        snapshot.cars = [
            CarEntry(
                id: otherKey, name: Self.other.name, sinkID: Self.easyConn, remembered: true,
                settingsKey: otherKey, phoneIsOnItsNetwork: false),
            CarEntry(
                id: thirdKey, name: Self.third.name, sinkID: Self.easyConn, remembered: true,
                found: .network, receiver: ReceiverRow(peer: Self.third, isLastUsed: false),
                settingsKey: thirdKey, phoneIsOnItsNetwork: true),
        ]
    }

    /// 乙那一页带着乙的编号。乙原来的地址上现在是清单里记着的另一台（丙）：这一页名下的设置、「自动连接」
    /// 和「删除此车机」认的还是乙的键。出过：照那个地址上挂着的那一台认成了丙——在乙的页面上点删除，删的
    /// 是丙；改的热点、DPI、自动连接也是丙的。
    func testManagementOnThePageStaysWithItsCarWhenARememberedCarTookItsAddress() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        snapshot.session = nil
        withAnotherRememberedCarAtTheAddress(&snapshot)

        let opened = chinese.receiverDetails(openedFor: Self.other, in: snapshot)
        XCTAssertFalse(opened.isListed, "前提：乙不在清单里，那个地址上是丙")
        XCTAssertEqual(page(openedFor: Self.other, snapshot).settingsOf, otherKey, "热点、DPI 读写的是乙名下的")
        let management = try XCTUnwrap(chinese.carManagement(about: opened.row, in: snapshot))
        XCTAssertEqual(management.receiverKey, otherKey, "「自动连接」「删除此车机」认的是乙的键")
        XCTAssertEqual(management.carName, Self.other.name)
        XCTAssertTrue(management.canDelete, "乙没在投：删得了")
    }

    /// 同上，丙正在那个地址上投着：乙那一页还是乙的，「删除此车机」不因为丙在投就灰掉、也不指向丙。
    func testManagementOnThePageStaysWithItsCarWhileAnotherCarIsCastAtItsOldAddress() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        snapshot.session?.peer = Self.third
        withAnotherRememberedCarAtTheAddress(&snapshot)
        snapshot.cars[1].activity = .session(.presentNetwork)

        let opened = chinese.receiverDetails(openedFor: Self.other, in: snapshot)
        XCTAssertEqual(page(openedFor: Self.other, snapshot).settingsOf, otherKey)
        let management = try XCTUnwrap(chinese.carManagement(about: opened.row, in: snapshot))
        XCTAssertEqual(management.receiverKey, otherKey)
        XCTAssertEqual(management.carName, Self.other.name)
        XCTAssertTrue(management.canDelete, "投着的是丙，不是乙")
    }

    /// 那一行自己没有编号（试连到的），控制器在握手里认出了它是清单里的哪一台：照认出的那一台给——这条路
    /// 照旧。
    func testARowWithoutANumberIsStillManagedAsTheCarTheControllerRecognised() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        let unnamed = DiscoveredPeer(
            id: Self.third.id, name: "192.168.43.1", sinkID: Self.easyConn, origin: .probed)
        snapshot.receivers.apply(.updated(unnamed), from: Self.easyConn)
        snapshot.session?.peer = Self.third
        let thirdKey = CastPresentation.wifiKey(for: Self.third)
        snapshot.cars = [
            CarEntry(
                id: thirdKey, name: Self.third.name, sinkID: Self.easyConn, remembered: true,
                found: .network, receiver: ReceiverRow(peer: unnamed, isLastUsed: false),
                settingsKey: thirdKey, phoneIsOnItsNetwork: true, activity: .session(.presentNetwork))
        ]
        let row = ReceiverRow(peer: unnamed, isLastUsed: false)
        XCTAssertEqual(
            chinese.settingsCar(about: row, in: snapshot).map { CastPresentation.wifiKey(for: $0.peer) },
            thirdKey)
        XCTAssertEqual(chinese.carManagement(about: row, in: snapshot)?.receiverKey, thirdKey)
        snapshot.session = nil
        snapshot.cars[0].activity = .none
        XCTAssertEqual(
            chinese.carManagement(about: row, in: snapshot)?.receiverKey, thirdKey,
            "没在投了：清单里那一台还挂着这一行，照它")
    }

    /// 甲自己那一页：甲撤了宣告（实车连上两三秒就撤），那一页还是说这一次投屏，照样能停。
    func testThePageOfTheCarBeingCastCanStillStopItAfterTheCarLeavesTheList() async throws {
        var (snapshot, casting) = try await castingWithAnotherCarListed()
        let before = page(openedFor: casting, snapshot)
        XCTAssertEqual(before.action, .stop)

        snapshot.receivers.apply(.disappeared(id: casting.id), from: Self.easyConn)
        XCTAssertNil(snapshot.receivers.rows.first { $0.peer.id == casting.id }, "前提：甲不在清单里了")
        let after = page(openedFor: casting, snapshot)
        XCTAssertEqual(after.action, .stop, "正在投的那一台自己撤了宣告：仍然可以停止")
        XCTAssertEqual(after.title, before.title)
        XCTAssertEqual(after.status, before.status)
        XCTAssertEqual(after.settingsOf, CastPresentation.wifiKey(for: casting))
    }

    /// 没有编号的一台（手填地址的）：按地址认。不在了照不在说；那个地址上又有了，就是它。
    func testACarWithoutANumberIsFollowedByItsAddress() async throws {
        var (snapshot, _) = try await castingWithAnotherCarListed()
        let manual = DiscoveredPeer(id: "192.168.43.9:10930", name: "192.168.43.9", sinkID: Self.easyConn)
        snapshot.receivers.apply(.appeared(manual), from: Self.easyConn)
        XCTAssertEqual(page(openedFor: manual, snapshot).action, .start)

        snapshot.receivers.apply(.disappeared(id: manual.id), from: Self.easyConn)
        let gone = page(openedFor: manual, snapshot)
        XCTAssertNil(gone.action, "不在了：不变成停止另一台")
        XCTAssertEqual(gone.title, "192.168.43.9")

        snapshot.receivers.apply(.appeared(manual), from: Self.easyConn)
        XCTAssertEqual(page(openedFor: manual, snapshot).castsTo, manual.id)
    }

    /// 界面那一层照这里取：`CastDetailView`、它下面的「连接诊断」不再自己按地址到清单里找点进来的那一行。
    func testTheDetailViewsAskThePresentationWhoTheyAreAbout() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/CastDetailView.swift"),
            encoding: .utf8)
        XCTAssertFalse(source.contains("$0.peer.id == id"), "不按地址到清单里找：那个地址上可能已经是别的车")
        XCTAssertTrue(source.contains("receiverDetails(openedFor:"))
    }
}

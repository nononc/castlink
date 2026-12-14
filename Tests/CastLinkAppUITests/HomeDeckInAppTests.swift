#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Foundation
import Simulation
import SwiftUI
import XCTest

@testable import CastLinkAppUI

/// 从视图用的那张卡发起动作，验证详情、投屏和停止各自的去向。
@MainActor
final class HomeDeckInAppTests: XCTestCase {
    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private func wait(_ what: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw TimedOut(description: what) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func deck(_ model: CastViewModel) -> HomeDeck {
        let home = model.castHome
        return model.presentation.homeDeck(
            home, cars: model.carsAtHome(home), snapshot: model.snapshot, savedWiFi: model.carWiFiSummaries)
    }

    /// 390 点的手机，主卡外边距和内容各留 16 点。车名、插画和预览均使用真实视图的排版结果。
    func testTheMainCardKeepsItsHeightDuringConnectionCastingAndRecovery() async throws {
        for scene in [DemoScene.carNearby, .connecting, .casting] {
            let world = try await DemoWorld.freeze(at: scene)
            var snapshot = await world.controller.snapshot
            for restoring in scene == .casting ? [false, true] : [false] {
                if restoring { snapshot.session?.sourceActivity = SourceActivity(isRecallingPhone: true) }
                let model = CastViewModel(
                    controller: world.controller, initial: snapshot, copy: .chineseSimplified)
                let card = try XCTUnwrap(deck(model).featured)
                XCTAssertEqual(card.showsRecovery, restoring)
                let preview = card.showsMedia || card.showsRecovery ? model.castHome.preview : nil
                let view = HomeCarCard(model: model, card: card, featured: true, preview: preview)
                    .padding(.horizontal, CastLayout.gutter)
                    .frame(width: 390 - CastLayout.gutter * 2)
                    .dynamicTypeSize(.large)
                for scheme in [ColorScheme.light, .dark] {
                    let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
                    renderer.scale = 2
                    let image = try XCTUnwrap(renderer.cgImage)
                    XCTAssertEqual(image.width, 358 * 2)
                    XCTAssertEqual(Double(image.height) / 2, 292, accuracy: 1, "\(scene), \(restoring)")
                }
            }
            await world.controller.stopCasting()
        }
    }

    func testNarrowScreenAndAccessibilityUseExtraHeightInsteadOfWideningTheCard() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        for copy in [CastCopy.chineseSimplified, .english] {
            let model = CastViewModel(controller: world.controller, initial: snapshot, copy: copy)
            let card = try XCTUnwrap(deck(model).featured)
            var heights: [Int] = []
            for size in [DynamicTypeSize.large, .accessibility3] {
                let view = HomeCarCard(
                    model: model, card: card, featured: true, preview: model.castHome.preview
                )
                .padding(.horizontal, CastLayout.gutter)
                .frame(width: 320 - CastLayout.gutter * 2)
                .environment(\.dynamicTypeSize, size)
                let renderer = ImageRenderer(content: view)
                let image = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(image.width, 288)
                heights.append(image.height)
            }
            XCTAssertGreaterThan(heights[1], heights[0], "辅助字号时控制改为上下排列")
        }
        await world.controller.stopCasting()
    }

    func testSkippingTheGuideStillWaitsForPermissionThenStartsDiscoveryExactlyOnCompletion() async throws {
        let suite = "CastLink.HomeDeckTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let world = DemoWorld(clock: VirtualClock())
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, defaults: defaults)
        model.start()
        defer { model.stop() }
        XCTAssertEqual(model.onboarding?.page, 0)
        world.announceCar()
        model.skipOnboarding()
        XCTAssertEqual(model.onboarding?.isOnPermissionPage, true)
        XCTAssertFalse(defaults.bool(forKey: CastViewModel.onboardedKey))
        let before = await world.controller.snapshot
        XCTAssertTrue(before.receivers.rows.isEmpty)

        model.advanceOnboarding()
        XCTAssertNil(model.onboarding)
        XCTAssertTrue(defaults.bool(forKey: CastViewModel.onboardedKey))
        try await wait("权限说明结束后发现已宣告的车机") { self.deck(model).featured != nil }
        XCTAssertEqual(deck(model).featured?.signal, .playable)
        let nextLaunch = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, defaults: defaults)
        XCTAssertNil(nextLaunch.onboarding)
    }

    func testDetailsAndCastingUseTheTappedReceiverAndTheFixedStopEndsOnlyThatCast() async throws {
        let world = try await DemoWorld.freeze(at: .carNearby)
        let model = CastViewModel(
            controller: world.controller, initial: await world.controller.snapshot, copy: .chineseSimplified)
        model.start()
        defer { model.stop() }
        let card = try XCTUnwrap(deck(model).featured)
        let details = try XCTUnwrap(card.details)
        guard case .row(let row) = card.group.body else { return XCTFail("应当找到网络上的车机") }
        let peer = try XCTUnwrap(row.receiver?.peer)
        model.openHomeDetails(details)
        XCTAssertEqual(model.castPath, [.receiverDetails(peer.id, TappedReceiver(peer))])
        XCTAssertNil(model.snapshot.session)
        model.castPath.removeAll()

        model.performHomeAction(card)
        try await wait("点这台车的投屏按钮后出画面") { model.canOperatePreview }
        let live = deck(model)
        XCTAssertEqual(model.snapshot.session?.peer.id, peer.id)
        XCTAssertTrue(model.castPath.isEmpty)
        XCTAssertNil(live.featured?.signal)
        let stop = try XCTUnwrap(live.stop)
        XCTAssertEqual(stop.id, live.featured?.id)
        XCTAssertEqual(stop.actionTitle, model.copy.stopCasting)
        try await wait("连点保护结束") { !model.ignoresPreviewTap() }
        model.performHomeAction(stop)
        try await wait("投屏结束，固定的停止按钮消失") {
            model.snapshot.session == nil && self.deck(model).stop == nil
        }
        XCTAssertNil(model.castHome.operationPreview)
    }

    func testDirectDiagnosticsReadOnlyTheTappedTripAndDoNotFallBackAfterRemoval() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let live = await world.controller.snapshot
        let session = try XCTUnwrap(live.session)
        let n = try XCTUnwrap(session.castNumber)
        var idle = live
        idle.session = nil
        let store = InMemoryDiagnosticsStore()
        let recorder = DiagnosticsRecorder(store: store)
        let info = DiagnosticsInfo(
            app: "Test", device: "Demo", system: "macOS", language: "zh", timeZone: "UTC")
        let model = CastViewModel(
            controller: world.controller, initial: idle, copy: .chineseSimplified,
            diagnostics: DiagnosticsSetup(recorder: recorder, stores: [store], info: info))
        func record(_ snapshot: CastSnapshot, number: Int) {
            var start = DiagnosticsRecord(time: Date(), process: .app, kind: .note)
            start.note = .init(topic: "cast.start", fields: [.init(name: "n", value: String(number))])
            store.append(start)
            recorder.record(snapshot)
        }
        record(live, number: n)
        var target = CastHistoryTarget(peer: session.peer, number: n)
        let loaded = await CastDetailView.latest(model, for: target)
        let first = try XCTUnwrap(loaded)
        target.pin(first)
        var other = live
        other.session?.peer = DiscoveredPeer(
            id: "192.0.2.99:5", name: session.peer.name, sinkID: session.peer.sinkID, identity: "other")
        record(other, number: n + 1)
        let again = await CastDetailView.latest(model, for: target)
        XCTAssertEqual(again?.detail.started, first.detail.started)
        XCTAssertFalse(try XCTUnwrap(again).detail.rawText.contains("192.0.2.99:5"))
        store.removeAll()
        let cleared = await CastDetailView.latest(model, for: target)
        XCTAssertNil(cleared)
        await world.controller.stopCasting()
        await world.controller.stopDiscovery()
    }
}
#endif

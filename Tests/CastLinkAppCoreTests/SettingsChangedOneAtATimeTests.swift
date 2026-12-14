import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 改设置里的一项（`CastController.changeSettings`）：照控制器此刻的设置改这一项，别的项不动。
///
/// 界面手里的那一份设置会旧——控制器回话了它才更新。原来界面改一项是「拿它手里那一份改一个字段，整份交给
/// 控制器」（`updateSettings`）：刚选了另一种投屏协议、控制器还没回话就去拨声音，交过来的那一整份里协议还是
/// 旧的，协议就退回去了。
final class SettingsChangedOneAtATimeTests: XCTestCase {
    private let first = ListedSink("first")
    private let second = ListedSink("second")

    private func controller(_ world: World) -> CastController {
        CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [first, second], sources: world.sources, store: world.store))
    }

    /// 出过的事照原样摆一遍：界面拿着旧的一份（协议还没选），选了协议之后把那一份改了声音整份交回来。
    /// 整份交的（`updateSettings`）协议退回去；只说改哪一项的（`changeSettings`）两样都在，存下来的也是。
    func testAChangeBuiltOnAStaleCopyDoesNotUndoAnEarlierOne() async throws {
        let world = World()
        let controller = controller(world)
        let stale = await controller.snapshot.settings
        await controller.selectReceiverProtocol(second.id)

        await controller.changeSettings { $0.sendsAudio = false }
        let now = await controller.snapshot
        XCTAssertEqual(now.selectedReceiverProtocol, second.id, "先选的协议还在")
        XCTAssertEqual(now.settings.preferredReceiverProtocol, "second")
        XCTAssertFalse(now.settings.sendsAudio, "后改的声音也到了")
        let stored = SettingsStore(store: world.store).load()
        XCTAssertEqual(stored.preferredReceiverProtocol, "second", "存下来的也是两样都在")
        XCTAssertFalse(stored.sendsAudio)

        let reopened = await self.controller(world).snapshot
        XCTAssertEqual(reopened.selectedReceiverProtocol, second.id, "退出重开：两样都在")
        XCTAssertFalse(reopened.settings.sendsAudio)

        // 对照：整份交回来的就是会盖掉（这个入口留给「整份都要换」的人用，界面不再走它）。
        var whole = stale
        whole.sendsAudio = false
        await controller.updateSettings(whole)
        let overwritten = await controller.snapshot
        XCTAssertEqual(overwritten.selectedReceiverProtocol, first.id)
    }

    /// 连着改好几项，各改各的：每一项都留着。
    func testSeveralChangesInARowAllStay() async throws {
        let world = World()
        let controller = controller(world)
        await controller.changeSettings { $0.maxFrameRate = 30 }
        await controller.changeSettings { $0.resolution = .hd720 }
        await controller.changeSettings { $0.showsPreview = false }
        await controller.changeSettings { $0.experiments.set(Experiments.cornerMasks, on: true) }
        await controller.selectReceiverProtocol(second.id)
        await controller.changeSettings { $0.sendsAudio = false }
        let settings = await controller.snapshot.settings
        XCTAssertEqual(settings.maxFrameRate, 30)
        XCTAssertEqual(settings.resolution, .hd720)
        XCTAssertFalse(settings.showsPreview)
        XCTAssertTrue(settings.cornerMasks)
        XCTAssertEqual(settings.preferredReceiverProtocol, "second")
        XCTAssertFalse(settings.sendsAudio)
        XCTAssertEqual(SettingsStore(store: world.store).load(), settings, "存下来的和控制器手里的一样")
    }

    /// 投着的时候投屏协议换不了，这条规矩照旧：一下里改了协议和别的，协议不动、别的照改。
    func testWhileCastingTheProtocolStillCannotBeChanged() async throws {
        let world = World()
        let controller = controller(world)
        await controller.startDiscovery()
        let first = self.first
        try await waitUntil("开始找") { first.searchesOpen == 1 }
        first.report(.appeared(first.peer("甲")))
        try await waitUntil("甲进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("投上了") { isStreaming(await controller.snapshot) }

        await controller.changeSettings {
            $0.preferredReceiverProtocol = "second"
            $0.maxFrameRate = 30
        }
        let during = await controller.snapshot
        XCTAssertEqual(during.selectedReceiverProtocol, first.id, "投着的时候换不了")
        XCTAssertNil(during.settings.preferredReceiverProtocol)
        XCTAssertEqual(during.settings.maxFrameRate, 30, "同一下里别的照改")
        await controller.stopCasting()
        await controller.stopDiscovery()
    }
}

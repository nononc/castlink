import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import XCTest

@testable import CastLinkPresentation

/// 首页排版在车机表合并之后才做。按钮的目标不能靠名字、在列表里的位置或当前正在投的车推断。
final class HomeDeckTests: XCTestCase {
    private let ui = CastPresentation(copy: .chineseSimplified)
    private let sink = SinkID("easyconn.reverse")

    private func empty() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var state = await world.controller.snapshot
        state.selectedReceiverProtocol = sink
        state.receivers = ReceiverList()
        state.lastEnding = nil
        state.lastReceiver = nil
        state.lastReceiverEndpoint = nil
        state.cars = []
        state.accessoryIdentity = .bundled
        state.carSearch = CarSearch(network: .init(state: .searching))
        return state
    }

    private func car(_ name: String, _ number: String, last: Bool = false) -> CarEntry {
        let key = ReceiverInterfaceSize.key(sinkID: sink.raw, identity: number)
        return CarEntry(
            id: key, name: name, sinkID: sink, remembered: true, isLastUsed: last, settingsKey: key,
            phoneIsOnItsNetwork: false)
    }

    private func appear(_ car: inout CarEntry, at address: String, in state: inout CastSnapshot) {
        let peer = DiscoveredPeer(
            id: address, name: car.name, sinkID: sink, identity: String(car.id.dropFirst(sink.raw.count + 1)))
        state.receivers.apply(.appeared(peer), from: sink)
        car.receiver = ReceiverRow(peer: peer, isLastUsed: car.isLastUsed)
        car.found.insert(.network)
    }

    private func deck(
        _ state: CastSnapshot, connection: BluetoothCarConnection? = .some(.none),
        copy: CastCopy = .chineseSimplified, saved: [String: CarWiFiSummary]? = nil,
        waitedForInCar: Bool = false
    ) -> HomeDeck {
        let presentation = CastPresentation(copy: copy)
        let home = presentation.castHome(
            state, receiverProtocol: state.selectedReceiverProtocol, manualProtocols: [sink],
            savedWiFi: saved, waitedForInCar: waitedForInCar, canImportCertificate: true)
        let cars = presentation.carsAtHome(
            connection, home: home, snapshot: state, bluetooth: .usable, addsCars: true,
            order: CastPresentation.carTableOrder(
                CarTableOrder(), for: state, connection: connection, bluetooth: .usable))
        return presentation.homeDeck(home, cars: cars, snapshot: state, savedWiFi: saved ?? [:])
    }

    private func waiting(_ phase: AwaitedReceiver.State = .waiting) async throws -> CastSnapshot {
        var state = try await empty()
        var mine = car("我的车", "A", last: true)
        mine.activity = .awaited(phase)
        state.cars = [mine]
        let peer = DiscoveredPeer(id: "192.0.2.1:5", name: mine.name, sinkID: sink, identity: "A")
        state.awaitedReceiver = AwaitedReceiver(peer: peer, state: phase)
        return state
    }

    func testWaitingWithoutAFailureHasExactlyOneCancelAndNoNewCast() async throws {
        var state = try await waiting()
        let saved = state.cars
        for copy in [CastCopy.chineseSimplified, .english] {
            for includeTable in [true, false] {
                state.cars = includeTable ? saved : []
                let page = deck(state, copy: copy)
                XCTAssertEqual(page.stop?.subtitle, copy.awaitingReceiver)
                XCTAssertEqual(page.stop?.actionTitle, copy.cancel)
                XCTAssertEqual(page.stop?.cancelsConnection, true)
                XCTAssertTrue(page.others.isEmpty)
                XCTAssertNil(page.addCar)
                XCTAssertNil(page.featured?.signal)
            }
        }
        state.cars = saved
        state.awaitedReceiver = nil
        state.cars[0].activity = .none
        XCTAssertNil(deck(state).stop)
        XCTAssertNotNil(deck(state).addCar)
    }

    func testTheWaitDoesNotBorrowAProbedOrNamedCarAtTheOldAddress() async throws {
        for identity in [nil, "B"] as [String?] {
            var state = try await waiting()
            let awaited = try XCTUnwrap(state.awaitedReceiver?.peer)
            let other = DiscoveredPeer(
                id: awaited.id, name: "另一台", sinkID: sink, identity: identity,
                origin: identity == nil ? .probed : .announced)
            let row = ReceiverRow(peer: other, isLastUsed: false)
            state.receivers.apply(.appeared(other), from: sink)
            state.cars.append(
                CarEntry(id: "other", name: other.name, sinkID: sink, found: .network, receiver: row))
            let page = deck(state)
            XCTAssertEqual(page.stop?.id, state.cars[0].id)
            XCTAssertEqual(page.stop?.title, awaited.name)
            XCTAssertEqual(page.others.count, 1)
            XCTAssertEqual(page.others.first?.details, .receiver(other.id, other))
            XCTAssertNil(page.others.first?.actionTitle)
            XCTAssertEqual(page.others.first?.canAct, false)
            let detail = ui.receiverDetails(openedFor: awaited, in: state)
            XCTAssertEqual(detail.row.peer.identity, awaited.identity)
            XCTAssertFalse(detail.isListed)
            XCTAssertEqual(ui.castDetail(state, history: nil, receiver: detail.row).action, .stopWaiting)
            let second = ui.castDetail(state, history: nil, receiver: row)
            XCTAssertNotEqual(second.action, .stopWaiting)
            XCTAssertFalse(second.canAct)
        }
    }

    func testTimeoutWithoutLastEndingKeepsTheOriginalTargetAndOffersExplicitRetry() async throws {
        let state = try await waiting(.timedOut)
        let page = deck(state)
        XCTAssertNil(page.stop)
        XCTAssertEqual(page.featured?.subtitle, ui.copy.awaitTimedOut)
        XCTAssertEqual(page.featured?.actionTitle, ui.copy.retry)
        XCTAssertEqual(page.featured?.canAct, true)
        XCTAssertEqual(ui.castDetail(state, history: nil).status, ui.copy.awaitTimedOut)
    }

    func testSearchEndingAndASecondSignalDoNotChangeTheFeaturedCarOrTheOtherActions() async throws {
        var state = try await empty()
        var mine = car("我的车", "0628", last: true)
        var other = car("越野车", "0715")
        let away = car("旅行车", "1234")
        appear(&other, at: "10.0.0.7:5", in: &state)
        appear(&mine, at: "10.0.0.8:5", in: &state)
        state.cars = [away, other, mine]
        let first = deck(state)
        let hero = try XCTUnwrap(first.featured)
        XCTAssertEqual(hero.id, mine.id)
        XCTAssertEqual(hero.signal, .playable)
        XCTAssertEqual(hero.actionTitle, ui.copy.startCasting)
        XCTAssertTrue(hero.subtitle.contains(ui.copy.foundOnWiFi))
        XCTAssertTrue(hero.subtitle.contains(ui.copy.lastUsed))
        XCTAssertEqual(first.others.map(\.id), [other.id, away.id])
        XCTAssertEqual(first.others.map(\.actionTitle), [ui.copy.tabCast, ui.copy.connect])
        XCTAssertEqual(first.others.map(\.connectsFromDetails), [false, true])
        XCTAssertFalse(try XCTUnwrap(first.others.last).subtitle.contains(ui.copy.carNotDiscovered))
        XCTAssertNil(first.stop)
        XCTAssertTrue(first.others.allSatisfy { $0.signal == nil })

        state.carSearch = CarSearch(network: .init(state: .searching, hasCompletedAWindow: true))
        let finished = deck(state, connection: .notHeard(stillListening: true))
        XCTAssertEqual(finished.featured, first.featured)
        XCTAssertEqual(finished.others.map(\.id), first.others.map(\.id))
        XCTAssertTrue(try XCTUnwrap(finished.others.last).subtitle.contains(ui.copy.carNotDiscovered))
        mine.found.insert(.bluetooth)
        state.cars = [mine, away, other]
        let both = deck(state, connection: .heard(name: nil))
        XCTAssertEqual(both.featured?.id, hero.id)
        XCTAssertEqual(both.featured?.group.links, [.bluetooth, .wifi])
        XCTAssertEqual(both.others.map(\.id), first.others.map(\.id))
        XCTAssertEqual(both.others.last?.group.carID, away.id)
    }

    func testBluetoothOnlyHasOneCardAndAStoredButUnseenCarDoesNotPulse() async throws {
        var state = try await empty()
        let nearby = try XCTUnwrap(deck(state, connection: .heard(name: "TestCar")).featured)
        XCTAssertEqual(nearby.signal, .playable)
        XCTAssertNil(nearby.group.carID, "只听到了蓝牙，尚不知道是哪一台")
        XCTAssertNil(nearby.details)
        let old = car("旅行车", "0628", last: true)
        state.cars = [old]
        let unseen = try XCTUnwrap(deck(state).featured)
        XCTAssertEqual(unseen.signal, .still)
        XCTAssertEqual(unseen.details, .car(old.id))
        XCTAssertEqual(unseen.group.carID, old.id)
        XCTAssertTrue(unseen.canAct)
        state.cars[0].isBeingDeleted = true
        let deleting = try XCTUnwrap(deck(state).featured)
        XCTAssertFalse(deleting.canAct)
        XCTAssertNotEqual(deleting.signal, .playable)
    }

    func testAskingASpecificCarPromotesOnlyItAndLeavesTheOtherDetails() async throws {
        var state = try await empty()
        var mine = car("我的车", "0628", last: true)
        var other = car("旅行车", "0715")
        appear(&mine, at: "10.0.0.8:5", in: &state)
        other.activity = .bluetooth(.asking)
        state.cars = [mine, other]
        let busy = deck(state, connection: .working(.asking))
        XCTAssertEqual(busy.featured?.id, other.id)
        XCTAssertEqual(busy.featured?.details, .car(other.id))
        XCTAssertNil(busy.featured?.signal)
        XCTAssertEqual(busy.featured?.stages.first?.title, ui.copy.getHotspotStep)
        XCTAssertEqual(busy.featured?.stages.map(\.state), [.current, .next, .next, .next])
        XCTAssertEqual(
            busy.featured?.visibleStages.map(\.step), [.getHotspot, .joinHotspot, .waitForPicture])
        XCTAssertEqual(busy.stop?.cancelsConnection, true)
        XCTAssertEqual(busy.stop?.id, other.id)
        XCTAssertEqual(busy.stop?.actionTitle, ui.copy.cancel)
        let rest = try XCTUnwrap(busy.others.first)
        XCTAssertEqual(rest.id, mine.id)
        XCTAssertNil(rest.actionTitle)
        XCTAssertEqual(rest.details, .receiver("10.0.0.8:5", mine.receiver?.peer))
        XCTAssertNil(busy.addCar)
    }

    func testEqualNamesDoNotChooseACarAndTheTargetsRemainDistinctInBothLanguages() async throws {
        var state = try await empty()
        var one = car("My Car", "1001")
        var two = car("My Car", "1002")
        appear(&one, at: "10.0.0.6:5", in: &state)
        appear(&two, at: "10.0.0.7:5", in: &state)
        state.cars = [one, two]
        for copy in [CastCopy.chineseSimplified, .english] {
            let list = deck(state, copy: copy)
            XCTAssertNil(list.featured)
            XCTAssertEqual(list.others.map(\.id), [one.id, two.id])
            XCTAssertEqual(list.others.map(\.actionTitle), [copy.tabCast, copy.tabCast])
            XCTAssertNotEqual(list.others[0].subtitle, list.others[1].subtitle)
            XCTAssertNotEqual(list.others[0].details, list.others[1].details)
            XCTAssertNotEqual(list.others[0].actionTarget, list.others[1].actionTarget)
            XCTAssertTrue(list.others.allSatisfy { $0.subtitle.contains("#") })
            var moved = state
            moved.receivers = ReceiverList()
            var first = one
            var second = two
            appear(&first, at: "10.0.0.7:5", in: &moved)
            appear(&second, at: "10.0.0.6:5", in: &moved)
            moved.cars = [first, second]
            XCTAssertEqual(
                deck(moved, copy: copy).others.map(\.actionTarget), list.others.map(\.actionTarget))
        }
    }

    func testMissingIdentityAndPermissionDoNotCreateNewShortcuts() async throws {
        var state = try await empty()
        XCTAssertNotNil(deck(state).addCar)
        state.accessoryIdentity = .missing
        let missing = deck(state)
        XCTAssertNil(missing.featured)
        XCTAssertFalse(missing.offersShortcuts)
        XCTAssertNil(missing.addCar)
        state.accessoryIdentity = .unreadable
        XCTAssertTrue(deck(state).offersShortcuts)
        XCTAssertNotNil(deck(state).addCar)
        state.accessoryIdentity = .bundled
        state.receivers.discoveryEnded(for: sink, error: ServiceDiscoveryError.permissionDenied)
        let permission = deck(state)
        XCTAssertNil(permission.featured)
        XCTAssertNil(permission.addCar)
    }

    func testProgressShowsOnlyThePathReportedByTheController() {
        for copy in [CastCopy.chineseSimplified, .english] {
            let rules = CastPresentation(copy: copy)
            let network = rules.connectionStages(activity: .session(.presentNetwork), phase: .connecting)
            XCTAssertEqual(network.map(\.title), [copy.connectCarStep, copy.waitForPictureStep])
            XCTAssertEqual(network.map(\.state), [.current, .next])
            let found = rules.connectionStages(
                activity: .session(.presentNetwork), phase: .connecting, discovered: true)
            XCTAssertEqual(found.map(\.step), [.findCar, .connect, .waitForPicture])
            XCTAssertEqual(found.map(\.state), [.done, .current, .next])
            let joining = rules.connectionStages(
                activity: .joiningHotspot(elapsedSeconds: 7, limitSeconds: 30, hotspot: .fromBluetooth),
                phase: .waitingForLink)
            XCTAssertEqual(joining.map(\.state), [.done, .current, .next, .next])
            XCTAssertEqual(joining.first?.title, copy.getHotspotStep)
            let locating = rules.connectionStages(activity: .locating(hotspot: .saved), phase: .connecting)
            XCTAssertEqual(locating.map(\.state), [.done, .current, .next])
            XCTAssertEqual(locating.first?.title, copy.joinHotspotStep)
            let starting = rules.connectionStages(
                activity: .session(.savedHotspot), phase: .starting(.hd1080p30))
            XCTAssertEqual(starting.map(\.state), [.done, .done, .current])
            XCTAssertTrue(rules.connectionStages(activity: nil, phase: .connecting).isEmpty)
            XCTAssertTrue(
                rules.connectionStages(activity: .session(.savedHotspot), phase: .waitingForLink).isEmpty)
        }
    }

    func testSpokenDiscoveryNamesTheActualRouteOnceInBothLanguages() async throws {
        var state = try await empty()
        var mine = car("A", "A", last: true)
        appear(&mine, at: "192.0.2.1:5", in: &state)
        for copy in [CastCopy.chineseSimplified, .english] {
            for dual in [false, true] {
                mine.found = dual ? [.network, .bluetooth] : [.network]
                state.cars = [mine]
                let card = try XCTUnwrap(deck(state, copy: copy).featured)
                XCTAssertEqual(
                    card.spokenLabel.components(separatedBy: copy.spoken(copy.foundOnWiFi)).count, 2)
                XCTAssertTrue(card.spokenLabel.contains(copy.lastUsed))
                XCTAssertEqual(card.group.links, dual ? [.bluetooth, .wifi] : [.wifi])
            }
            let only = try await empty()
            let heard = try XCTUnwrap(deck(only, connection: .heard(name: "B"), copy: copy).featured)
            XCTAssertEqual(
                heard.spokenLabel.components(separatedBy: copy.spoken(copy.bluetoothHeard)).count, 2)
        }
    }

    func testAnUnseenCarUsesItsOwnSavedHotspotAndDoesNotBorrowTheNeighbours() async throws {
        var state = try await empty()
        var mine = car("A", "A")
        let wifi = CarWiFiSummary(networkName: "demo", hasPassword: true)
        state.cars = [mine]
        XCTAssertEqual(deck(state, saved: ["other": wifi]).featured?.actionTitle, ui.copy.startCasting)
        XCTAssertEqual(deck(state, saved: [mine.id: wifi]).featured?.actionTitle, ui.copy.joinAndCast)
        mine.phoneIsOnItsNetwork = true
        state.cars = [mine]
        XCTAssertEqual(deck(state, saved: [mine.id: wifi]).featured?.actionTitle, ui.copy.tryConnecting)
    }

    func testBrowserAndCarWiFiRepairsKeepTheirOwnCopyAndDestination() async throws {
        for protocolID in [sink, SinkID("browser.receiver")] {
            var state = try await empty()
            let browser = protocolID != sink
            let peer = DiscoveredPeer(id: "192.0.2.6:5", name: "A", sinkID: protocolID, identity: "A")
            state.selectedSource = SourceID("carplay.same-device")
            state.selectedReceiverProtocol = protocolID
            state.localAddresses = [.init(interfaceName: "en0", address: "10.0.0.10", prefixLength: 24)]
            XCTAssertTrue(CastPresentation.castsOverWiFi(state))
            state.receivers.apply(.appeared(peer), from: protocolID)
            let first = try XCTUnwrap(deck(state, saved: [:]).featured)
            XCTAssertEqual(first.actionTitle, browser ? ui.copy.browserSetWiFi : ui.copy.setWiFi)
            XCTAssertNil(first.signal)
            let saved = [
                CastPresentation.wifiKey(for: peer): CarWiFiSummary(networkName: "A", hasPassword: true)
            ]
            state.lastEnding = SessionEnding(
                peer: peer, source: SourceID("carplay.same-device"),
                cause: .failed(.init(stage: .media, reason: .wifiCredentialsFailed, detail: "")))
            let fix = try XCTUnwrap(deck(state, saved: saved).featured)
            XCTAssertEqual(fix.details, .receiver(peer.id, peer))
            XCTAssertEqual(fix.actionTitle, browser ? ui.copy.browserChangeWiFi : ui.copy.changeWiFi)
            XCTAssertNil(fix.signal)
        }
    }

    func testAnAutomaticFallbackIsNotFeaturedUntilItOwnsTheCast() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var state = await world.controller.snapshot
        let protocolID = SinkID("carlife")
        let auto = DiscoveredPeer(id: CastPresentation.carLifeAutoPeerID, name: "auto", sinkID: protocolID)
        state.selectedReceiverProtocol = protocolID
        state.receivers = ReceiverList()
        state.receivers.apply(.appeared(auto), from: protocolID)
        state.cars = []
        state.session?.peer = auto
        let active = deck(state)
        XCTAssertTrue(active.alternatives.isEmpty)
        XCTAssertTrue(try XCTUnwrap(active.stop).hostsSession)
        XCTAssertNil(active.featured?.signal)
        state.session = nil
        XCTAssertNil(deck(state).featured)
        XCTAssertEqual(deck(state).alternatives.map(\.actionTitle), [ui.copy.startCasting])
        await world.controller.stopCasting()
    }

    func testProvisionalBluetoothProgressKeepsTheStoredCarsSettingsKey() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var state = await world.controller.snapshot
        var mine = car("A", "A")
        mine.activity = .locating(hotspot: .fromBluetooth)
        state.selectedReceiverProtocol = sink
        state.cars = [mine]
        state.receivers = ReceiverList()
        state.session?.peer = .init(id: "bluetooth", name: "temp", sinkID: sink, origin: .bluetooth)
        let primary = try XCTUnwrap(deck(state).featured)
        XCTAssertEqual(primary.details, .car(mine.id))
        XCTAssertEqual(primary.title, mine.name)
        XCTAssertFalse(primary.showsTitleActivity, "已有分步进度，不再转圈")
        XCTAssertEqual(primary.visibleStages.map(\.step), [.joinHotspot, .findCar, .waitForPicture])
        XCTAssertEqual(primary.visibleStages.map(\.state), [.done, .current, .next])
        await world.controller.stopCasting()
    }

    func testHotspotTimingIsInExactlyOnePlaceAndOnlyWhenStagesAreVisible() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var state = await world.controller.snapshot
        await world.controller.stopCasting()
        state.selectedReceiverProtocol = sink
        state.receivers = ReceiverList()
        state.session?.peer = .init(id: "bluetooth", name: "临时", sinkID: sink, origin: .bluetooth)
        state.session?.phase = .waitingForLink
        for source in [CarHotspotSource.fromBluetooth, .saved] {
            for seconds in [0, 12, 45] {
                let wait = JoinWait(elapsedSeconds: seconds, limitSeconds: 45)
                var target = car("旅行车", "A")
                target.activity = .joiningHotspot(elapsedSeconds: seconds, limitSeconds: 45, hotspot: source)
                state.session?.joinWait = wait
                for copy in [CastCopy.chineseSimplified, .english] {
                    state.cars = [target]
                    let full = copy.bluetoothJoining(waited: seconds, of: 45)
                    let card = try XCTUnwrap(deck(state, copy: copy).featured)
                    XCTAssertEqual(card.subtitle, copy.bluetoothJoining)
                    XCTAssertEqual(card.joinWait, wait)
                    XCTAssertEqual(card.visibleStages.first { $0.state == .current }?.step, .joinHotspot)
                    XCTAssertTrue(card.cancelsConnection)
                    XCTAssertEqual(card.details, .car(target.id))
                    XCTAssertEqual(CastPresentation(copy: copy).castDetail(state, history: nil).status, full)

                    state.cars = []
                    let plain = try XCTUnwrap(deck(state, copy: copy).featured)
                    XCTAssertTrue(plain.stages.isEmpty)
                    XCTAssertNil(plain.joinWait)
                    XCTAssertEqual(plain.subtitle, full, "没有步骤栏时不能把唯一的计时删掉")
                }
            }
        }
    }

    func testLocatingAfterJoiningIsNotDescribedAsStillJoining() async throws {
        let world = try await DemoWorld.freeze(at: .connecting)
        var state = await world.controller.snapshot
        state.selectedReceiverProtocol = sink
        state.receivers = ReceiverList()
        state.session?.peer = .init(id: "bluetooth", name: "临时", sinkID: sink, origin: .bluetooth)
        state.session?.phase = .waitingForLink
        state.session?.joinWait = nil
        for source in [CarHotspotSource.fromBluetooth, .saved] {
            var mine = car("A", "A")
            mine.activity = .locating(hotspot: source)
            state.cars = [mine]
            for copy in [CastCopy.chineseSimplified, .english] {
                let card = try XCTUnwrap(deck(state, copy: copy).featured)
                XCTAssertEqual(card.visibleStages.first { $0.state == .current }?.step, .findCar)
                XCTAssertEqual(card.subtitle, copy.cardSearching)
                XCTAssertTrue(card.spokenLabel.contains(copy.cardSearching))
                XCTAssertTrue(card.cancelsConnection)
                // 照主卡点进详情的路径：这台车承载着投屏，CastDetailView 让详情跟随会话。
                guard case .car(let key)? = card.details else { return XCTFail("主卡应该能打开车机详情") }
                let presentation = CastPresentation(copy: copy)
                let subject = try XCTUnwrap(presentation.carDetails(forKey: key, in: state))
                XCTAssertTrue(subject.hostsTheCast)
                let detail = presentation.castDetail(
                    state, history: nil, receiver: subject.hostsTheCast ? nil : subject.row,
                    receiverIsListed: subject.isListed)
                XCTAssertEqual(detail.status, card.subtitle)
                XCTAssertEqual(detail.explanation, copy.joinedHotspotSearchDetail)
                XCTAssertEqual(detail.action, .stop)
            }
        }
        await world.controller.stopCasting()
    }

    func testAccessoryRepairAndBluetoothFailureCannotOpenAnUnrelatedReceiver() async throws {
        let state = try await empty()
        let page = ui.castHome(state, receiverProtocol: sink)
        for replacing in [true, false] {
            let row = CastHomeRow(
                id: "offline", receiver: nil, title: "A", subtitle: "failed", state: .failed,
                action: .chooseCertificate(replacing: replacing), canAct: true)
            let cars = BluetoothCarHome(card: nil, rows: [row], fallbacks: [])
            let card = try XCTUnwrap(ui.homeDeck(page, cars: cars, snapshot: state).featured)
            XCTAssertEqual(
                card.actionTitle, replacing ? ui.copy.certificateReplace : ui.copy.certificateImport)
            XCTAssertNil(card.signal)
        }
        let failed = BluetoothCarCard(
            title: "A", subtitle: "failed", state: .failed, action: .retry, footer: nil, detailRowID: "gone")
        let cars = BluetoothCarHome(card: failed, rows: [], fallbacks: [])
        let bluetooth = ui.homeDeck(page, cars: cars, snapshot: state).featured
        XCTAssertEqual(bluetooth?.details, .receiver("gone", nil))
        XCTAssertEqual(bluetooth?.actionTitle, ui.copy.retry)
    }

    func testBrowserWaitingKeepsTheFullSpokenStatusAndOneCancel() async throws {
        let world = try await DemoWorld.freeze(at: .castingToBrowser)
        var state = await world.controller.snapshot
        await world.controller.stopCasting()
        let peer = try XCTUnwrap(state.session?.peer)
        XCTAssertFalse(try XCTUnwrap(deck(state).featured).showsTitleActivity)
        state.session?.source = SourceID("carplay.same-device")
        state.session?.phase = .starting(.hd1080p30)
        state.session?.throughput = .zero
        state.localAddresses = [.init(interfaceName: "en0", address: "10.0.0.42", prefixLength: 24)]
        XCTAssertTrue(CastPresentation.phoneIsOnWiFi(state), "只在 Wi-Fi 上才有后续的操作建议")
        for (copy, compact, hint) in [
            (CastCopy.chineseSimplified, "已连接 · 等待画面", "用车机浏览器打开网址即可，无需安装应用。"),
            (
                .english, "Connected · Waiting for video",
                "Open the address in the car’s browser. No app needed."
            ),
        ] {
            let page = deck(state, copy: copy)
            let card = try XCTUnwrap(page.featured)
            XCTAssertEqual(card.state, .busy)
            XCTAssertEqual(card.subtitle, compact)
            XCTAssertEqual(card.footer, hint)
            XCTAssertTrue(card.spokenLabel.contains(copy.statusWaitingForInCar))
            XCTAssertTrue(card.showsTitleActivity)
            XCTAssertTrue(card.stages.isEmpty)
            XCTAssertEqual(card.details, .receiver(peer.id, peer))
            XCTAssertTrue(card.cancelsConnection)
            XCTAssertEqual(page.stop?.actionTitle, copy.cancel)
            XCTAssertEqual(
                deck(state, copy: copy, waitedForInCar: true).featured?.subtitle, copy.inCarWaitHint)
        }
        state.session?.sourceActivity = SourceActivity(isReconnectingWiFi: true)
        XCTAssertEqual(deck(state).featured?.subtitle, ui.copy.statusReconnectingWiFi)

        var meter = ThroughputMeter()
        meter.record(bytes: 100, keyframe: true, at: Instant(nanos: 0))
        state.session?.throughput = meter.reading(at: Instant(nanos: 1))
        state.session?.sourceActivity = .idle
        let recovery = try XCTUnwrap(deck(state).featured)
        XCTAssertTrue(recovery.showsRecovery)
        XCTAssertFalse(recovery.showsTitleActivity)
        XCTAssertEqual(recovery.subtitle, ui.copy.statusWaitingForInCar)
        XCTAssertEqual(recovery.actionTitle, ui.copy.stopCasting)
    }

    func testBrowserAndLiveSessionsUseTheRealSessionAndNoCastIllustration() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var state = await world.controller.snapshot
        let session = try XCTUnwrap(state.session)
        state.selectedReceiverProtocol = session.peer.sinkID
        let live = deck(state)
        XCTAssertNotNil(live.stop)
        XCTAssertEqual(live.stop?.actionTitle, ui.copy.stopCasting)
        XCTAssertEqual(live.stop?.cancelsConnection, false)
        XCTAssertTrue(live.featured?.subtitle.hasPrefix("投屏中") == true)
        XCTAssertNil(live.featured?.signal)
        XCTAssertTrue(live.featured?.hostsSession == true)
        XCTAssertTrue(live.featured?.showsMedia == true)
        XCTAssertEqual(live.featured?.showsRecovery, false)
        XCTAssertTrue(live.others.allSatisfy { $0.actionTitle == nil })
        let webWorld = try await DemoWorld.freeze(at: .castingToBrowser)
        let browser = deck(await webWorld.controller.snapshot)
        XCTAssertNotNil(browser.featured)
        XCTAssertNil(browser.featured?.signal)
        XCTAssertNil(browser.addCar)
        XCTAssertNotNil(browser.stop)
    }

    /// 旧地址已由 B 占用；A 可能已撤广播，也可能在新的地址出现。车名和行顺序都不能决定动作目标。
    func testEndpointReuseMatrixPreservesTheOwnersOfActionsAndDetails() async throws {
        enum Phase: CaseIterable { case casting, recovering, retrying, failed }
        let world = try await DemoWorld.freeze(at: .casting)
        let base = await world.controller.snapshot
        await world.controller.stopCasting()
        let old = "192.0.2.1:5"
        let peer = DiscoveredPeer(id: old, name: "A", sinkID: sink, identity: "A")
        let failure = CastFailure(stage: .media, reason: .receiverUnreachable, detail: "")
        for phase in Phase.allCases {
            for moved in [true, false] {
                for sameName in [true, false] {
                    var state = base
                    state.selectedReceiverProtocol = sink
                    state.lastReceiver = nil
                    state.receivers = ReceiverList()
                    var a = car("A", "A")
                    var b = car(sameName ? "A" : "B", "B")
                    appear(&b, at: old, in: &state)
                    if moved { appear(&a, at: "192.0.2.21:5", in: &state) }
                    state.session?.peer = peer
                    switch phase {
                    case .casting:
                        a.activity = .session(.presentNetwork)
                    case .recovering:
                        state.session?.phase = .reconnecting(attempt: 1, cause: failure)
                        a.activity = .session(.presentNetwork)
                    case .retrying:
                        state.session = nil
                        let step = AutoRetry.Step.waiting(secondsLeft: 2)
                        state.autoRetry = AutoRetry(peer: peer, step: step, retriesDone: 0, limit: 3)
                        a.activity = .retrying(step, retriesDone: 0, limit: 3)
                    case .failed:
                        state.session = nil
                        state.lastEnding = SessionEnding(
                            peer: peer, source: .init("demo"), cause: .failed(failure))
                        a.activity = .ended(.init(cause: .cast(.failed(failure))))
                    }
                    for order in [[a, b], [b, a]] {
                        state.cars = order
                        for copy in [CastCopy.chineseSimplified, .english] {
                            let context = "\(phase) moved=\(moved) sameName=\(sameName) first=\(order[0].id)"
                            let page = deck(state, copy: copy)
                            let first = try XCTUnwrap(page.featured, context)
                            XCTAssertEqual(first.id, a.id, context)
                            XCTAssertEqual(page.others.map(\.id), [b.id], context)
                            let target = a.receiver?.peer ?? peer
                            XCTAssertEqual(first.details, .receiver(target.id, target), context)
                            XCTAssertEqual(
                                page.others.first?.details, .receiver(old, b.receiver?.peer), context)
                            XCTAssertTrue(page.others.allSatisfy { !$0.hasStop && !$0.hostsSession }, context)
                            if phase == .failed {
                                XCTAssertNil(page.stop, context)
                                XCTAssertEqual(page.others.first?.state, .idle, context)
                            } else {
                                XCTAssertEqual(page.stop?.id, a.id, context)
                                XCTAssertNil(page.others.first?.actionTitle, context)
                            }
                        }
                    }
                }
            }
        }
    }

    func testAnAddressOnlyWaitMatchesOnlyThatEndpointOnTheSelectedProtocol() async throws {
        var state = try await empty()
        let target = DiscoveredPeer(id: "192.0.2.11:5", name: "A", sinkID: sink)
        let other = DiscoveredPeer(id: "192.0.2.12:5", name: "A", sinkID: sink)
        state.awaitedReceiver = .init(peer: target, state: .waiting)
        state.receivers.apply(.appeared(other), from: sink)
        XCTAssertEqual(deck(state).stop?.actionTitle, ui.copy.cancel)
        XCTAssertEqual(CastPresentation.awaitedState(of: target, state), .waiting)
        XCTAssertNil(CastPresentation.awaitedState(of: other, state))
        XCTAssertNil(
            CastPresentation.awaitedState(of: .init(id: target.id, name: "A", sinkID: .init("other")), state))
    }

    func testOverlappingAnnouncementsDoNotCreateAnExtraButtonAndANameChangeKeepsTheKey() async throws {
        var snapshot = try await empty()
        var a = car("旧名", "A")
        appear(&a, at: "192.0.2.1:5", in: &snapshot)
        snapshot.cars = [a]
        let renamed = DiscoveredPeer(id: "192.0.2.1:5", name: "新名", sinkID: sink, identity: "A")
        snapshot.receivers.apply(.updated(renamed), from: sink)
        let moved = DiscoveredPeer(id: "192.0.2.2:5", name: "新名", sinkID: sink, identity: "A")
        snapshot.receivers.apply(.appeared(moved), from: sink)
        XCTAssertEqual(snapshot.receivers.rows.count, 2)
        let page = deck(snapshot)
        XCTAssertEqual(page.featured?.id, a.id)
        XCTAssertEqual(page.featured?.title, renamed.name)
        XCTAssertEqual(page.featured?.details, .receiver(renamed.id, renamed))
        XCTAssertTrue(page.others.isEmpty)
        XCTAssertTrue(page.alternatives.isEmpty)
    }

    func testBluetoothFailureDetailsKeepTheKnownCarsKeyWhenItsAddressIsReused() async throws {
        var state = try await empty()
        var mine = car("A", "A")
        appear(&mine, at: "192.0.2.1:5", in: &state)
        state.cars = [mine]
        let original = try XCTUnwrap(mine.receiver?.peer)
        let failed = BluetoothCarCard(
            title: mine.name, subtitle: "failed", state: .failed, action: .retry, footer: nil,
            detailRowID: original.id)
        let table = BluetoothCarHome(
            card: nil, rows: [], fallbacks: [],
            table: [CarTableGroup(id: mine.id, body: .card(failed), found: false)])
        func target() -> HomeDeck.Details? {
            let page = ui.castHome(state, receiverProtocol: sink)
            return ui.homeDeck(page, cars: table, snapshot: state).featured?.details
        }
        XCTAssertEqual(target(), .receiver(original.id, original))
        var other = car("A", "B")
        appear(&other, at: original.id, in: &state)
        XCTAssertEqual(target(), .car(mine.id))
        state.receivers = ReceiverList()
        XCTAssertEqual(target(), .car(mine.id))
    }

    func testDuringAnInterruptionTheHomeHidesStaleMediaButRetainsTheSessionAndStop() async throws {
        let starting = try await DemoWorld.freeze(at: .connecting)
        let first = deck(await starting.controller.snapshot)
        XCTAssertEqual(first.featured?.showsRecovery, false)
        XCTAssertEqual(first.featured?.cancelsConnection, true)
        await starting.controller.stopCasting()

        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let session = try XCTUnwrap(snapshot.session)
        snapshot.selectedReceiverProtocol = session.peer.sinkID
        let id = try XCTUnwrap(deck(snapshot).featured).id
        let failure = CastFailure(stage: .media, reason: .connectionLost, detail: "")
        for phase in [SessionPhase.reconnecting(attempt: 1, cause: failure), .waitingForLink] {
            snapshot.session?.phase = phase
            let home = deck(snapshot)
            XCTAssertEqual(home.stop?.id, id)
            XCTAssertEqual(home.stop?.actionTitle, ui.copy.stopCasting)
            XCTAssertEqual(home.featured?.hostsSession, true)
            XCTAssertEqual(home.featured?.showsMedia, false)
            XCTAssertEqual(home.featured?.showsRecovery, true)
            XCTAssertEqual(home.featured?.stages, [])
        }
        snapshot.session = session
        snapshot.session?.presence = .recovering
        let recovering = try XCTUnwrap(deck(snapshot).featured)
        XCTAssertTrue(recovering.showsRecovery)
        XCTAssertFalse(recovering.showsMedia)
        XCTAssertEqual(recovering.subtitle, ui.copy.previewRestoring)
        snapshot.session = session
        snapshot.session?.sourceActivity = SourceActivity(isRecallingPhone: true)
        XCTAssertEqual(deck(snapshot).featured?.showsMedia, false)
        XCTAssertEqual(deck(snapshot).featured?.showsRecovery, true)
        snapshot.session = session
        XCTAssertEqual(deck(snapshot).featured?.showsMedia, true)
        XCTAssertEqual(deck(snapshot).featured?.showsRecovery, false)
        snapshot.receivers = ReceiverList()
        XCTAssertEqual(deck(snapshot).featured?.details, .receiver(session.peer.id, session.peer))
    }
}

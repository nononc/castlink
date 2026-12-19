#if DEBUG
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts

/// 模拟器定格用的界面输入。只改传给视图的值，不向控制器发起扫描、访问相册或读取用户设置。
public struct DemoScreen: Sendable {
    public enum Page: String, Sendable {
        case scan, browser, joining, cars, detail, settings, history, add, experiments
        case wallpaper, single, pair, manage, pending, studio
    }

    public let page: Page
    public let large: Bool
    public let dark: Bool
    public let english: Bool

    public init?(_ name: String) {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard let first = parts.first, let page = Page(rawValue: String(first)) else { return nil }
        let flags = Set(parts.dropFirst())
        guard flags.count == parts.count - 1, flags.isSubset(of: ["ax", "en", "dark"]) else { return nil }
        self.page = page
        large = flags.contains("ax")
        dark = flags.contains("dark")
        english = flags.contains("en")
    }

    public func freeze() async throws -> (DemoWorld, CastSnapshot) {
        let scene: DemoScene =
            switch page {
            case .browser, .detail: .castingToBrowser
            case .joining: .connecting
            default: .firstLaunch
            }
        let world = try await DemoWorld.freeze(at: scene)
        var state = await world.controller.snapshot
        if state.session != nil {
            await world.controller.stopCasting()
            try await world.waitUntil("演示会话结束") { $0.session == nil }
        }
        state.localAddresses = [.init(interfaceName: "en0", address: "10.0.0.42", prefixLength: 24)]
        let sink = SinkID("easyconn.reverse")
        func car(_ name: String, _ id: String, last: Bool = false) -> CarEntry {
            let key = ReceiverInterfaceSize.key(sinkID: sink.raw, identity: id)
            return CarEntry(
                id: key, name: name, sinkID: sink, remembered: true, isLastUsed: last, settingsKey: key,
                phoneIsOnItsNetwork: false)
        }
        var mine = car("EC_MIRROR_0002", "demo-1", last: true)
        mine.found = [.bluetooth]
        switch page {
        case .scan, .add:
            state.cars = [mine]
            state.scansForReceivers = true
            if page == .scan { state.receiverScan = .scanning(.wholeNetwork, tried: 16, total: 253) }
        case .browser, .detail:
            state.session?.source = SourceID("carplay.same-device")
            state.session?.phase = .starting(.hd1080p30)
            state.session?.throughput = .zero
        case .joining:
            var truck = car(english ? "Pickup" : "皮卡", "demo-2")
            state.receivers = ReceiverList()
            state.session?.peer = .init(id: "bluetooth", name: truck.name, sinkID: sink, origin: .bluetooth)
            state.session?.phase = .waitingForLink
            state.session?.joinWait = JoinWait(elapsedSeconds: 12, limitSeconds: 30)
            truck.activity = .joiningHotspot(elapsedSeconds: 12, limitSeconds: 30, hotspot: .saved)
            state.cars = [truck, mine]
        case .cars:
            var wagon = car(english ? "Wagon" : "旅行车", "demo-3")
            let peer = DiscoveredPeer(id: "192.0.2.8:5", name: wagon.name, sinkID: sink, identity: "demo-3")
            wagon.found = [.network]
            wagon.receiver = ReceiverRow(peer: peer, isLastUsed: false)
            state.receivers.apply(.appeared(peer), from: sink)
            state.cars = [mine, wagon, car(english ? "Family car" : "家里的车", "demo-4")]
        case .wallpaper, .single, .pair, .manage, .pending, .studio:
            state.lastReceiver = RememberedReceiver(sinkID: sink.raw, identity: "demo-1", name: mine.name)
            state.interfaceSizes[mine.id] = ReceiverInterfaceSize(pixelWidth: 1904, pixelHeight: 672)
        case .history, .settings, .experiments:
            break
        }
        return (world, state)
    }
}
#endif

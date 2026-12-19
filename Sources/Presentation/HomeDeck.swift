import CastLinkAppCore
import CastLinkCore
import CastLinkPorts

/// 首页只展开一台，其余车机保留清单里的顺序。排版不再合并车机，也不替控制器选连接路径。
public struct HomeDeck: Equatable, Sendable {
    public enum Details: Equatable, Sendable {
        case receiver(String, DiscoveredPeer?)
        case car(String)
    }

    public enum Signal: Sendable {
        case still, playable
    }

    public struct Stage: Sendable, Equatable {
        public enum Step: Sendable { case getHotspot, joinHotspot, findCar, connect, waitForPicture }
        public enum State: Sendable { case done, current, next }
        public let step: Step
        public let title: String
        public let state: State
    }

    public struct Card: Identifiable, Equatable, Sendable {
        /// 操作仍然交回产生这一行的入口（网络接收端、已保存车机或蓝牙连接器）。
        public let group: CarTableGroup
        public var id: String { group.id }
        public let title: String
        /// 按钮旁白用的车名。同名时也带上界面里的短记号。
        public let actionTarget: String
        public let subtitle: String
        /// 图标不单独进旁白，发现路径并进读出的状态。
        public let spokenLabel: String
        public let state: CastHomeRow.State
        public let details: Details?
        public let signal: Signal?
        public let actionTitle: String?
        public let canAct: Bool
        public let cancelsConnection: Bool
        public let connectsFromDetails: Bool
        public let hostsSession: Bool
        public let showsMedia: Bool
        /// 这次已经出过画面。中断时保留原来的空间，但不再显示实时画面和读数。
        public let showsRecovery: Bool
        public let stages: [Stage]
        /// 分步进度下方单独显示的计时。没有步骤时，计时仍保留在状态文字中。
        public let joinWait: JoinWait?
        public let footer: String?

        public var hasStop: Bool { group.hasStop }

        /// 主卡没有分步进度或恢复画面时，才在标题旁标出正在等待。
        public var showsTitleActivity: Bool { state == .busy && stages.isEmpty && !showsRecovery }

        /// 蓝牙交接有四个实际步骤。主卡保留当前步骤：取热点时先收起查找，开始查找后收起已完成的取热点。
        public var visibleStages: [Stage] {
            guard stages.count == 4 else { return stages }
            return stages[2].state == .next ? [stages[0], stages[1], stages[3]] : Array(stages.suffix(3))
        }
    }

    public let featured: Card?
    public let others: [Card]
    public let alternatives: [Card]
    public let addCar: AddCarRow?
    public let offersShortcuts: Bool

    /// 「停止」只在底部出现一次。连蓝牙、等车重新出现时「取消」各有自己的去处。
    public var stop: Card? { featured.flatMap { $0.hasStop ? $0 : nil } }
}

extension CarTableGroup {
    fileprivate var hasStop: Bool {
        switch body {
        case .row(let row): row.action == .stop || row.action == .stopWaiting
        case .card(let card): card.action == .stop
        }
    }

    fileprivate var name: String {
        switch body {
        case .row(let row): row.title
        case .card(let card): card.title
        }
    }

    fileprivate var state: CastHomeRow.State {
        switch body {
        case .row(let row): row.state
        case .card(let card): card.state
        }
    }

    fileprivate func hostsSession(_ home: CastHome) -> Bool {
        guard case .row(let row) = body else { return false }
        return row.action == .stop && row.id == home.liveStatsRowID
    }
}

extension CastPresentation {
    public func homeDeck(
        _ home: CastHome, cars: BluetoothCarHome, snapshot: CastSnapshot,
        savedWiFi: [String: CarWiFiSummary] = [:]
    ) -> HomeDeck {
        // 车机表不能和合并前的 rows、card 再拼一遍。浏览器和自动搜索不属于「发现的车机」。
        func wrap(_ row: CastHomeRow) -> CarTableGroup {
            let found = home.mode == .cars && row.receiver != nil && !cars.fallbacks.contains(row)
            return CarTableGroup(id: row.id, body: .row(row), found: found, links: found ? [.wifi] : [])
        }
        var groups: [CarTableGroup]
        var fallback: [CarTableGroup] = []
        if home.mode == .browser {
            groups = home.rows.map(wrap)
        } else {
            if let table = cars.table {
                groups = table
            } else {
                groups = cars.rows.map(wrap)
                if let card = cars.card {
                    let heard = card.action == .start && card.state == .idle
                    groups.insert(
                        CarTableGroup(
                            id: CarTableGroup.unattributedID, body: .card(card), found: heard,
                            links: heard || card.action == .stop ? [.bluetooth] : [],
                            inUse: card.action == .stop ? .bluetooth : nil), at: 0)
                }
            }
            for row in cars.fallbacks {
                let item = wrap(row)
                if item.hasStop || row.state == .failed {
                    groups.append(item)
                } else {
                    fallback.append(item)
                }
            }
        }
        let byID = Dictionary(snapshot.cars.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = Dictionary(groups.map { ($0.name, 1) }, uniquingKeysWith: +)
        let duplicates = Set(names.compactMap { name, count in count > 1 ? name : nil })
        // 会话、蓝牙取热点、等车、失败都可能发生在第二行或清单外。不要把第一行误当成正在办的那一台。
        let working = groups.firstIndex { $0.hostsSession(home) } ?? groups.firstIndex(where: \.hasStop)
        let selected =
            working ?? groups.firstIndex { $0.state == .failed } ?? groups.firstIndex { group in
                byID[group.id]?.isBeingDeleted != true && (group.found || groups.count == 1)
            } ?? groups.indices.first
        let hasWork = working != nil
        func item(_ group: CarTableGroup, featured: Bool, alternative: Bool = false) -> HomeDeck.Card {
            let car = byID[group.id]
            let hosts = group.hostsSession(home)
            let busy = hasWork && !featured
            let duplicate = duplicates.contains(group.name)
            let mayShowSignal =
                featured && home.mode == .cars && group.state == .idle && !home.localNetworkDenied
            let sentVideo = (snapshot.session?.throughput.totalFrames ?? 0) > 0
            let showsMedia =
                hosts && (group.state == .live || group.state == .away)
                && snapshot.session?.presence != .recovering
            let details: HomeDeck.Details?
            let enabled: Bool
            let starts: Bool
            let title: String
            let footer: String?
            var status: String
            switch group.body {
            case .row(let row):
                enabled = group.hasStop || (row.canAct && car?.isBeingDeleted != true)
                // 车机连上后常会撤掉广播。点详情时仍带走这一台，之后有别的会话也不换目标。
                let waitingFor = snapshot.homeWait.flatMap { $0.homeRowID == row.id ? $0.peer : nil }
                let peer =
                    row.receiver?.peer
                    ?? waitingFor
                    ?? [
                        snapshot.session?.peer, snapshot.autoRetry?.peer,
                        snapshot.failedPeer,
                    ].compactMap { $0 }.first { $0.id == row.id }
                if peer?.origin == .bluetooth, let key = car?.settingsKey {
                    details = .car(key)
                } else {
                    details = .receiver(row.id, peer)
                }
                starts = row.action == .start && row.receiver != nil
                status = hosts ? home.cardStatus ?? row.subtitle : row.subtitle
                if hosts, sentVideo, case .reconnecting? = snapshot.session?.phase {
                    // 重试次数留在详情中，主卡保持单行，避免每次重连都推下方的控件。
                    status = copy.homeReconnecting
                } else if hosts, row.state == .live, let session = snapshot.session {
                    if session.presence == .recovering {
                        status = copy.previewRestoring
                    } else if home.mode == .cars, session.audio != .displaced,
                        case .streaming(let format) = session.phase
                    {
                        status = copy.alongside(copy.homeCasting, "\(format.width) × \(format.height)")
                    }
                }
                footer = home.mode == .browser ? copy.carBrowserSubtitle : nil
                switch row.action {
                case .start: title = featured || alternative ? copy.startCasting : copy.tabCast
                case .retry: title = copy.retry
                case .stop: title = row.state == .busy && !sentVideo ? copy.cancel : copy.stopCasting
                case .stopWaiting: title = copy.cancel
                case .setWiFi:
                    let saved = peer.flatMap { savedWiFi[Self.wifiKey(for: $0)] } != nil
                    if home.mode == .browser {
                        title = saved ? copy.browserChangeWiFi : copy.browserSetWiFi
                    } else {
                        title = saved ? copy.changeWiFi : copy.setWiFi
                    }
                case .chooseCertificate(let replacing):
                    title = replacing ? copy.certificateReplace : copy.certificateImport
                }
            case .card(let card):
                enabled = group.hasStop || (card.canAct && car?.isBeingDeleted != true)
                if let id = card.detailRowID {
                    let key = card.detailCarKey ?? car?.settingsKey
                    let listed = snapshot.receivers.rows.first {
                        $0.peer.id == id && (key == nil || key == Self.wifiKey(for: $0.peer))
                    }
                    if listed == nil, let key {
                        // 原地址已换车：仍然能打开原车的设置，不跟随地址切换详情。
                        details = .car(key)
                    } else {
                        details = .receiver(id, listed?.peer)
                    }
                } else {
                    details = card.detailCarKey.map(HomeDeck.Details.car)
                }
                starts = card.action == .start || card.action == .joinAndCast
                status = card.subtitle
                // 多车列表下面已有连接帮助，通用建议放在那里；某台车自己的操作提示仍随卡显示。
                footer = !featured && card.footer == copy.searchHintOverBluetooth ? nil : card.footer
                switch card.action {
                case .stop: title = copy.cancel
                case .retry, .retryJoin: title = copy.retry
                case .start, .joinAndCast:
                    if !featured {
                        title = group.found ? copy.tabCast : copy.connect
                    } else if !group.found, car?.phoneIsOnItsNetwork == true {
                        title = copy.tryConnecting
                    } else if !group.found, let key = card.detailCarKey,
                        let summary = savedWiFi[key], summary.countsAsOnRecord
                    {
                        title = copy.joinAndCast
                    } else {
                        title = copy.startCasting
                    }
                }
            }
            if group.state == .idle, group.found, !duplicate,
                status == copy.notCasting || status == copy.lastUsed || status == copy.bluetoothHeard
            {
                let method =
                    group.links.count > 1
                    ? copy.discovered
                    : group.links.contains(.wifi) ? copy.foundOnWiFi : copy.bluetoothHeard
                status =
                    car?.isLastUsed == true || status == copy.lastUsed
                    ? copy.alongside(method, copy.lastUsed) : method
            }
            let stages =
                featured && group.hasStop && !sentVideo && group.state == .busy
                ? connectionStages(
                    activity: car?.activity, phase: snapshot.session?.phase,
                    discovered: car?.found.contains(.network) == true) : []
            let joinWait = stages.isEmpty ? nil : snapshot.session?.joinWait
            if let joinWait,
                status == copy.bluetoothJoining(waited: joinWait.elapsedSeconds, of: joinWait.limitSeconds)
            {
                // 只缩短主卡。详情沿用原始行，等待上限和秒数由下方计时栏显示和朗读。
                status = copy.bluetoothJoining
            }
            // 同名车的地址可能互换。显示短记号，真正的操作仍按接收端或清单键分派。
            var actionTarget = group.name
            if duplicate {
                let tag = "#\(IdentityDigest.of(group.id).suffix(6))"
                status = copy.alongside(tag, status)
                actionTarget = copy.alongside(group.name, tag)
            }
            var spoken = status
            if let method = spokenHowFound(group), !status.contains(method) {
                if status.hasPrefix(copy.discovered) {
                    spoken = method + status.dropFirst(copy.discovered.count)
                } else {
                    spoken = copy.alongside(method, status)
                }
            }
            let spokenLabel = copy.spoken(group.name) + copy.spokenPause + copy.spoken(spoken)
            // 只缩短浏览器主卡上最初的等待提示。详情、旁白和随后可能出现的 Wi-Fi 操作建议保留原句。
            let browserStarting = featured && home.mode == .browser && group.state == .busy && !sentVideo
            if browserStarting, status == copy.statusWaitingForInCar {
                status = copy.homeBrowserWaiting
            }
            let signal: HomeDeck.Signal? =
                mayShowSignal && starts ? (group.found && enabled ? .playable : .still) : nil
            let connectsFromDetails: Bool
            if case .card(let source) = group.body, case .car = details {
                connectsFromDetails =
                    !featured && !group.found && source.action == .joinAndCast
                    && group.state == .idle && !busy
            } else {
                connectsFromDetails = false
            }
            return HomeDeck.Card(
                group: group, title: group.name, actionTarget: actionTarget, subtitle: status,
                spokenLabel: spokenLabel, state: group.state, details: details,
                signal: signal, actionTitle: busy ? nil : title, canAct: enabled && !busy,
                cancelsConnection: group.hasStop && group.state == .busy && !sentVideo,
                connectsFromDetails: connectsFromDetails,
                hostsSession: hosts, showsMedia: showsMedia,
                showsRecovery: hosts && sentVideo && !showsMedia, stages: stages, joinWait: joinWait,
                footer: browserStarting ? copy.homeBrowserHint : footer)
        }
        let featured = selected.flatMap { index -> HomeDeck.Card? in
            let group = groups[index]
            // 同名不突出任意一台。正在连接/投屏、刚失败的那一台已有确定的目标，照常展开。
            if group.state == .idle, duplicates.contains(group.name) { return nil }
            return item(groups.remove(at: index), featured: true)
        }
        let available = home.certificateIssue?.hidesReceivers != true && !home.localNetworkDenied
        return HomeDeck(
            featured: featured, others: groups.map { item($0, featured: false) },
            alternatives: fallback.map { item($0, featured: false, alternative: true) },
            addCar: available && !hasWork && cars.addCar?.canAct == true ? cars.addCar : nil,
            offersShortcuts: available)
    }

    /// 只有车机清单明确说了路径时才画步骤；不靠计时器前进，不把直连说成先向蓝牙要热点。
    func connectionStages(activity: CarActivity?, phase: SessionPhase?, discovered: Bool = false)
        -> [HomeDeck.Stage]
    {
        let steps: [HomeDeck.Stage.Step]
        let hotspot: [HomeDeck.Stage.Step] = [.joinHotspot, .findCar, .waitForPicture]
        let current: Int
        switch activity {
        case .bluetooth(let step):
            steps = [.getHotspot] + hotspot
            current = step == .handing ? 1 : 0
        case .joiningHotspot(_, _, let source):
            steps = source == .fromBluetooth ? [.getHotspot] + hotspot : hotspot
            current = steps.count - 3
        case .locating(let source):
            steps = source == .fromBluetooth ? [.getHotspot] + hotspot : hotspot
            current = steps.count - 2
        case .session(let route):
            switch route {
            case .presentNetwork:
                steps = discovered ? [.findCar, .connect, .waitForPicture] : [.connect, .waitForPicture]
            case .savedHotspot, .hotspotFromBluetooth:
                steps = route == .hotspotFromBluetooth ? [.getHotspot] + hotspot : hotspot
            }
            switch phase {
            case .connecting: current = steps.count - 2
            case .starting: current = steps.count - 1
            default: return []
            }
        default: return []
        }
        return steps.enumerated().map { index, step in
            let title: String =
                switch step {
                case .getHotspot: copy.getHotspotStep
                case .joinHotspot: copy.joinHotspotStep
                case .findCar: copy.findCarStep
                case .connect: copy.connectCarStep
                case .waitForPicture: copy.waitForPictureStep
                }
            return HomeDeck.Stage(
                step: step, title: title, state: index < current ? .done : index == current ? .current : .next
            )
        }
    }
}

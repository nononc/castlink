#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkPresentation
import SwiftUI

/// 车名和操作是两个不相交的按钮。清单重排时，详情带走的是点的那一行，投屏也只用那一行的目标。
@MainActor
struct HomeCarCard: View {
    @ObservedObject var model: CastViewModel
    let card: HomeDeck.Card
    var featured = false
    var wide = false
    var preview: CastPreview?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if featured {
            let stacked = card.cancelsConnection && typeSize.isAccessibilitySize
            let cancelByTimer = stacked && !card.stages.isEmpty
            let heading =
                stacked
                ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            VStack(spacing: 0) {
                heading {
                    identity()
                    if card.cancelsConnection && !cancelByTimer {
                        HomeActionButton(model: model, card: card, compact: true)
                            .padding(.bottom, stacked || card.showsTitleActivity ? 0 : 6)
                    }
                }
                .padding(.leading, 3)
                .padding(.trailing, card.cancelsConnection ? 1 : 3)
                .frame(minHeight: CastLayout.identityHeight)
                if let signal = card.signal {
                    CastArtwork(signal: signal, replayLabel: model.copy.signalReplay)
                        .frame(maxWidth: wide ? 209 : 268)
                        .padding(.top, wide ? 8 : 25)
                        .padding(.bottom, wide ? 15 : 29)
                        .id(card.id)
                }
                if !card.stages.isEmpty {
                    ConnectionStages(stages: card.visibleStages, wait: card.joinWait, copy: model.copy) {
                        if cancelByTimer { HomeActionButton(model: model, card: card, compact: true) }
                    }
                    .id(card.id)
                }
                if let preview {
                    Group {
                        if model.showsPreview {
                            CastPreviewView(model: model, preview: preview)
                                .id(preview.castNumber)
                        } else {
                            FullScreenButton(model: model, preview: preview)
                        }
                    }
                    .padding(.top, 11)
                }
                if !card.hasStop {
                    VStack(spacing: 10) {
                        controls(compact: false)
                    }
                    .padding(.top, card.signal == nil ? 16 : 0)
                }
            }
            .padding(.top, wide ? 8 : 14)
            .padding(.bottom, bottomInset)
        } else {
            let stacked = typeSize.isAccessibilitySize || card.hasForm || card.isLongAction
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if !stacked && card.actionTitle != nil && !card.connectsFromDetails {
                    // 先收起箭头旁的留白，再省去装饰车图；保留车名、发现方式和独立按钮。
                    ViewThatFits(in: .horizontal) {
                        identity().padding(.trailing, 32)
                        identity()
                        identity(showsAvatar: false)
                    }
                } else {
                    identity()
                }
                if card.actionTitle != nil && !card.connectsFromDetails {
                    controls(compact: !stacked)
                }
            }
            .padding(.vertical, 8)
        }
    }

    private var bottomInset: CGFloat {
        if !card.stages.isEmpty { return 0 }
        if wide { return 12 }
        if preview != nil { return model.showsPreview ? 21 : 18 }
        return 17
    }

    private func identity(showsAvatar: Bool = true) -> some View {
        HomeCarIdentity(card: card, copy: model.copy, featured: featured, showsAvatar: showsAvatar) {
            if let details = card.details { model.openHomeDetails(details) }
        }
    }

    @ViewBuilder private func controls(compact: Bool) -> some View {
        if card.hasForm {
            Button(model.copy.fillInHotspot) { model.fillHotspot(for: card) }
                .buttonStyle(CastButtonStyle(kind: .primary))
                .accessibilityLabel(model.copy.action(model.copy.fillInHotspot, on: card.actionTarget))
                .disabled(!card.canAct)
        }
        HomeActionButton(model: model, card: card, compact: compact)
    }
}

/// 每一段都来自快照。英文或大号字放不下时，保留原词，改为纵排。
struct ConnectionStages<Cancel: View>: View {
    let stages: [HomeDeck.Stage]
    let wait: JoinWait?
    let copy: CastCopy
    @ViewBuilder let cancel: () -> Cancel
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var began = Date()
    private var colors: CastPalette { CastPalette(scheme: scheme) }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(stages.indices, id: \.self) { index in
                        VStack(spacing: 17) {
                            mark(index)
                            Text(stages[index].title)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 6)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .foregroundStyle(tint(index))
                        .background {
                            if index < stages.count - 1 {
                                connector(completed: stages[index].state == .done)
                            }
                        }
                    }
                }
                // 只收回首尾的留白。等宽列之间的 12 点也要计入横排所需宽度。
                .padding(.horizontal, -6)
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(stages.indices, id: \.self) { index in
                        HStack(spacing: 14) {
                            mark(index)
                            Text(stages[index].title).fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(tint(index))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .castFont(14.5, weight: .medium)
            .padding(.top, typeSize.isAccessibilitySize ? 22 : 35)
            .padding(.bottom, 22)
            .accessibilityHidden(true)
            .frame(minHeight: 141)
            Group {
                if let wait {
                    timing(elapsed: wait.elapsedSeconds, detail: copy.connectionLimit(wait.limitSeconds))
                } else {
                    TimelineView(.periodic(from: began, by: 1)) { tick in
                        timing(elapsed: max(0, Int(tick.date.timeIntervalSince(began))), detail: route)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, typeSize.isAccessibilitySize ? 14 : 0)
            .padding(.bottom, 11)
            .frame(minHeight: 79)
            .overlay(alignment: .top) { colors.hairline.frame(height: 1) }
        }
        .padding(.horizontal, 3)
    }

    @ViewBuilder private func timing(elapsed: Int, detail: String) -> some View {
        let summary = AdaptiveValueLine {
            HStack(spacing: 8) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(colors.info).accessibilityHidden(true)
                }
                Text(copy.connectionElapsed(elapsed))
            }
        } value: {
            Text(detail).foregroundStyle(colors.info)
        }
        .castFont(15, weight: .medium).monospacedDigit()
        .accessibilityElement(children: .combine)
        if typeSize.isAccessibilitySize {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    summary
                    cancel().fixedSize()
                }
                VStack(alignment: .leading, spacing: 10) {
                    summary
                    cancel()
                }
            }
        } else {
            summary
        }
    }

    private var route: String {
        if stages.last?.state == .current { return copy.waitForPictureStep }
        if stages.first?.step == .getHotspot { return copy.viaBluetooth }
        if stages.first?.step == .joinHotspot { return copy.findCarStep }
        return copy.viaLocalNetwork
    }

    private func connector(completed: Bool) -> some View {
        GeometryReader { area in
            let center = area.size.width / 2
            Path { path in
                path.move(to: CGPoint(x: center + 32, y: 24))
                path.addLine(to: CGPoint(x: max(center + 32, center * 3 - 32), y: 24))
            }
            .stroke(
                completed ? colors.highlight : colors.info.opacity(0.45),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: completed ? [] : [3, 6]))
        }
    }

    private func tint(_ index: Int) -> Color {
        switch stages[index].state {
        case .current: colors.highlight
        case .done: colors.info
        case .next: colors.faint
        }
    }

    private func mark(_ index: Int) -> some View {
        let stage = stages[index]
        let active = stage.state == .current
        let done = stage.state == .done
        return ZStack {
            Circle().fill(done ? colors.action : active ? colors.soft : colors.muted)
            if active {
                Circle().stroke(colors.highlight.opacity(0.14), lineWidth: 3.5).padding(-4)
                Circle().trim(from: 0, to: 0.7).stroke(
                    colors.highlight, style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                )
                .rotationEffect(.degrees(-90)).padding(-4)
            }
            symbol(stage).foregroundStyle(done ? .white : tint(index))
        }
        .frame(width: 48, height: 48)
        .overlay(alignment: .bottomTrailing) {
            if done {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 17, height: 17)
                    .background(colors.dot, in: Circle())
                    .overlay(Circle().stroke(colors.card, lineWidth: 2))
            }
        }
    }

    /// 只有当前图标按帧重画。连接步骤、计时和完成标记都不随动效推进。
    @ViewBuilder private func symbol(_ stage: HomeDeck.Stage) -> some View {
        if stage.state == .current, scenePhase == .active, !reduceMotion,
            stage.step == .joinHotspot || stage.step == .findCar || stage.step == .waitForPicture
        {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                ConnectionStageSymbol(
                    step: stage.step,
                    phase: HomeTitleLayout.ripplePhase(at: tick.date.timeIntervalSinceReferenceDate))
            }
        } else {
            ConnectionStageSymbol(step: stage.step)
        }
    }
}

/// 一圈和标题旁的搜索波纹一样长。没有相位时用原来的静态符号。
struct ConnectionStageSymbol: View {
    let step: HomeDeck.Stage.Step
    var phase: Double?

    var body: some View {
        Group {
            switch step {
            case .getHotspot:
                BluetoothMark().frame(width: 14, height: 24)
            case .joinHotspot, .connect:
                if let phase {
                    Image(systemName: "wifi").mask { signal(at: phase) }
                } else {
                    Image(systemName: "wifi")
                }
            case .findCar:
                if let phase {
                    SearchingMark.Ripples(phase: phase, side: 28)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
            case .waitForPicture:
                Image(systemName: "airplayvideo")
                    .overlay {
                        if let phase {
                            Capsule()
                                .frame(width: 15, height: 1.8)
                                .offset(y: -7 + 7 * phase)
                                .opacity(sin(.pi * phase))
                        }
                    }
            }
        }
        .font(.system(size: 21, weight: .medium))
        .frame(width: 28, height: 28)
    }

    /// 沿 Wi-Fi 原图的弧线从内到外依次提亮，底部的点常亮。
    private func signal(at phase: Double) -> RadialGradient {
        func band(_ delay: Double) -> Color {
            let t = min(1, max(0, (phase - delay) / 0.68))
            let brightness = sin(.pi * t)
            return .white.opacity(0.35 + 0.65 * brightness * brightness)
        }
        return RadialGradient(
            colors: [.white, band(0), band(0.16), band(0.32)],
            center: .bottom, startRadius: 2, endRadius: 18)
    }
}

struct CarAvatar: View {
    let found: Bool
    var showsDot = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = CastPalette(scheme: scheme)
        Image(systemName: "car")
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(found ? colors.highlight : colors.faint)
            .frame(width: 44, height: 44)
            .background(found ? colors.soft : colors.muted, in: RoundedRectangle(cornerRadius: 15))
            .overlay(alignment: .bottomTrailing) {
                if found && showsDot {
                    Circle().fill(colors.dot).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(colors.card, lineWidth: 2))
                }
            }
            .accessibilityHidden(true)
    }
}

struct HomeCarIdentity: View {
    let card: HomeDeck.Card
    let copy: CastCopy
    let featured: Bool
    var showsAvatar = true
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if card.details != nil {
            Button(action: open) { label }
                .buttonStyle(.plain)
                .accessibilityLabel(card.spokenLabel)
                .accessibilityHint(copy.cardDetails)
        } else {
            label.accessibilityElement(children: .ignore).accessibilityLabel(card.spokenLabel)
        }
    }

    private var label: some View {
        let colors = CastPalette(scheme: scheme)
        let activity = featured && card.showsTitleActivity
        return HStack(spacing: 6) {
            if !featured && showsAvatar && !typeSize.isAccessibilitySize {
                CarAvatar(found: card.group.found).padding(.trailing, 10)
            }
            VStack(alignment: .leading, spacing: featured ? 5 : 4) {
                HStack(spacing: featured ? 10 : 9) {
                    Text(card.title)
                        .castFont(featured ? 22 : 17, weight: featured ? .bold : .semibold)
                        .lineLimit(typeSize.isAccessibilitySize || !showsAvatar ? nil : 2)
                        .foregroundStyle(colors.ink)
                    if activity {
                        ProgressView().controlSize(.small).tint(colors.highlight)
                            .fixedSize().accessibilityHidden(true)
                    }
                    if !card.group.links.isEmpty && !card.showsRecovery {
                        CarLinkIcons(links: card.group.links, inUse: card.group.inUse)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .fixedSize()
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if featured && !activity && !typeSize.isAccessibilitySize {
                        Circle().fill(statusColor).frame(width: 10, height: 10)
                            .alignmentGuide(.firstTextBaseline) { $0.height + 1 }
                    }
                    Text(
                        activity && typeSize.isAccessibilitySize
                            ? card.subtitle : LiveStatsLines.wrappingAtParts(card.subtitle)
                    )
                    .castFont(featured ? 14.5 : 14)
                    .foregroundStyle(card.state == .failed ? colors.stop : colors.info)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if card.details != nil && !card.cancelsConnection {
                HStack(spacing: 4) {
                    if featured && typeSize <= .xLarge { Text(copy.cardLink).castFont(14.5, weight: .medium) }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                }
                .foregroundStyle(colors.info)
                .padding(.bottom, featured ? 8 : 0)
                .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var statusColor: Color {
        let colors = CastPalette(scheme: scheme)
        if card.showsRecovery { return .orange }
        switch card.state {
        case .failed: return colors.stop
        case .away, .recovering: return .orange
        case .busy, .live: return colors.dot
        case .idle: return card.group.found ? colors.dot : colors.info
        }
    }
}

extension HomeDeck.Card {
    fileprivate var hasForm: Bool {
        guard case .card(let card) = group.body else { return false }
        return card.fillsHotspotFor != nil
    }

    fileprivate var isLongAction: Bool {
        guard case .row(let row) = group.body else { return false }
        switch row.action {
        case .chooseCertificate, .setWiFi: return true
        default: return false
        }
    }

    fileprivate var choosesCertificate: Bool {
        if case .row(let row) = group.body, case .chooseCertificate = row.action { return true }
        return false
    }

    fileprivate var actionSymbol: String {
        switch group.body {
        case .row(let row):
            switch row.action {
            case .retry: return "arrow.clockwise"
            case .chooseCertificate: return "doc.badge.plus"
            case .setWiFi: return "wifi"
            case .stop, .stopWaiting: return cancelsConnection ? "xmark.circle" : "stop.circle"
            case .start: return "airplayvideo"
            }
        case .card(let card):
            switch card.action {
            case .retry, .retryJoin: return "arrow.clockwise"
            case .start, .joinAndCast: return "airplayvideo"
            case .stop: return "xmark.circle"
            }
        }
    }
}

@MainActor
struct HomeActionButton: View {
    @ObservedObject var model: CastViewModel
    let card: HomeDeck.Card
    var compact = false

    var body: some View {
        if let title = card.actionTitle {
            Button(role: card.hasStop && !card.cancelsConnection ? .destructive : nil) {
                model.performHomeAction(card)
            } label: {
                if compact {
                    Text(title).fixedSize()
                } else {
                    Label(title, systemImage: card.actionSymbol)
                }
            }
            .buttonStyle(
                CastButtonStyle(
                    kind: card.cancelsConnection
                        ? .cancel
                        : card.hasStop ? .stop : compact ? .compact : card.hasForm ? .secondary : .primary)
            )
            .accessibilityLabel(model.copy.action(title, on: card.actionTarget))
            .disabled(!card.canAct || (card.choosesCertificate && model.certificateReading))
        }
    }
}

extension CastViewModel {
    /// 其他车机中未发现的一台由详情页接手。只接着投点选的记忆项，列表重排不会改成另一台。
    func offlineHomeTarget(for key: String) -> HomeDeck.Card? {
        guard snapshot.session == nil else { return nil }
        let home = castHome
        let deck = presentation.homeDeck(
            home, cars: carsAtHome(home), snapshot: snapshot, savedWiFi: carWiFiSummaries)
        guard deck.offersShortcuts, deck.stop == nil else { return nil }
        let cards = [deck.featured].compactMap { $0 } + deck.others
        return cards.first { item in
            guard case .card(let card) = item.group.body else { return false }
            return item.details == .car(key) && !item.group.found && card.action == .joinAndCast
                && item.state == .idle && item.group.carID != nil && item.actionTitle != nil
        }
    }

    func openHomeDetails(_ details: HomeDeck.Details) {
        switch details {
        case .receiver(let id, let peer):
            castPath.append(.receiverDetails(id, peer.map(TappedReceiver.init)))
        case .car(let key):
            castPath.append(.carDetails(key))
        }
    }

    func fillHotspot(for item: HomeDeck.Card) {
        guard item.canAct, case .card(let card) = item.group.body, let receiver = card.fillsHotspotFor else {
            return
        }
        if let car = item.group.carID {
            showWiFiEditor(for: receiver.peer, thenCastCar: car)
        } else {
            showWiFiEditor(for: receiver.peer, thenCast: receiver)
        }
    }

    func performHomeAction(_ item: HomeDeck.Card) {
        guard item.canAct, item.actionTitle != nil else { return }
        switch item.group.body {
        case .card(let card):
            switch card.action {
            case .start, .retry: connectBluetoothCar()
            case .stop: stopBluetoothCar()
            case .joinAndCast, .retryJoin:
                if let car = item.group.carID { cast(toCar: car) } else { joinCarHotspotAndCast() }
            }
        case .row(let row):
            switch row.action {
            case .start:
                if let receiver = row.receiver { cast(to: receiver) }
            case .stop: stopCasting()
            case .stopWaiting: stopWaitingForReceiver()
            case .retry(let target): retry(target)
            case .setWiFi:
                let failed = row.state == .failed
                showWiFiEditor(
                    for: row.receiver?.peer ?? snapshot.failedPeer, thenRetry: failed,
                    thenCast: failed ? nil : row.receiver)
            case .chooseCertificate:
                guard !certificateReading else { return }
                chooseCertificateFiles(thenCasting: row.id)
            }
        }
    }
}
#endif

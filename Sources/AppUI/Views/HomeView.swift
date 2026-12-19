#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 投屏首页：一张主卡、其他车机和连接方式。开始后把唯一的取消或停止操作固定在列表下沿。
@MainActor
struct HomeView: View {
    @ObservedObject var model: CastViewModel
    @Binding var showsManualEntry: Bool
    /// 一台车机都还没找到、已经搜了 8 秒：「正在搜索车机」下面说一句怎么连。
    @State private var searchedAWhile = false
    @Environment(\.openURL) private var openURL
    @Environment(\.isCompactHeight) private var isCompactHeight
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @State private var showsHistory = false
    @State private var showsHelp = false
    private var colors: CastPalette { CastPalette(scheme: scheme) }
    /// 整屏操作那一页开着时，首页照它打开那一刻的排法定住（竖着排还是横着排）：那一页显示的是卡片预览的同一个
    /// 显示层，这时手机真转了方向、首页跟着重排的话，预览那一块换了地方、被重新建一遍，那一页就跟着收起了。
    /// 那一页没开着时为 nil，照手机此刻的方向排。
    @State private var arrangementWhileOperating: Bool?

    /// 列表顶上那一行大字（标题）此刻的情形、它多高、列表从顶上滚过去没有、导航栏的下沿在哪：导航栏里的小标题照
    /// 它们露不露（`HomeTitleLayout.showsSmallTitle`）。
    @State private var largeTitleRow = HomeTitleLayout.LargeTitleRow.notYetSeen
    @State private var largeTitleHeight: CGFloat?
    @State private var hasScrolledPastLargeTitle = false
    @State private var barBottom: CGFloat?

    /// 这一刻照不照横放来排（iPhone 横着：高度紧）。
    private var arrangesWide: Bool { arrangementWhileOperating ?? isCompactHeight }
    private static let wideListWidth: CGFloat = 460 + 2 * CastLayout.gutter

    var body: some View {
        let home = model.castHome
        let cars = model.carsAtHome(home)
        let deck = model.presentation.homeDeck(
            home, cars: cars, snapshot: model.snapshot, savedWiFi: model.carWiFiSummaries)
        let wide = arrangesWide
        // 断线不拆掉全屏共用的显示层；原位盖住旧画面，停止订阅读数。
        let keepsSpace = deck.featured?.showsMedia == true || deck.featured?.showsRecovery == true
        let keepDisplay = model.previewOperation.isOpen && deck.featured?.hostsSession == true
        let preview = keepsSpace || keepDisplay ? home.operationPreview : nil
        let side = wide && preview != nil && home.preview != nil
        let split =
            wide && !side && !typeSize.isAccessibilitySize && deck.featured != nil
            && (!deck.others.isEmpty || deck.addCar != nil)
        let searching = model.presentation.showsSearchingInTitle(model.bluetoothCarConnection, home: home)
        let ownTitle = !wide && HomeTitleStyle.drawsOwnTitle
        HStack(spacing: 0) {
            ScrollViewReader { reader in
                list(
                    home, cars: cars, deck: deck, preview: side ? nil : preview, split: split,
                    title: ownTitle ? (model.copy.homeTitle, searching) : nil
                )
                .onChange(of: deck.stop?.id) { id in
                    // 从长列表末尾选的车现在是主卡。只在开始时定位一次，读数和发现结果刷新不抢滚动。
                    if id != nil { reader.scrollTo(Anchor.featured, anchor: .top) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let stop = deck.stop, !stop.cancelsConnection {
                    HomeActionButton(model: model, card: stop)
                        .id(stop.id)
                        .padding(.horizontal, CastLayout.gutter)
                        // 竖放时给停止按钮上方留白，避免下一组只露出一截圆角。
                        .padding(.top, wide ? 5 : 30)
                        .padding(.bottom, wide ? 5 : 36)
                        .background(colors.backdrop)
                }
            }
            .frame(maxWidth: wide && !side && !split ? Self.wideListWidth : .infinity)
            if side, let preview {
                CastPreviewColumn(model: model, preview: preview)
            } else if split {
                ScrollView {
                    LazyVStack(spacing: 16) { otherSections(home, cars: cars, deck: deck) }
                        .padding(.horizontal, CastLayout.gutter)
                        .padding(.vertical, 6)
                }
                .bouncesOnlyWhenTaller()
            }
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(colors.ink)
        .background(colors.backdrop.ignoresSafeArea())
        // 导航栏的下沿：这一块内容的上沿（内容让着导航栏排）；它要是伸到导航栏底下，就是上面让出来的那一段
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: HomeBarBottomKey.self,
                    value: proxy.frame(in: .global).minY + proxy.safeAreaInsets.top)
            }
        )
        .onPreferenceChange(HomeBarBottomKey.self) { barBottom = $0 }
        // 那一行没有人报了（滚远了被列表收走）就是不在了，小标题露着；不照上一回报的算
        .onPreferenceChange(HomeLargeTitleReportKey.self) { report in
            largeTitleRow = largeTitleRow.afterReport(isUnderBar: report?.isUnderBar)
            if let report { largeTitleHeight = report.height }
        }
        .onChange(of: wide) { nowWide in
            if nowWide { largeTitleRow = largeTitleRow.afterTurningSideways() }
        }
        .onAppear {
            if wide { largeTitleRow = largeTitleRow.afterTurningSideways() }
        }
        // 推进去的页面的返回按钮、旁白念的页名还是它；那一行大字自己画的时候，屏上看见的标题是自己画的那两处
        .navigationTitle(model.copy.homeTitle)
        .homeTitleBar(
            model.copy.homeTitle, isSearching: searching, spoken: model.copy.cardSearching,
            showsSmallTitle: HomeTitleLayout.showsSmallTitle(
                isCompactHeight: wide, largeTitle: largeTitleRow, hasScrolledPast: hasScrolledPastLargeTitle)
        )
        #if os(iOS)
        // 自绘标题已经包含顶部操作。系统导航栏只给横放、旧系统和推进的页面使用。
        .toolbar(ownTitle ? .hidden : .visible, for: .navigationBar)
        .overlay(alignment: .top) {
            if ownTitle
                && HomeTitleLayout.showsSmallTitle(
                    isCompactHeight: false, largeTitle: largeTitleRow,
                    hasScrolledPast: hasScrolledPastLargeTitle)
            {
                HomeSmallTitle(
                    title: model.copy.homeTitle, isSearching: searching, spoken: model.copy.cardSearching,
                    isShown: true
                )
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.regularMaterial)
                .allowsHitTesting(false)
            }
        }
        #endif
        .toolbar {
            if !ownTitle {
                ToolbarItem(placement: .primaryAction) { shortcuts(deck) }
            }
        }
        .navigationDestination(isPresented: $showsHistory) { RecentCastsView(model: model) }
        .navigationDestination(isPresented: $showsHelp) {
            ConnectionHelpView(copy: model.copy, bluetooth: model.addsCars)
        }
        .onDisappear { model.certificatePageDisappeared() }
        .onChange(of: model.previewOperation.isOpen) { open in
            arrangementWhileOperating = open ? wide : nil
        }
    }

    private enum Anchor: Hashable { case featured }

    private func shortcuts(_ deck: HomeDeck) -> some View {
        HStack(spacing: 13) {
            if let add = deck.addCar {
                shortcut("plus", title: add.title) { model.showsAddCar = true }
            }
            if deck.offersShortcuts && model.diagnostics != nil {
                shortcut("clock.arrow.circlepath", title: model.copy.recentCasts) { showsHistory = true }
            }
        }
    }

    private func shortcut(_ symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(colors.ink)
                .frame(width: 44, height: 44)
                .background(colors.card, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: symbol) }
    }

    private func list(
        _ home: CastHome, cars: BluetoothCarHome, deck: HomeDeck, preview: CastPreview?, split: Bool,
        title: (text: String, isSearching: Bool)?
    ) -> some View {
        let hasLargeTitle = title != nil
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let title {
                    HStack {
                        HomeLargeTitle(
                            title: title.text, isSearching: title.isSearching,
                            spoken: model.copy.cardSearching)
                        shortcuts(deck)
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 3)
                    .padding(.top, 9)
                    .padding(.bottom, 2)
                    .frame(minHeight: 55)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: HomeLargeTitleReportKey.self,
                                value: HomeLargeTitleReport(
                                    isUnderBar: HomeTitleLayout.largeTitleIsUnderBar(
                                        largeTitleBottom: Double(proxy.frame(in: .global).maxY),
                                        barBottom: barBottom.map(Double.init)),
                                    height: proxy.size.height))
                        }
                    )
                    .onAppear { largeTitleRow = largeTitleRow.afterAppearing() }
                    .onDisappear { largeTitleRow = largeTitleRow.afterDisappearing() }
                }
                issueSections(home)
                if let card = deck.featured {
                    HomeCarCard(
                        model: model, card: card, featured: true, wide: arrangesWide, preview: preview
                    )
                    .padding(.horizontal, CastLayout.gutter)
                    .castSurface(colors)
                    if let footer = card.footer, card.stages.isEmpty {
                        note(footer)
                    }
                    if card.showsMedia || card.showsRecovery, card.state != .away,
                        let session = model.snapshot.session
                    {
                        VStack(spacing: 0) {
                            if !arrangesWide || home.preview == nil {
                                HStack {
                                    Text(model.copy.connectionStatus).castFont(17.5, weight: .bold)
                                    Spacer(minLength: 6)
                                    HomeDiagnosticsLink(model: model, peer: session.peer)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, -2)
                            }
                            Group {
                                if card.showsRecovery {
                                    HomeMetrics(
                                        readout: model.presentation.recoveringReadout, copy: model.copy)
                                } else {
                                    LiveStatsGrid(model: model).id(card.id)
                                }
                            }
                            .castSurface(colors)
                        }
                        .padding(.top, !arrangesWide && !model.showsPreview ? 5 : 0)
                    }
                }
                if home.showsBrowserAddresses {
                    BrowserAddressSection(model: model, onHome: true)
                }
                if !split && home.mode == .cars { otherSections(home, cars: cars, deck: deck) }
            }
            .id(Anchor.featured)
            .padding(.horizontal, CastLayout.gutter)
            .padding(.top, hasLargeTitle ? 0 : 6)
            .padding(.bottom, 12)
        }
        .bouncesOnlyWhenTaller()
        .startsRightBelowTheBar(hasLargeTitle || arrangesWide)
        // 大字滚没滚到导航栏底下，头一个照系统给的滚动位置：那一行自己量的位置在滚动的时候不一定跟得上
        .modifier(
            ScrolledPastTop(
                distance: CGFloat(
                    HomeTitleLayout.largeTitleHidesAfterScrolling(
                        rowHeight: largeTitleHeight.map(Double.init))),
                isPast: $hasScrolledPastLargeTitle))
    }

    @ViewBuilder private func issueSections(_ home: CastHome) -> some View {
        let copy = model.copy
        // 配件证书拿不出来，排在最前面说：没有时这一页只有这一组（`CastHome.certificateIssue`），按钮直接去选文件；
        // 这一刻读不出时给「重试」，车机照列
        if let issue = home.certificateIssue {
            VStack(spacing: 12) {
                issueLabel(
                    title: issue.title, message: issue.message, symbol: CertificateSettingsSection.symbol,
                    tint: .orange)
                CertificateImportNotes(
                    reading: issue.reading, progress: issue.progress, problem: issue.problem)
                if let action = issue.action, let title = issue.actionTitle {
                    Button(title) { performCertificateAction(action) }
                        .buttonStyle(CastButtonStyle(kind: .primary))
                        .disabled(!issue.canAct)
                }
            }
            .padding(16)
            .castSurface(colors)
            if let footer = issue.footer { note(footer) }
        }
        if home.localNetworkDenied {
            VStack(spacing: 14) {
                issueLabel(
                    title: copy.permissionTitle, message: copy.permissionBody,
                    symbol: "antenna.radiowaves.left.and.right", tint: .orange)
                if let url = SystemSettings.url {
                    Button(copy.openSettings) { openURL(url) }
                        .buttonStyle(CastButtonStyle(kind: .primary))
                }
            }
            .padding(16)
            .castSurface(colors)
        }
        if home.searchFailed, let sink = model.snapshot.selectedReceiverProtocol {
            VStack(spacing: 14) {
                issueLabel(
                    title: copy.unavailableTitle(copy.protocolName(sink)), message: copy.unavailableBody,
                    symbol: "antenna.radiowaves.left.and.right", tint: .gray)
                Button(copy.searchAgain) { model.restartDiscovery() }
                    .buttonStyle(CastButtonStyle(kind: .primary))
            }
            .padding(16)
            .castSurface(colors)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .castFont(17.5, weight: .bold)
            .foregroundStyle(colors.ink)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .castFont(14)
            .foregroundStyle(colors.info)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
    }

    @ViewBuilder private func otherSections(_ home: CastHome, cars: BluetoothCarHome, deck: HomeDeck)
        -> some View
    {
        let copy = model.copy
        if !deck.others.isEmpty {
            VStack(spacing: 0) {
                sectionTitle(deck.featured == nil ? copy.carList : copy.otherCars)
                VStack(spacing: 0) {
                    ForEach(deck.others) { card in
                        HomeCarCard(model: model, card: card)
                            .frame(
                                minHeight: deck.others.count > 2
                                    ? CastLayout.compactRowHeight : CastLayout.rowHeight
                            )
                            .overlay(alignment: .top) {
                                if card.id != deck.others.first?.id {
                                    colors.hairline.frame(height: 1)
                                        .padding(.leading, typeSize.isAccessibilitySize ? 0 : 60)
                                }
                            }
                    }
                }
                .padding(.horizontal, 17)
                .castSurface(colors)
            }
            if deck.stop?.cancelsConnection == true, deck.others.contains(where: { $0.details != nil }) {
                note(copy.otherCarsWhileConnecting)
            }
            ForEach(deck.others) { card in
                if let footer = card.footer {
                    note(footer)
                }
            }
        }
        if case .below(let line) = cars.bluetoothPermission {
            BluetoothSettingsLine(text: line).padding(16).castSurface(colors)
        }
        if cars.searching && deck.featured == nil && deck.others.isEmpty {
            searchSection(home, cars: cars)
        }
        // 有步骤的主卡已经列出当前进度与等待上限。
        if let notice = cars.notice, deck.featured?.joinWait == nil {
            Label(notice, systemImage: "info.circle")
                .castFont(15)
                .foregroundStyle(colors.info)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .castSurface(colors)
        }
        if deck.stop == nil && deck.offersShortcuts {
            connectionEntries(home, cars: cars, deck: deck)
        }
    }

    private func searchSection(_ home: CastHome, cars: BluetoothCarHome) -> some View {
        let copy = model.copy
        let advice = model.presentation.bluetoothNotHeardAdvice(
            model.bluetoothCarConnection, home: home, snapshot: model.snapshot)
        let hint = model.presentation.searchHint(
            bluetooth: model.bluetoothAvailability, snapshot: model.snapshot, inFront: cars.card)
        return Group {
            VStack(spacing: 14) {
                CastHalo(symbol: "car", side: arrangesWide ? 102 : 166, solid: true)
                if cars.bluetoothPermission == .onTheSearchingLine {
                    BluetoothSettingsLine(text: cars.searchingLine ?? copy.cardSearching)
                } else {
                    Text(cars.searchingLine ?? copy.cardSearching)
                        .castFont(22, weight: .bold).multilineTextAlignment(.center)
                }
                if let message = advice ?? (searchedAWhile ? hint : nil) {
                    Text(message).font(.subheadline).multilineTextAlignment(.center)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, minHeight: arrangesWide ? 194 : 302)
            .castSurface(colors)
            .task {
                searchedAWhile = false
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                searchedAWhile = !Task.isCancelled
            }
        }
    }

    @ViewBuilder private func connectionEntries(_ home: CastHome, cars: BluetoothCarHome, deck: HomeDeck)
        -> some View
    {
        let copy = model.copy
        let add = deck.others.isEmpty ? deck.addCar : nil
        let help = deck.featured != nil || !deck.others.isEmpty
        if add != nil || cars.scan != nil || home.offersManualConnection || !deck.alternatives.isEmpty {
            VStack(spacing: 0) {
                if !help { sectionTitle(copy.otherWays) }
                VStack(spacing: 0) {
                    ForEach(deck.alternatives) { card in
                        HomeCarCard(model: model, card: card)
                    }
                    if let add {
                        entry(add.title, symbol: "plus") { model.showsAddCar = true }
                    }
                    if let scan = cars.scan {
                        if add != nil { Divider().padding(.leading, typeSize.isAccessibilitySize ? 0 : 44) }
                        if let title = scan.button, let tap = scan.tap {
                            switch tap {
                            case .scan: entry(title, symbol: "magnifyingglass") { model.scanForCars() }
                            case .stop:
                                HomeScanProgressRow(scan: scan, copy: copy, stopTitle: title) {
                                    model.stopScanningForCars()
                                }
                            }
                        }
                    }
                    if home.offersManualConnection {
                        if add != nil || cars.scan != nil {
                            Divider().padding(.leading, typeSize.isAccessibilitySize ? 0 : 44)
                        }
                        entry(copy.manualEntry, symbol: "keyboard") { showsManualEntry = true }
                    }
                }
                .padding(.horizontal, 17)
                .castSurface(colors)
                Group {
                    if let footer = cars.scan?.footer { Text(footer) }
                }
                .castFont(14)
                .padding(.top, 7)
            }
        }
        if help {
            Button {
                showsHelp = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "questionmark.circle").font(.title3).accessibilityHidden(true)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    AdaptiveValueLine {
                        Text(copy.cannotFindCar).castFont(16, weight: .medium).foregroundStyle(colors.ink)
                    } value: {
                        Text(copy.connectionHelp).castFont(15)
                    }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(colors.info)
                .padding(.horizontal, 19)
                .padding(.vertical, 10)
                .frame(minHeight: 57)
                .castSurface(colors, radius: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copy.cannotFindCar + copy.spokenPause + copy.connectionHelp)
            .padding(.top, deck.others.isEmpty ? 0 : 6)
        }
    }

    private func entry(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize { HomeEntryIcon(symbol: symbol) }
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func performCertificateAction(_ action: CertificateSection.Action) {
        switch action {
        case .chooseFiles: model.chooseCertificateFiles()
        case .readAgain: model.rereadCertificate()
        // 首页那一组不给移除：移除只在设置里，先问一句
        case .remove: break
        }
    }

    private func issueLabel(title: String, message: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.largeTitle)
                .frame(width: 70, height: 70).foregroundStyle(tint)
                .background(tint.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            Text(title).font(.title3.bold())
            Text(message).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}

private struct HomeEntryIcon: View {
    let symbol: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = CastPalette(scheme: scheme)
        Image(systemName: symbol)
            .foregroundStyle(colors.highlight)
            .frame(width: 32, height: 32)
            .background(colors.action.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }
}

/// 进度和「停止扫描」同属一个入口，但只有按钮可点。放不下两者时让按钮换行。
struct HomeScanProgressRow: View {
    let scan: ReceiverScanGroup
    let copy: CastCopy
    let stopTitle: String
    let stop: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let button = Button(stopTitle, action: stop)
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 12) {
                    reading
                    button.buttonStyle(CastButtonStyle(kind: .cancel)).fixedSize()
                }
            }
            VStack(spacing: 10) {
                reading
                button.buttonStyle(CastButtonStyle(kind: .secondary))
            }
        }
        .padding(.vertical, 12)
    }

    private var reading: some View {
        let colors = CastPalette(scheme: scheme)
        return HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize { HomeEntryIcon(symbol: "magnifyingglass") }
            VStack(alignment: .leading, spacing: 5) {
                Text(copy.scanningForCars).castFont(16, weight: .medium).foregroundStyle(colors.ink)
                if let meter = scan.meter {
                    let layout =
                        typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                        : AnyLayout(HStackLayout(spacing: 8))
                    layout {
                        ProgressView(value: meter.fraction)
                            .progressViewStyle(.linear).tint(colors.highlight)
                            .frame(minWidth: 48, idealWidth: 48, maxWidth: .infinity)
                        // 预留总位数，从 99 到 100 时进度条不会反而变短。
                        ZStack(alignment: .trailing) {
                            Text(verbatim: "\(meter.total) / \(meter.total)").hidden()
                            Text(meter.count)
                        }
                        .castFont(13.5).monospacedDigit().foregroundStyle(colors.info)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scan.progress ?? copy.scanningForCars)
    }
}

/// 手机上默认不解码。画面只负责显示，预览开关与全屏操作都放在框外，避免点击画面改变播放状态。
/// 全屏时借用同一个显示层；暂停封面与本轮真的收到的新画面分别记录。
@MainActor
struct CastPreviewView: View {
    @ObservedObject var model: CastViewModel
    let preview: CastPreview
    /// 暂停时可以保留封面。有没有可操作的新画面由模型与全屏页共用。
    @State private var hasPicture = false
    @State private var playing: Bool
    /// 这一块自己的号：报给模型时带着，模型认得出是哪一块说的（见 `CastViewModel.cardPreviewChanged`）。
    @State private var block = UUID()

    private let heightLimit: CGFloat?
    @State private var frozenShape: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    init(model: CastViewModel, preview: CastPreview, heightLimit: CGFloat? = nil) {
        self.model = model
        self.preview = preview
        self.heightLimit = heightLimit
        _playing = State(initialValue: model.previewOverride == true)
    }

    var body: some View {
        let copy = model.copy
        let connected = model.canOperatePreview
        let livePicture = model.livePicture(from: block)
        let away = model.snapshot.session?.presence == .away
        let restoring = !connected && !away
        let status =
            !connected
            ? (away ? copy.carAwayDetail : copy.previewRestoring)
            : !playing
                ? (hasPicture ? copy.phonePreviewPaused : copy.phonePreviewOff)
                : !livePicture.wrappedValue ? copy.previewWaiting : nil
        VStack(spacing: heightLimit == nil ? 18 : 10) {
            let colors = CastPalette(scheme: colorScheme)
            let dark = playing && connected && livePicture.wrappedValue
            ZStack {
                restoring ? colors.recoveryCover : dark ? Color.black : colors.soft
                LivePreviewView(
                    model: model, hasPicture: $hasPicture, hasLivePicture: livePicture,
                    isPlaying: $playing
                )
                .opacity(dark ? 1 : 0)
                if restoring {
                    ViewThatFits {
                        VStack(spacing: 7) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(CastPalette(scheme: .dark).highlight)
                            Text(copy.previewRestoringTitle).castFont(17, weight: .semibold)
                            Text(copy.previewTouchPaused).castFont(14.5).opacity(0.82)
                        }
                        .fixedSize()
                        Text(copy.previewRestoring).font(.footnote).multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 8)
                    .foregroundStyle(.white)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                } else if let status {
                    ViewThatFits {
                        HStack(spacing: 17) {
                            Image(
                                systemName: playing
                                    ? "arrow.clockwise" : hasPicture ? "pause" : "airplayvideo"
                            )
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(colors.highlight)
                            .frame(width: 54, height: 54)
                            .background(colors.card, in: Circle())
                            VStack(alignment: .leading, spacing: 5) {
                                Text(status).castFont(17, weight: .semibold)
                                if !playing && connected {
                                    Text(copy.previewDoesNotInterrupt).castFont(14).foregroundStyle(
                                        colors.info)
                                }
                            }
                            .frame(width: 204, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .fixedSize()
                        Text(status).font(.footnote.weight(.medium))
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 8)
                    .foregroundStyle(colors.ink)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
            }
            .modifier(
                PreviewBox(
                    shape: frozenShape ?? CGFloat(preview.width) / CGFloat(preview.height),
                    fixedHeight: typeSize.isAccessibilitySize ? 96 : nil, heightLimit: heightLimit)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status ?? copy.previewLabel)
            .accessibilityAddTraits(.isImage)
            .onAppear { freeze(knownShape) }
            .onChange(of: knownShape) { shape in freeze(shape) }
            controls(showingPicture: livePicture.wrappedValue || restoring)
                .disabled(restoring)
        }
        // 整屏操作那一页显示的是这里的显示层：这一块此刻的样子报给模型，这一块停了、没了，那一页跟着收起
        .onAppear {
            model.attachCardPreview(preview, playing: playing, from: block)
        }
        .onChange(of: CardState(preview: preview, playing: playing)) { state in
            model.cardPreviewChanged(
                state.preview, playing: state.playing, hasPicture: livePicture.wrappedValue, from: block)
        }
        .onDisappear { model.cardPreviewChanged(nil, playing: false, hasPicture: false, from: block) }
    }

    private func controls(showingPicture: Bool) -> some View {
        let copy = model.copy
        let toggle =
            playing
            ? (showingPicture ? copy.pausePreview : copy.cancelPreview)
            : (hasPicture ? copy.resumePreview : copy.startPreview)
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button {
                guard !model.ignoresPreviewTap() else { return }
                playing.toggle()
            } label: {
                Label(toggle, systemImage: playing ? (showingPicture ? "pause" : "xmark") : "play")
            }
            .buttonStyle(
                CastButtonStyle(kind: .secondary, height: heightLimit == nil ? CastLayout.controlHeight : 48)
            )
            .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 147)
            .accessibilityHint(copy.previewDoesNotInterrupt)
            .disabled(!playing && !model.canOperatePreview)
            FullScreenButton(
                model: model, preview: preview, height: heightLimit == nil ? CastLayout.controlHeight : 48
            ) {
                if !playing { playing = true }
            }
        }
    }

    /// 画面的宽高比；还是猜的时候为 nil。
    private var knownShape: CGFloat? {
        preview.isGuess ? nil : CGFloat(preview.width) / CGFloat(preview.height)
    }

    private func freeze(_ shape: CGFloat?) {
        guard frozenShape == nil, let shape else { return }
        frozenShape = shape
    }

    private struct CardState: Equatable {
        let preview: CastPreview
        let playing: Bool
    }
}

/// 开启首页小图时复用卡片的显示层；关闭时，进入全屏后才挂载显示层。
@MainActor
struct FullScreenButton: View {
    @ObservedObject var model: CastViewModel
    let preview: CastPreview
    var height: CGFloat = 54
    var startPreview: () -> Void = {}

    var body: some View {
        Button {
            guard !model.ignoresPreviewTap(), model.openPreviewOperation(on: preview) else { return }
            startPreview()
        } label: {
            Label(model.copy.controlFullScreen, systemImage: "viewfinder")
        }
        .buttonStyle(CastButtonStyle(kind: model.canOperatePreview ? .primary : .secondary, height: height))
        .accessibilityLabel(model.copy.previewOperateLabel)
        .disabled(!model.canOperatePreview)
    }
}

/// 横放、正在投时右边那一栏：预览单独占一栏，照画面的比例
/// 尽量放大。左边的列表里这时不放预览。
///
/// 两栏共用外边距、离顶距离和圆角。右栏单独滚动，辅助字号下仍能打开诊断。
@MainActor
private struct CastPreviewColumn: View {
    @ObservedObject var model: CastViewModel
    let preview: CastPreview
    @Environment(\.colorScheme) private var scheme

    // 给底下两个操作、行内边距和顶部留白足够的位置。字号大时整栏仍可滚动。
    private static let chrome: CGFloat = 146
    private static let leastHeight: CGFloat = 84

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 4) {
                    CastPreviewView(
                        model: model, preview: preview,
                        heightLimit: max(Self.leastHeight, proxy.size.height - Self.chrome)
                    )
                    .id(preview.castNumber)
                    if let peer = model.snapshot.session?.peer {
                        HomeDiagnosticsLink(model: model, peer: peer)
                    }
                }
                .padding(12)
                .castSurface(CastPalette(scheme: scheme))
                .padding(.horizontal, CastLayout.gutter)
                .padding(.vertical, 6)
            }
            .startsRightBelowTheBar(true)
            .bouncesOnlyWhenTaller()
        }
    }
}

/// 预览那一块的框：平常照画面的比例整幅放下；`fixedHeight` 给了就通栏、定高（卡里辅助字号下压矮的那一种），画面由
/// 显示层自己照比例放在框里。`heightLimit` 给了（右边那一栏）：照比例放、可是不比它高——列表的一行只定了宽，
/// 竖的画面照宽度算会很高，所以封的是宽（宽 ≤ 高的上限 × 比例）。
private struct PreviewBox: ViewModifier {
    let shape: CGFloat
    let fixedHeight: CGFloat?
    var heightLimit: CGFloat?

    func body(content: Content) -> some View {
        if let fixedHeight {
            content.frame(maxWidth: .infinity).frame(height: fixedHeight)
        } else if let heightLimit {
            content.aspectRatio(shape, contentMode: .fit).frame(maxWidth: heightLimit * shape)
        } else {
            content.aspectRatio(shape, contentMode: .fit)
        }
    }
}

/// 只在前台、卡片可见且传输中时取实时读数。断线先清旧数，等待新的一份，不用零代替未知。
@MainActor
struct LiveStatsGrid: View {
    @ObservedObject var model: CastViewModel
    var detailed = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var readout = HomeReadout()

    var body: some View {
        let number = scenePhase == .active ? model.snapshot.session?.castNumber : nil
        let live = number != nil && readout.stats?.castNumber == number
        Group {
            if detailed {
                LiveReadings(lines: model.presentation.liveStatsLines(live ? readout.stats : nil))
            } else {
                HomeMetrics(
                    readout: model.presentation.homeReadout(live ? readout : HomeReadout()), copy: model.copy)
            }
        }
        .task(id: number) {
            readout = HomeReadout()
            guard let number else { return }
            for await next in model.liveStats() {
                guard !Task.isCancelled else { return }
                guard next.castNumber == number else { continue }
                readout.receive(next)
            }
        }
    }
}

/// 数字和单位尽量不拆开。窄栏、英文长读数可以折行，辅助字号下标题单占一行。
struct LiveReadings: View {
    let lines: LiveStatsLines
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(lines.lines, id: \.title) { line in
                let stacked = typeSize.isAccessibilitySize
                let layout =
                    stacked
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
                layout {
                    Text(line.title).foregroundStyle(.secondary).fixedSize(
                        horizontal: !stacked, vertical: true)
                    LiveStatsValue(line: line)
                        .multilineTextAlignment(stacked ? .leading : .trailing)
                        .frame(maxWidth: .infinity, alignment: stacked ? .leading : .trailing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line.spoken)
            }
        }
        .font(.footnote.monospacedDigit())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(lines.label)
    }
}

/// 实时三行里一行的值。
struct LiveStatsValue: View {
    let line: LiveStatsLines.Line
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            // 辅助字号下一行只放得下几个字：直接放开到几行。
            wrapped
        } else {
            // 平常字号：一行放得下就一行（行高不变）；放不下就在两段之间折行，要几行给几行。
            // 原来是只给一行、缩到七成、还放不下从尾巴截——传输那一行的丢帧、积压正排在尾巴上；横放、正在投、
            // 有预览时列表挤在预览左边，这一格很窄。
            ViewThatFits(in: .horizontal) {
                Text(Self.toned(line, wraps: false)).lineLimit(1)
                wrapped
            }
        }
    }

    /// 放开到几行的那一种：断行只落在两段之间（「积压 50 毫秒」不拆成两半），要几行给几行，不缩字、不截。
    /// 一段自己就比这一格宽的时候（最大的几档字号、很窄的一栏），排字的在段里断，照样不截。
    private var wrapped: some View {
        Text(Self.toned(line, wraps: true))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 一行的值，各段照展示层给的层次上色：好的绿（「有声」），要留意的橙（丢帧大于 0），
    /// 这两种略加粗；平常的段和分隔符不动。拼出来的字和 `line.value` 一样。
    /// - Parameter wraps: 值放开到几行：每一段写成不许在段里断行的样子（`LiveStatsLines.unbroken`），看上去的字不变。
    static func toned(_ line: LiveStatsLines.Line, wraps: Bool) -> AttributedString {
        var whole = AttributedString()
        for (index, part) in line.parts.enumerated() {
            if index > 0 {
                whole += AttributedString(
                    wraps ? LiveStatsLines.wrappingPartSeparator : LiveStatsLines.partSeparator)
            }
            var piece = AttributedString(wraps ? LiveStatsLines.unbroken(part.text) : part.text)
            switch part.tone {
            case .plain:
                break
            case .good:
                piece.foregroundColor = .green
                piece.font = .footnote.monospacedDigit().weight(.semibold)
            case .warning:
                piece.foregroundColor = .orange
                piece.font = .footnote.monospacedDigit().weight(.semibold)
            }
            whole += piece
        }
        return whole
    }
}

/// 一次投屏此刻的样子，画在名字左边：没在投是车机的图示，连接中转圈，在投打勾，车机在别的界面暂停，失败叹号。
struct CastStateMark: View {
    let state: CastHomeRow.State
    /// 没在投时按接收端的种类画图示；不知道时画车。
    var sink: SinkID?
    /// 这一格的边长，跟着字号放大：里面的图示（`SymbolTile`）是跟着字号放大的，格子写死 30 点的话，辅助字号下图示
    /// 撑出格子，左边顶到卡片边、右边贴着字（模拟器截图上看到的）。
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 30
    /// 首页那张车机表里：这一趟搜到了画绿点，没搜到图示是灰的。不在那张表里为 nil，照原来的画。
    var found: Bool?

    init(state: CastHomeRow.State, sink: SinkID? = nil, found: Bool? = nil) {
        self.state = state
        self.sink = sink
        self.found = found
    }

    var body: some View {
        let style = sink.map { ReceiverStyle.of($0) }
        Group {
            switch state {
            case .idle:
                SymbolTile(
                    symbol: style?.symbol ?? "car.fill",
                    tint: found == false ? Color.gray : style?.tint.color ?? .blue
                )
                .overlay(alignment: .bottomTrailing) {
                    if found == true {
                        Circle().fill(Color.green)
                            .frame(width: side * 0.34, height: side * 0.34)
                            .overlay(Circle().stroke(Color.groupedCell, lineWidth: 2))
                            .offset(x: side * 0.1, y: side * 0.1)
                    }
                }
            case .busy:
                ProgressView()
            case .recovering:
                ProgressView().tint(.orange)
            case .live:
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
            case .away:
                Image(systemName: "pause.circle.fill").font(.title2).foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill").font(.title2).foregroundStyle(.red)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }

    /// 名字下面那一句的颜色：失败红，在重连橙，别的次要色。
    static func tint(_ state: CastHomeRow.State) -> Color {
        switch state {
        case .failed: return .red
        case .recovering: return .orange
        case .idle, .busy, .live, .away: return .secondary
        }
    }
}

/// 车机浏览器要打开的地址：每个网络一行，可以复制。
@MainActor
struct BrowserAddressSection: View {
    @ObservedObject var model: CastViewModel
    var onHome = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let copy = model.copy
        let addresses =
            model.browserReceiverPort.map {
                model.presentation.browserAddresses(model.snapshot.localAddresses, port: $0)
            } ?? []
        Group {
            if onHome {
                // 首页是 LazyVStack，不是 Form：不要让 Section 的标题、内容、页脚各自变成一张卡。
                let colors = CastPalette(scheme: scheme)
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(copy.openInBrowser).castFont(17.5, weight: .bold).accessibilityAddTraits(
                            .isHeader)
                        rows(addresses)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(colors.ink)
                    .padding(CastLayout.gutter)
                    .castSurface(colors)
                    if !addresses.isEmpty {
                        Text(copy.browserFooter).castFont(14).foregroundStyle(colors.info)
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12)
                    }
                }
            } else {
                Section {
                    rows(addresses)
                } header: {
                    Text(copy.openInBrowser)
                } footer: {
                    if !addresses.isEmpty { Text(copy.browserFooter) }
                }
            }
        }
        .onAppear { model.showsBrowserAddresses = true }
        .onDisappear { model.showsBrowserAddresses = false }
    }

    @ViewBuilder private func rows(_ addresses: [BrowserAddress]) -> some View {
        let copy = model.copy
        if addresses.isEmpty {
            Label(copy.noAddress, systemImage: "wifi.slash")
        } else {
            ForEach(addresses) { address in
                if onHome && address.id != addresses.first?.id { Divider() }
                let url = Text(verbatim: address.url)
                    .font(.callout.monospaced()).textSelection(.enabled)
                let network = Text(copy.viaInterface(address.interfaceName))
                    .font(.subheadline).foregroundStyle(.secondary)
                let button = CopyButton(text: address.url, copied: copy.copied) { Text(copy.copy) }
                    .buttonStyle(.pill)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            url.fixedSize()
                            network
                        }
                        Spacer(minLength: 0)
                        button.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        url.fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            network
                            Spacer(minLength: 0)
                            button
                        }
                    }
                }
            }
        }
    }
}
#endif

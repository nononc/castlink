import CarPlayWallpaperCore
import Foundation
import WallpaperEditing

#if canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

#if canImport(PhotosUI)
import PhotosUI
#endif

#if canImport(UIKit)
import UIKit
#endif

/// 与宿主 v4 视觉一致的独立配色板（零主包反向依赖）。
struct WallpaperPalette {
    let scheme: ColorScheme

    var backdrop: Color { pick(0xF3F5F9, 0x0B111C) }
    var card: Color { pick(0xFFFFFF, 0x182130) }
    var ink: Color { pick(0x131B2A, 0xF1F5FA) }
    var info: Color { pick(0x59687E, 0xB0BCD0) }
    var faint: Color { pick(0x6C7C92, 0x94A2B9) }
    var muted: Color { pick(0xEEF2F7, 0x253246) }
    var soft: Color { pick(0xEAF2FF, 0x1A3558) }
    var hairline: Color { pick(0xE5EAF1, 0x2C384A) }
    var action: Color { pick(0x1066ED, 0x186CEC) }
    var highlight: Color { pick(0x1062E6, 0x83B6FF) }
    var dot: Color { pick(0x0BAD70, 0x3FDA9C) }
    var warning: Color { pick(0xC26B00, 0xFBBF24) }
    var warningBackground: Color { pick(0xFFF5E6, 0x2D2212) }
    var stop: Color { pick(0xCC313C, 0xFF8991) }

    private func pick(_ day: Int, _ night: Int) -> Color {
        let rgb = scheme == .dark ? night : day
        return Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}

/// 保留 24 点的锁图案，和右上角的取消按钮各占 44 点，不覆盖缩略图中央的编辑入口。
struct WallpaperTileGlyph: View {
    enum Kind { case discard, lock(Bool) }
    let kind: Kind

    var body: some View {
        Group {
            switch kind {
            case .discard:
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white, Color.black.opacity(0.58))
            case .lock(let locked):
                Image(systemName: locked ? "lock.fill" : "lock.open")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(
                        Color.black.opacity(locked ? 0.62 : 0.4), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
}

/// 挂载于「设置 → 修改壁纸」的车载系统壁纸更换工作台（自动调度 `worse_query` 与 `hotd0g` 双通道）。
@MainActor
public struct CarPlayWallpaperView: View {
    @StateObject private var model: CarPlayWallpaperController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showsManagement = false
    @State private var showsStudio = false
    @State private var wallpaperTool: WallpaperDestination?
    @State private var previewOverride: CanvasSize?
    #if DEBUG && targetEnvironment(simulator) && canImport(ImageIO)
    @Environment(\.wallpaperDemoScene) private var demo
    #endif

    // Host snapshots change without recreating the long-lived controller or closing an editor.
    private let recentDisplay: (width: Int, height: Int)?
    private let onStudioEvent: @Sendable (WallpaperEvent) -> Void

    public init(
        registry: WallpaperProviderRegistry? = nil,
        storageDirectory: URL? = nil,
        studioDirectory: URL? = nil,
        hooks: WallpaperHostHooks = .standalone,
        suggestedSize: (width: Int, height: Int)? = nil,
        language: WallpaperLanguage = .preferred,
        isDemoMode: Bool = false,
        defaults: UserDefaults? = nil,
        onEvent: @escaping @Sendable (WallpaperEvent) -> Void = { _ in }
    ) {
        self.onStudioEvent = onEvent
        self.recentDisplay = suggestedSize
        _model = StateObject(
            wrappedValue: CarPlayWallpaperController(
                registry: registry,
                storageDirectory: storageDirectory,
                studioDirectory: studioDirectory,
                hooks: hooks,
                language: language,
                suggestedSize: suggestedSize,
                isDemoMode: isDemoMode,
                defaults: defaults
            ))
    }

    public init(controller: CarPlayWallpaperController) {
        self.onStudioEvent = { _ in }
        self.recentDisplay = controller.suggestedSize
        _model = StateObject(wrappedValue: controller)
    }

    #if canImport(ImageIO)
    private var previewPairs: [WallpaperGallery.Pair] {
        let copy = StudioCopy(language: model.language)
        return model.slotGroups.map { group in
            WallpaperGallery.Pair(
                id: group.id, name: "\(copy.group(group.index)) · \(group.shortTitle)",
                day: galleryPicture(group.light), night: galleryPicture(group.dark))
        }
    }

    private func galleryPicture(_ entry: WallpaperCacheEntry?) -> WallpaperGallery.Picture? {
        guard let entry else { return nil }
        let name = entry.descriptor.fileName
        let size = entry.pixelSize.flatMap { CanvasSize.slotCanvas(width: $0.width, height: $0.height) }
        let staged = model.stagedFileNames.contains(name) ? model.stagedThumbnails[name] : nil
        return WallpaperGallery.Picture(photo: staged ?? model.cacheThumbnails[name], size: size)
    }
    #endif

    public var body: some View {
        #if canImport(ImageIO)
        let copy = StudioCopy(language: model.language)
        let colors = StudioPalette(scheme: colorScheme)
        ScrollView {
            WallpaperGallery(
                pairs: previewPairs, recent: recentDisplay, copy: copy, manual: $previewOverride,
                tool: $wallpaperTool, pending: model.stagedFileNames.count, busy: model.isProbing,
                openManager: { showsManagement = true }, openStudio: { showsStudio = true }
            )
            .frame(maxWidth: 600)
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .background(colors.background.ignoresSafeArea())
        .navigationTitle(copy.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(colors.background, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .toolbar {
            ToolbarItem(placement: .automatic) {
                WallpaperHelpButton(copy: copy) { wallpaperTool = .help }
            }
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button {
                        wallpaperTool = .practice(.tour)
                    } label: {
                        Label(copy.trySample, systemImage: "mountain.2")
                    }
                    .accessibilityIdentifier("wallpaper.practice")
                    Button {
                        wallpaperTool = .guide
                    } label: {
                        Label(copy.guideTitle, systemImage: "book")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuOrder(.fixed)
                .accessibilityLabel(copy.more)
                .accessibilityIdentifier("wallpaper.more")
            }
        }
        .navigationDestination(isPresented: $showsManagement) { management }
        .sheet(isPresented: $showsStudio) {
            WallpaperStudioSheet(
                suggestedSize: recentDisplay, previewOverride: previewOverride,
                language: model.language, directory: model.studioDirectory, onEvent: onStudioEvent
            )
            .dynamicTypeSize(typeSize)
            #if DEBUG && targetEnvironment(simulator)
            .environment(\.wallpaperDemoScene, demo)
            #endif
        }
        #if DEBUG && targetEnvironment(simulator)
        // The sample can already be loaded by the time the preceding sheet finishes dismissing.
        .task(id: model.currentEntries.isEmpty) {
            if model.isDemoMode && !model.currentEntries.isEmpty { demo?.appeared(.gallery) }
        }
        #endif
        .task {
            #if DEBUG && targetEnvironment(simulator)
            if model.isDemoMode, let demo {
                // Popping back from management must not reopen it or reseed the gallery.
                guard model.probeStatus == nil, let album = await WallpaperDemoAlbum(page: demo.page),
                    !Task.isCancelled
                else { return }
                model.displayDemoAlbum(album)
                guard demo.target != .gallery else { return }
                // Don't start a second push while Settings is still pushing the gallery.
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                showsManagement = demo.target == .management
                showsStudio = demo.target == .studio
                return
            }
            #endif
            if model.probeStatus == nil && !model.isProbing { model.runProbe() }
        }
        #else
        management
        #endif
    }

    private var management: some View {
        WallpaperManagement(model: model, recentDisplay: recentDisplay, previewOverride: previewOverride)
            #if DEBUG && targetEnvironment(simulator) && canImport(ImageIO)
        .onAppear { if model.isDemoMode { demo?.appeared(.management) } }
            #endif
    }
}

/// 保持同一个控制器，返回预览时选择、构图比例和未应用的修改都不丢失。
@MainActor
struct WallpaperManagement: View {
    @ObservedObject var model: CarPlayWallpaperController
    let recentDisplay: (width: Int, height: Int)?
    let previewOverride: CanvasSize?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmsRestore = false
    @State private var showsTroubleshoot = false
    @State private var showsCarrierPicker = false
    @State private var showsHelp = false

    var body: some View {
        let palette = WallpaperPalette(scheme: colorScheme)
        let groups = model.slotGroups
        let sections = WallpaperSections(
            variants: groups.map { ($0.light != nil, $0.dark != nil) }, pending: model.stagedFileNames.count)
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    if model.isHostBusy {
                        hostBusyBanner(palette)
                    }
                    if let error = model.errorBannerMessage {
                        feedbackBanner(error, isError: true, palette: palette)
                    } else if let status = model.statusBannerMessage {
                        feedbackBanner(status, isError: false, palette: palette)
                    }
                    probeStatusCard(palette)
                    if model.needsHotd0gCarrierSetup {
                        carrierSetupCard(palette)
                    }
                    if !model.currentEntries.isEmpty {
                        if sections.showsFilter { filterBar }
                        slotList(groups, sections: sections, palette: palette)
                    } else {
                        emptyOrUnavailableCard(palette)
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .background(palette.backdrop)

            if sections.showsApplyBar {
                bottomActionDock(palette)
            }
        }
        .background(palette.backdrop.ignoresSafeArea())
        .navigationTitle(StudioCopy(language: model.language).manage)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(palette.backdrop, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    if sections.showsBatch {
                        batchActions
                        Divider()
                    }
                    if model.originalBackupCount > 0, !model.currentEntries.isEmpty {
                        Button {
                            confirmsRestore = true
                        } label: {
                            Label(model.tr("恢复原图", "Restore"), systemImage: "arrow.uturn.backward")
                        }
                        .disabled(model.isHostBusy || model.isWorking || model.isProbing)
                    }
                    Button {
                        showsHelp = true
                    } label: {
                        Label(
                            model.tr("帮助 / 常见问题", "Help & FAQ"),
                            systemImage: "questionmark.circle"
                        )
                    }
                    Button {
                        showsTroubleshoot = true
                    } label: {
                        Label(
                            model.tr("通道与排障", "Access Route & Diagnostics"),
                            systemImage: "slider.horizontal.3"
                        )
                    }
                    if !model.stagedFileNames.isEmpty {
                        Button(role: .destructive) {
                            model.clearAllStagedEdits()
                        } label: {
                            Label(
                                model.tr("清空全部待应用暂存", "Discard Staged Changes"),
                                systemImage: "trash"
                            )
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuOrder(.fixed)
                .accessibilityLabel(model.tr("更多选项", "More options"))
                .accessibilityIdentifier("wallpaper.management.more")
            }
        }
        .task {
            if model.probeStatus == nil && !model.isProbing {
                model.runProbe()
            }
        }
        .sheet(item: $model.activeCropRequest) { request in
            WallpaperSlotCropSheet(
                model: model, request: request,
                display: WallpaperPreview(recent: recentDisplay, manual: previewOverride))
        }
        .sheet(isPresented: $model.showsApplySheet) {
            if let report = model.lastTransactionReport {
                WallpaperApplySheet(model: model, report: report)
            }
        }
        .sheet(isPresented: $showsHelp) {
            WallpaperHelpSheet(model: model)
                .dynamicTypeSize(typeSize)
        }
        .sheet(isPresented: $showsTroubleshoot) {
            NavigationStack {
                WallpaperTroubleshootView(
                    model: model,
                    onPickCarrierFolder: {
                        showsTroubleshoot = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showsCarrierPicker = true
                        }
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(model.tr("完成", "Done")) { showsTroubleshoot = false }
                    }
                }
            }
        }
        .modifier(
            Hotd0gFolderPickerModifier(isPresented: $showsCarrierPicker) { pickedURL in
                model.saveHotd0gCarrierFolder(pickedURL)
            }
        )
        .confirmationDialog(
            model.tr("恢复系统原装壁纸", "Restore Original Wallpapers"),
            isPresented: $confirmsRestore,
            titleVisibility: .visible
        ) {
            Button(
                model.tr(
                    "恢复原图（\(model.originalBackupCount) 张）",
                    "Restore Originals (\(model.originalBackupCount))"
                ),
                role: .destructive
            ) {
                model.restoreAllOriginals()
            }
            Button(model.tr("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(
                model.tr(
                    "将先保存当前状态安全快照，再写回首次备份的原装壁纸并逐个核对 SHA-256。",
                    "Saves a safety snapshot first, then restores the first-seen original files with SHA-256 readback verification."
                )
            )
        }
    }

    // MARK: - 顶部提示与状态卡

    private func hostBusyBanner(_ palette: WallpaperPalette) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(palette.warning)
                .font(.body)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.tr("当前正在投屏，已锁定写入与恢复", "Casting in progress — writes locked"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.warning)
                Text(model.hooks.hostBusyMessage)
                    .font(.caption)
                    .foregroundStyle(palette.info)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(palette.warningBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func feedbackBanner(_ text: String, isError: Bool, palette: WallpaperPalette) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? palette.stop : palette.dot)
            Text(text)
                .font(.caption)
                .foregroundStyle(isError ? palette.stop : palette.ink)
            Spacer(minLength: 0)
            if isError {
                Button {
                    model.errorBannerMessage = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(palette.faint)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.tr("关闭", "Close"))
            }
        }
        .padding(12)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isError ? palette.stop.opacity(0.45) : palette.hairline, lineWidth: 0.7)
        )
    }

    private func probeStatusCard(_ palette: WallpaperPalette) -> some View {
        let info = statusHeadline(palette)
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 8) {
            layout {
                HStack(spacing: 8) {
                    if model.isProbing || model.isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle().fill(info.dotColor).frame(width: 8, height: 8)
                    }
                    Text(info.title)
                        .font(.headline)
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if model.guidance.showsHelp {
                    Button {
                        showsHelp = true
                    } label: {
                        Text(model.tr("怎么做？", "How to"))
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(
                                palette.action, in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                            .foregroundStyle(.white)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    model.runProbe(forceContainerRefresh: true)
                } label: {
                    Text(model.isProbing ? model.tr("检测中", "Checking") : model.tr("重新检测", "Retry"))
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                        .foregroundStyle(palette.highlight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isProbing || model.isWorking)
            }
            if let message = model.workingMessage {
                Text(message).font(.subheadline).foregroundStyle(palette.info)
            } else {
                Text(info.subtitle).font(.subheadline).foregroundStyle(palette.info)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.currentEntries.isEmpty {
                    // 人话放在外面，系统版本、耗时、通道这些术语收在「详细信息」里。
                    DisclosureGroup(model.tr("详细信息", "Details")) {
                        VStack(alignment: .leading, spacing: 6) {
                            if let detail = info.detail { Text(detail) }
                            if let route = model.activeRoute {
                                Text(model.localizedRouteName(route)).monospaced()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.subheadline).foregroundStyle(palette.info)
                    .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(palette.hairline, lineWidth: 0.5)
        )
    }

    /// `subtitle` 是给新手看的下一步，`detail` 是只在「详细信息」里展开的系统版本、耗时与加锁数。
    func statusHeadline(_ palette: WallpaperPalette) -> (
        title: String, subtitle: String, detail: String?, dotColor: Color
    ) {
        let duration = model.lastProbeDurationSeconds.map { String(format: "%.2fs", $0) } ?? "--"
        let env = model.currentEnvironmentSnapshot()
        let buildSuffix = env.osVersion.build.map { " (\($0))" } ?? ""

        switch model.probeStatus {
        case .probePass(_, _, let entries):
            return (
                model.tr("可以修改 \(entries.count) 张壁纸", "\(entries.count) Wallpapers Ready to Change"),
                model.tr(
                    "都已就绪，选张照片就能换；写入后重启手机即可看到。",
                    "All set. Pick a photo to change them; after writing, restart your iPhone to see it."
                ),
                model.tr(
                    "iOS \(env.osVersion.versionString)\(buildSuffix) · 耗时 \(duration) · 已锁 \(model.lockedCount) 张",
                    "iOS \(env.osVersion.versionString)\(buildSuffix) · \(duration) · \(model.lockedCount) locked"
                ),
                palette.dot
            )
        case .partialSet(_, _, let entries):
            return (
                model.tr(
                    "可以修改 \(entries.count) 张壁纸",
                    entries.count == 1
                        ? "1 Wallpaper You Can Change" : "\(entries.count) Wallpapers You Can Change"
                ),
                model.tr(
                    "这几张就能直接换、精准生效。想换更多，先在车载界面的壁纸设置里把其余几张也点一遍。",
                    "You can change these right now. To cover more, pick the other wallpapers once in the in-car wallpaper settings."
                ),
                nil,
                palette.dot
            )
        case .emptyCache:
            return (
                model.tr("还差一步：先在车机里生成壁纸", "One More Step: Generate in the Car"),
                model.tr(
                    "把手机连上车机，进车载界面「设置 → 壁纸」点选一张（想换哪张就点哪张），再回来即可修改。",
                    "Connect to the car, open Settings → Wallpaper on the car display and select one, then come back to change it."
                ),
                nil,
                palette.warning
            )
        case .unavailable(let reason):
            return (
                model.tr("访问通道待配置", "Access Route Needs Setup"),
                model.localizedUnavailableSummary(reason),
                nil,
                palette.warning
            )
        case .accessFailed(_, let detail):
            return (
                model.tr("跨容器探测未通过", "Container Probe Failed"),
                detail,
                nil,
                palette.stop
            )
        case .none:
            return (
                model.tr("正在自动检测系统与通道…", "Detecting iOS & access route…"),
                model.tr(
                    "按系统版本自动选择 worse_query 或 hotd0g",
                    "Automatically selecting worse_query or hotd0g"
                ),
                nil,
                palette.faint
            )
        }
    }

    private func carrierSetupCard(_ palette: WallpaperPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .foregroundStyle(palette.highlight)
                Text(model.tr("一键配置 hotd0g 本地文件夹载体", "Set Up hotd0g Local Folder Carrier"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.ink)
            }
            Text(
                model.tr(
                    "当前系统（iOS 18 / 27 且未开启 iCloud 云盘、未签名 App Group）下，hotd0g 需要一次系统文件夹书签作为载体。点击下方按钮选择「我的 iPhone」下任意文件夹即可，不会读取或修改该文件夹内容。",
                    "On iOS 18 / 27 without iCloud Drive or an App Group, hotd0g needs one folder bookmark under On My iPhone. The selected folder is never read or modified."
                )
            )
            .font(.caption)
            .foregroundStyle(palette.info)

            Button {
                showsCarrierPicker = true
            } label: {
                Label(
                    model.tr("选择「我的 iPhone」下的文件夹", "Choose Folder Under On My iPhone"),
                    systemImage: "folder"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(palette.action, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(palette.highlight.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - 筛选、全槽批量换图与全锁工具栏

    private var filterBar: some View {
        Picker(model.tr("外观筛选", "Appearance"), selection: $model.appearanceFilter) {
            Text(model.tr("全部 (\(model.currentEntries.count))", "All (\(model.currentEntries.count))"))
                .tag(WallpaperAppearanceFilter.all)
            Text(model.tr("日间", "Light")).tag(WallpaperAppearanceFilter.light)
            Text(model.tr("夜间", "Dark")).tag(WallpaperAppearanceFilter.dark)
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder private var batchActions: some View {
        let allLocked = !model.currentEntries.isEmpty && model.lockedCount == model.currentEntries.count
        if let first = model.currentEntries.first {
            Button {
                model.activeCropRequest = WallpaperCropRequest(
                    primaryEntry: first, defaultScope: .allCachedEntries)
            } label: {
                Label(model.tr("批量换图", "Replace all images"), systemImage: "photo.stack")
            }
        }
        Button {
            model.setAllLocked(!allLocked)
        } label: {
            Label(
                allLocked ? model.tr("全部解锁", "Unlock all") : model.tr("全部锁定", "Lock all"),
                systemImage: allLocked ? "lock.open.fill" : "lock.fill")
        }
        .disabled(model.isHostBusy)
    }

    // MARK: - 6 槽亮/暗壁纸网格（含真实 .cpbitmap 缩略图预览）

    private func slotList(
        _ groups: [WallpaperSlotGroup], sections: WallpaperSections, palette: WallpaperPalette
    ) -> some View {
        let filter = sections.effectiveFilter(model.appearanceFilter)
        let visible = groups.filter {
            sections.includes(day: $0.light != nil, night: $0.dark != nil, filter: filter)
        }
        return LazyVStack(spacing: 16) {
            ForEach(visible) { group in
                VStack(alignment: .leading, spacing: 10) {
                    let heading =
                        typeSize >= .xxLarge
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 8))
                    heading {
                        Text(
                            model.tr(
                                "槽位 \(group.index) · \(group.shortTitle)",
                                "Slot \(group.index) · \(group.shortTitle)"
                            )
                        )
                        .font(.headline)
                        .foregroundStyle(palette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(group.resolutionText)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(palette.info)
                    }

                    let tiles =
                        typeSize >= .xxLarge
                        ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                    tiles {
                        if filter != .dark, let light = group.light {
                            wallpaperTile(light, palette: palette)
                        }
                        if filter != .light, let dark = group.dark {
                            wallpaperTile(dark, palette: palette)
                        }
                    }
                }
                .padding(12)
                .background(palette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(palette.hairline, lineWidth: 0.5)
                )
            }
        }
    }

    private func wallpaperTile(_ entry: WallpaperCacheEntry, palette: WallpaperPalette) -> some View {
        let fileName = entry.descriptor.fileName
        let isStaged = model.stagedFileNames.contains(fileName)
        let isDark = entry.descriptor.appearance == .dark
        #if canImport(CoreGraphics)
        let previewCG =
            isStaged
            ? (model.stagedThumbnails[fileName] ?? model.cacheThumbnails[fileName])
            : model.cacheThumbnails[fileName]
        #endif

        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack {
                    #if canImport(CoreGraphics)
                    if let previewCG {
                        Image(decorative: previewCG, scale: 1, orientation: .up)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else {
                        tileFallbackGradient(isDark: isDark)
                    }
                    #else
                    tileFallbackGradient(isDark: isDark)
                    #endif

                    // 迷你车载主屏侧栏指示条
                    HStack {
                        VStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).frame(width: 7, height: 7)
                            RoundedRectangle(cornerRadius: 2).frame(width: 7, height: 7)
                            Spacer()
                            RoundedRectangle(cornerRadius: 2).frame(width: 7, height: 7)
                        }
                        .foregroundStyle(isDark ? Color.white.opacity(0.85) : Color.black.opacity(0.5))
                        .padding(.vertical, 6)
                        .frame(width: 15)
                        .background(
                            (isDark ? Color.black.opacity(0.45) : Color.white.opacity(0.6)),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .padding(6)
                        Spacer()
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .onTapGesture {
                    model.activeCropRequest = WallpaperCropRequest(primaryEntry: entry)
                }
                .overlay {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            if isStaged {
                                Text(model.tr("待应用", "Staged"))
                                    .font(.caption2.weight(.bold))
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(palette.action, in: RoundedRectangle(cornerRadius: 5))
                                    .foregroundStyle(.white)
                                    .padding(.leading, 26)
                                    .allowsHitTesting(false)
                            }
                            Spacer(minLength: 0)
                            if isStaged {
                                Button {
                                    model.cancelStagedEdit(for: fileName)
                                } label: {
                                    WallpaperTileGlyph(kind: .discard)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(model.tr("取消暂存", "Discard staged"))
                            }
                        }
                        Spacer(minLength: 0)
                        HStack {
                            Spacer()
                            Button {
                                model.toggleLock(for: entry)
                            } label: {
                                WallpaperTileGlyph(kind: .lock(entry.isLocked))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                entry.isLocked
                                    ? model.tr("已锁定防回收", "Locked")
                                    : model.tr("未锁定", "Unlocked")
                            )
                        }
                    }
                }
            }
            .frame(height: 102)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isStaged ? palette.action : palette.hairline, lineWidth: isStaged ? 2 : 0.8)
                    .allowsHitTesting(false)
            )

            HStack {
                Text(
                    isDark
                        ? model.tr("夜间 · 深色", "Night · Dark")
                        : model.tr("日间 · 浅色", "Day · Light")
                )
                .font(.caption)
                .foregroundStyle(palette.info)
                Spacer()
                Button {
                    model.activeCropRequest = WallpaperCropRequest(primaryEntry: entry)
                } label: {
                    Text(isStaged ? model.tr("重编", "Edit") : model.tr("换图", "Replace"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.highlight)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func tileFallbackGradient(isDark: Bool) -> some View {
        LinearGradient(
            colors: isDark
                ? [Color(red: 0.08, green: 0.14, blue: 0.30), Color(red: 0.10, green: 0.34, blue: 0.48)]
                : [Color(red: 0.78, green: 0.87, blue: 0.99), Color(red: 0.45, green: 0.65, blue: 0.96)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    // MARK: - 空态 / 准备引导卡

    private func emptyOrUnavailableCard(_ palette: WallpaperPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                model.tr("操作步骤与通道说明", "How It Works & Access Routes"),
                systemImage: "photo.on.rectangle.angled"
            )
            .font(.headline)
            .foregroundStyle(palette.ink)

            Text(
                model.tr(
                    "1. 先连接车机，在车载界面「设置 → 壁纸」点选前两排图案壁纸（纯色项不生成图片缓存），系统会自动在手机上生成 .cpbitmap 缓存文件。",
                    "1. Connect to your car display and pick patterned wallpapers in Settings → Wallpaper so iOS generates local .cpbitmap cache files."
                )
            )
            .font(.subheadline)
            .foregroundStyle(palette.info)

            Text(
                model.tr(
                    "2. iOS 26.0–27.3 beta 1（签名带 App Group，如 SideStore / AltStore / Impactor）默认走 worse_query；iOS 16–18、无 App Group 或 iOS 27.3 beta 2+ 自动切换走 hotd0g。",
                    "2. iOS 26.0–27.3 beta 1 with an App Group uses worse_query; iOS 16–18, builds without an App Group, and iOS 27.3 beta 2+ automatically use hotd0g."
                )
            )
            .font(.subheadline)
            .foregroundStyle(palette.info)

            Text(
                model.tr(
                    "3. 点击右上角「··· → 通道与排障」可查看实时签名诊断、选择本地文件夹载体或修复缓存目录。",
                    "3. Open ••• → Access Route & Diagnostics to inspect signing status, pick a local folder carrier, or repair the access cache."
                )
            )
            .font(.subheadline)
            .foregroundStyle(palette.info)

            HStack(spacing: 10) {
                Button {
                    showsTroubleshoot = true
                } label: {
                    Label(
                        model.tr("打开通道与排障", "Open Diagnostics"),
                        systemImage: "slider.horizontal.3"
                    )
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(palette.soft, in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(palette.highlight)
                }
                .buttonStyle(.plain)

                if !model.needsHotd0gCarrierSetup {
                    Button {
                        showsCarrierPicker = true
                    } label: {
                        Label(
                            model.tr("配置 hotd0g 文件夹载体", "Set Up hotd0g Folder"),
                            systemImage: "folder.badge.plus"
                        )
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(palette.muted, in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(palette.ink)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(palette.hairline, lineWidth: 0.5)
        )
    }

    // MARK: - 底部操作栏

    private func bottomActionDock(_ palette: WallpaperPalette) -> some View {
        let stagedCount = model.stagedFileNames.count
        let canApply = stagedCount > 0 && !model.isHostBusy && !model.isWorking && !model.isProbing
        return Button {
            model.applyAllStagedChanges()
        } label: {
            Text(model.tr("应用修改（\(stagedCount)）", "Apply changes (\(stagedCount))"))
        }
        .buttonStyle(StudioButtonStyle())
        .disabled(!canApply)
        .accessibilityIdentifier("wallpaper.apply")
        .frame(maxWidth: 680)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(palette.card)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.hairline).frame(height: 0.5)
        }
    }
}

// MARK: - 交互式拖拽/缩放/暗度裁剪与批量范围选择面板

@MainActor
struct WallpaperSlotCropSheet: View {
    @ObservedObject var model: CarPlayWallpaperController
    let request: WallpaperCropRequest
    private let display: WallpaperPreview

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var scope: WallpaperReplacementScope
    @State private var framing = Framing()
    @State private var nightDimming: Double
    @State private var selectedLook: WallpaperLook
    @State private var showsOverlay = false
    @State private var previewOverride: CanvasSize?
    @State private var previewTool: WallpaperDestination?
    @State private var errorMessage: String?
    @GestureState private var dragTranslation: CGSize = .zero
    @GestureState private var pinchScale: CGFloat = 1.0

    #if canImport(PhotosUI)
    @State private var pickerItem: PhotosPickerItem?
    #endif
    #if canImport(CoreGraphics) && canImport(ImageIO)
    @StateObject private var photoSession = CropPhotoSession()
    #endif

    init(
        model: CarPlayWallpaperController, request: WallpaperCropRequest,
        display: WallpaperPreview? = nil
    ) {
        self.model = model
        self.request = request
        self.display = display ?? WallpaperPreview(recent: model.suggestedSize)
        _previewOverride = State(initialValue: display?.manual)
        _scope = State(initialValue: request.defaultScope)
        let primary: WallpaperLook = request.primaryEntry.descriptor.appearance == .dark ? .night : .day
        _selectedLook = State(initialValue: primary)
        _nightDimming = State(initialValue: primary == .night ? 0.25 : 0)
    }

    private func variant(_ entry: WallpaperCacheEntry) -> CropAppearance.Variant {
        let size = entry.pixelSize.flatMap { CanvasSize.slotCanvas(width: $0.width, height: $0.height) }
        return .init(look: entry.descriptor.appearance == .dark ? .night : .day, size: size)
    }

    private var appearance: CropAppearance {
        let entry = request.primaryEntry
        let primary = variant(entry)
        #if canImport(CoreGraphics) && canImport(ImageIO)
        let hasPhoto = photoSession.sourceImage != nil
        let importing = photoSession.isImporting
        #else
        let hasPhoto = false
        let importing = false
        #endif
        // A multi-image scope can still contain only one look of this specific wallpaper.
        var counterpart: CropAppearance.Variant?
        if hasPhoto && (scope == .sameSlotPair || scope == .allCachedEntries) {
            let key = WallpaperSlotGroup.makePairingKey(for: entry.descriptor)
            let other = model.currentEntries.first {
                $0.descriptor.appearance != entry.descriptor.appearance
                    && WallpaperSlotGroup.makePairingKey(for: $0.descriptor) == key
            }
            counterpart = other.map { variant($0) }
        }
        return CropAppearance(
            primary: primary, counterpart: counterpart, selected: selectedLook,
            hasPhoto: hasPhoto, importing: importing, nightDimming: nightDimming)
    }

    private var preview: WallpaperPreview {
        var result = display
        result.original = appearance.output
        result.manual = previewOverride
        return result
    }

    var canvasSize: CanvasSize { preview.active.size }

    #if canImport(CoreGraphics) && canImport(ImageIO)
    private var artwork: RatioArtwork<CGImage> {
        if let image = photoSession.sourceImage {
            let visible = appearance
            return .photo(image, framing: framing, shade: visible.shade, output: visible.output)
        }
        guard let image = model.cacheThumbnails[request.primaryEntry.descriptor.fileName] else {
            return .unavailable
        }
        return .photo(image, framing: Framing(), shade: 0, output: nil)
    }
    #endif

    var body: some View {
        let palette = WallpaperPalette(scheme: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if appearance.canSwitch {
                        LookPicker(
                            look: $selectedLook, copy: StudioCopy(language: model.language),
                            colors: StudioPalette(scheme: colorScheme)
                        )
                        .disabled(!appearance.canEdit)
                    }
                    cropStage
                    #if canImport(ImageIO)
                    WallpaperPreviewButton(preview: preview, copy: StudioCopy(language: model.language)) {
                        previewTool = .ratio
                    }
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    #endif
                    photoPickerRow(palette)
                    if appearance.canEdit { adjustmentControls(palette) }
                    scopeCard(palette)
                    #if canImport(CoreGraphics) && canImport(ImageIO)
                    if let sessionErr = photoSession.errorMessage {
                        Text(sessionErr)
                            .font(.caption)
                            .foregroundStyle(palette.stop)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    #endif
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(palette.stop)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .background(palette.backdrop)
            .navigationTitle(StudioCopy(language: model.language).cropTitle(appearance.look))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.tr("取消", "Cancel")) { dismiss() }
                }
                #if canImport(ImageIO)
                ToolbarItem(placement: .automatic) {
                    WallpaperHelpButton(copy: StudioCopy(language: model.language)) { previewTool = .help }
                }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.tr("暂存", "Stage")) {
                        commitReplacement()
                    }
                    .fontWeight(.semibold)
                    .disabled(model.isWorking)
                }
            }
            #if canImport(CoreGraphics) && canImport(ImageIO)
            .sheet(item: $previewTool) { tool in
                WallpaperToolsSheet(
                    tool, copy: StudioCopy(language: model.language), preview: preview,
                    manual: $previewOverride, artwork: artwork)
            }
            .onDisappear { photoSession.cancel() }
            .onChange(of: photoSession.sourceImage != nil) { _ in
                framing = Framing()
                errorMessage = nil
            }
            #endif
        }
    }

    private var cropStage: some View {
        let size = canvasSize
        let visible = appearance
        let copy = StudioCopy(language: model.language)
        return VStack(spacing: 10) {
            if visible.canEdit {
                HStack {
                    Text(framing.zoom == 1 ? copy.zoomFirst : copy.adjust)
                        .font(.body)
                        .foregroundStyle(Color.white.opacity(0.9))
                    Spacer()
                    Text(framing.zoom.formatted(.percent))
                        .font(.callout.monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.white)
                }
            } else {
                Text(copy.chooseBeforeCropping)
                    .font(.body)
                    .foregroundStyle(Color.white.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            GeometryReader { geo in
                let viewport = geo.size
                ZStack {
                    #if canImport(CoreGraphics) && canImport(ImageIO)
                    if let sourceCGImage = photoSession.sourceImage {
                        let liveFraming = liveFramingInViewport(viewport, image: sourceCGImage)
                        WallpaperCanvas(
                            photo: sourceCGImage,
                            size: size,
                            framing: liveFraming,
                            shade: visible.shade, outputSize: visible.output
                        )
                    } else if let existing = model.cacheThumbnails[request.primaryEntry.descriptor.fileName] {
                        Image(decorative: existing, scale: 1, orientation: .up)
                            .resizable()
                            .scaledToFill()
                            .frame(width: viewport.width, height: viewport.height)
                            .clipped()
                    } else {
                        LinearGradient(
                            colors: [
                                Color(red: 0.05, green: 0.12, blue: 0.28),
                                Color(red: 0.07, green: 0.42, blue: 0.56),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    if showsOverlay { ScreenGuide() }
                    #endif
                }
                .contentShape(Rectangle())
                #if canImport(CoreGraphics)
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .updating($dragTranslation) { val, state, _ in state = val.translation }
                        .simultaneously(
                            with: MagnificationGesture()
                                .updating($pinchScale) { val, state, _ in state = val }
                        )
                        .onEnded { value in
                            guard appearance.canEdit, let sourceCGImage = photoSession.sourceImage else {
                                return
                            }
                            let delta = value.first?.translation ?? .zero
                            let scale = value.second ?? 1.0
                            framing = computeFraming(
                                base: framing,
                                drag: delta,
                                scale: scale,
                                viewport: viewport,
                                image: sourceCGImage
                            )
                        }
                )
                #endif
            }
            .allowsHitTesting(visible.canEdit)
            .aspectRatio(size.aspect, contentMode: .fit)
            .frame(maxHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Color.white.opacity(0.24), lineWidth: 1)
            )
        }
        .padding(12)
        .background(
            Color(red: 0.04, green: 0.06, blue: 0.10),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func photoPickerRow(_ palette: WallpaperPalette) -> some View {
        #if canImport(CoreGraphics) && canImport(ImageIO)
        let pickLabel =
            photoSession.isImporting
            ? model.tr("正在载入照片…", "Loading Photo…")
            : (photoSession.sourceImage == nil
                ? model.tr("从相册选择照片", "Choose from Photos")
                : model.tr("更换相册照片", "Change Photo"))
        #endif
        let layout =
            typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            #if canImport(PhotosUI) && canImport(CoreGraphics) && canImport(ImageIO)
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label(pickLabel, systemImage: "photo.on.rectangle")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(palette.action, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .onChange(of: pickerItem) { item in
                guard let item else { return }
                pickerItem = nil
                framing = Framing()
                errorMessage = nil
                let emptyErrMsg = model.tr("读取相册照片为空", "Empty photo data")
                photoSession.importPhoto {
                    guard let raw = try await item.loadTransferable(type: Data.self) else {
                        throw CPBitmapError.unreadableFile(emptyErrMsg)
                    }
                    return raw
                }
            }
            #endif

            #if canImport(CoreGraphics) && canImport(ImageIO)
            Button {
                framing = Framing()
                errorMessage = nil
                photoSession.selectSample()
            } label: {
                Label(model.tr("使用山湖示例", "Sample"), systemImage: "mountain.2")
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 50)
                    .background(palette.soft, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
                    .foregroundStyle(palette.highlight)
            }
            .buttonStyle(.plain)
            #endif
        }
    }

    private func adjustmentControls(_ palette: WallpaperPalette) -> some View {
        let copy = StudioCopy(language: model.language)
        return VStack(spacing: 12) {
            StudioSlider(
                name: copy.zoom, valueText: framing.zoom.formatted(.percent),
                value: Binding(get: { framing.zoom }, set: { framing = framing.zoomed(to: $0) }),
                range: 1...5, startIcon: "minus.magnifyingglass", endIcon: "plus.magnifyingglass",
                colors: StudioPalette(scheme: colorScheme))
            if appearance.look == .night {
                Divider()
                StudioNightSlider(copy: copy, shade: $nightDimming)
            }
            Divider()
            Toggle(isOn: $showsOverlay) { Label(copy.overlay, systemImage: "square.grid.2x2") }
                .toggleStyle(.switch)
                .frame(minHeight: 44)
            Button {
                framing = Framing()
            } label: {
                Label(copy.reset, systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(palette.highlight)
        }
        .padding(14)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func scopeCard(_ palette: WallpaperPalette) -> some View {
        let matchingCount = model.entries(for: scope, primary: request.primaryEntry).count
        return VStack(alignment: .leading, spacing: 8) {
            Text(model.tr("应用范围（每张文件按自身原始尾独立编码）", "Target Scope (each file keeps its own trailer)"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.info)

            Picker(model.tr("应用范围", "Scope"), selection: $scope) {
                Text(model.tr("仅当前单张", "This File Only"))
                    .tag(WallpaperReplacementScope.singleEntry)
                Text(model.tr("同槽位日间 + 夜间", "Both Day & Night in This Slot"))
                    .tag(WallpaperReplacementScope.sameSlotPair)
                Text(model.tr("全部槽位同外观", "All Slots (Same Appearance)"))
                    .tag(WallpaperReplacementScope.allMatchingAppearance)
                Text(model.tr("全部已缓存槽位（日夜全套）", "All Cached Slots (Day & Night)"))
                    .tag(WallpaperReplacementScope.allCachedEntries)
            }
            #if os(iOS)
            .pickerStyle(.navigationLink)
            #endif

            Text(
                model.tr(
                    "本次将生成并暂存 \(matchingCount) 个 .cpbitmap 文件。",
                    "Will encode and stage \(matchingCount) .cpbitmap file(s)."
                )
            )
            .font(.caption2)
            .foregroundStyle(palette.faint)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    #if canImport(CoreGraphics)
    private func liveFramingInViewport(_ viewport: CGSize, image: CGImage) -> Framing {
        computeFraming(
            base: framing,
            drag: dragTranslation,
            scale: pinchScale,
            viewport: viewport,
            image: image
        )
    }

    func computeFraming(
        base: Framing,
        drag: CGSize,
        scale: CGFloat,
        viewport: CGSize,
        image: CGImage
    ) -> Framing {
        base.adjusted(
            drag: drag, magnification: Double(scale), viewport: viewport,
            source: CGSize(width: image.width, height: image.height), canvas: canvasSize,
            through: preview.original)
    }
    #endif

    private func commitReplacement() {
        #if canImport(CoreGraphics) && canImport(ImageIO)
        guard !photoSession.isImporting else {
            errorMessage = model.tr("照片正在载入，请稍候", "Photo is still loading")
            return
        }
        guard let sourceCGImage = photoSession.sourceImage else {
            errorMessage = model.tr("请先从相册选择一张照片或点击「使用山湖示例」", "Please choose a photo or tap Sample first")
            return
        }
        model.stageReplacement(
            sourceImage: sourceCGImage,
            primaryEntry: request.primaryEntry,
            scope: scope,
            framing: framing,
            nightDimming: nightDimming
        ) { result in
            switch result {
            case .success:
                dismiss()
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
        #else
        dismiss()
        #endif
    }
}

// MARK: - 5 步事务写入、读回校验与生效引导 Sheet

@MainActor
struct WallpaperApplySheet: View {
    @ObservedObject var model: CarPlayWallpaperController
    let report: WallpaperTransactionReport
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = WallpaperPalette(scheme: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    VStack(spacing: 8) {
                        Image(
                            systemName: report.succeeded
                                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.system(size: 44))
                        .foregroundStyle(report.succeeded ? palette.dot : palette.stop)
                        Text(
                            report.succeeded
                                ? model.tr(
                                    "\(report.processedFileNames.count) 张壁纸已写入并校验通过",
                                    "\(report.processedFileNames.count) Wallpaper(s) Written & Verified"
                                )
                                : model.tr("操作未完成", "Operation Incomplete")
                        )
                        .font(.headline)
                        .foregroundStyle(palette.ink)
                        Text(
                            report.succeeded
                                ? model.tr(
                                    "全部目标文件已完成逐字节 SHA-256 读回比对，首次原图备份与事务快照均已安全留存。",
                                    "Every file passed byte-for-byte SHA-256 readback verification."
                                )
                                : (report.errorDescription ?? model.tr("已安全中止本次写入", "Write safely aborted"))
                        )
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(palette.info)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    VStack(alignment: .leading, spacing: 11) {
                        ForEach(report.steps) { step in
                            let localized = model.localizedStep(step)
                            HStack(alignment: .top, spacing: 10) {
                                Image(
                                    systemName: step.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill"
                                )
                                .foregroundStyle(step.succeeded ? palette.dot : palette.stop)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(localized.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(palette.ink)
                                        Spacer()
                                        Text(String(format: "%.2fs", step.durationSeconds))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(palette.faint)
                                    }
                                    Text(localized.detail)
                                        .font(.caption2)
                                        .foregroundStyle(palette.info)
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    if report.succeeded {
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .foregroundStyle(palette.warning)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(
                                    model.tr(
                                        "新壁纸需要重启手机后才会显示",
                                        "Restart your iPhone to see the new wallpaper"
                                    )
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.warning)
                                Text(
                                    model.tr(
                                        "系统把壁纸缓存在内存里、整个开机周期不变，接真车或浏览器接收端都一样，只有重启手机才会重新读取。请勿回到车载界面「设置 → 壁纸」重新点选，否则系统会按原图重建、覆盖这次修改。",
                                        "iOS caches the wallpaper in memory for the whole boot — same whether you use a real car or the browser receiver — so only a restart re-reads it. Don’t re-select the wallpaper in the car’s Settings → Wallpaper, or the system rebuilds it from the original and overwrites this change."
                                    )
                                )
                                .font(.caption2)
                                .foregroundStyle(palette.info)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.warningBackground, in: RoundedRectangle(cornerRadius: 14))

                        Button {
                            dismiss()
                        } label: {
                            Text(model.tr("我知道了，重启后生效", "Got It — Restart to Apply"))
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(
                                    palette.action,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(palette.backdrop)
            .navigationTitle(model.tr("执行报告", "Transaction Report"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.tr("完成", "Done")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - 帮助 / 常见问题（去术语、照着做即可）

@MainActor
struct WallpaperHelpSheet: View {
    @ObservedObject var model: CarPlayWallpaperController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = WallpaperPalette(scheme: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    intro(palette)
                    card(
                        palette,
                        icon: "1.circle.fill",
                        title: model.tr("怎么换壁纸（3 步）", "Change a Wallpaper (3 Steps)"),
                        body: model.tr(
                            "1. 先在车载界面「设置 → 壁纸」里选中你想换的那一张（这样系统才会生成它、这里才能改）。\n2. 回到本页，选一张照片、裁好，点底部「应用修改」。\n3. 重启手机，新壁纸就会显示（系统把壁纸缓存在内存里，只有重启才会重新读取）。",
                            "1. On the car display, open Settings → Wallpaper and select the one you want to change (so the system generates it and this app can edit it).\n2. Back here, pick a photo, crop it, and tap Apply changes.\n3. Restart your iPhone and the new wallpaper appears (iOS caches it in memory, so only a restart re-reads it)."
                        )
                    )
                    card(
                        palette,
                        icon: "questionmark.circle.fill",
                        title: model.tr("为什么改了没生效？", "Why Didn’t It Change?"),
                        body: model.tr(
                            "• 写入只改了磁盘，系统把壁纸缓存在内存里、整个开机周期不变——重启手机才会重新读取生效（接真车或浏览器都一样）。\n• 你要换的那一张，得先在车载界面的壁纸设置里被选中过一次，否则系统还没生成它。\n• 改完别再回车载界面的设置里重新点选壁纸，否则系统会按原图重做、把你的覆盖掉。",
                            "• Writing only changes the disk, and iOS caches the wallpaper in memory for the whole boot — restart your iPhone to re-read and apply it (same for a real car or the browser).\n• The wallpaper you want must have been selected once in the in-car wallpaper settings, or the system hasn’t generated it yet.\n• After changing, don’t re-pick the wallpaper in the in-car settings, or the system rebuilds it from the original and overwrites yours."
                        )
                    )
                    card(
                        palette,
                        icon: "square.grid.2x2.fill",
                        title: model.tr("一张就够吗？想换得更全", "Is One Enough? Cover More"),
                        body: model.tr(
                            "只改你在本页看到的这些，就能精准生效——一张也能准确命中。想不管车机最后显示哪张都已被换过，就把 6 张壁纸（含日间/夜间）在车载界面的壁纸设置里都点一遍，再回来用右上角「··· → 批量换图」。",
                            "Changing just the ones shown here hits precisely — even a single one works. To make sure whatever the car ends up showing is already changed, select all 6 wallpapers (day and night) once in the in-car wallpaper settings, then use ••• → Replace all images here."
                        )
                    )
                    card(
                        palette,
                        icon: "lock.fill",
                        title: model.tr("被系统覆盖了怎么办？", "What If the System Overwrites It?"),
                        body: model.tr(
                            "在右上角「··· → 通道与排障」里开启「写入后自动加锁防回收」，能让改动更持久；若已被覆盖，重新应用一次即可。",
                            "In ••• → Access Route & Diagnostics, turn on “Lock Files After Write” to make changes stick; if it was overwritten, just apply again."
                        )
                    )
                    card(
                        palette,
                        icon: "checkmark.shield.fill",
                        title: model.tr("安全吗？怎么还原？", "Is It Safe? How to Restore"),
                        body: model.tr(
                            "首次写入前会自动备份原图并逐个校验，随时可在右上角「··· → 恢复原图」一键还原。",
                            "Before the first write, originals are backed up and verified. You can restore them any time with ••• → Restore."
                        )
                    )
                }
                .frame(maxWidth: 680)
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .background(palette.backdrop)
            .navigationTitle(model.tr("帮助 / 常见问题", "Help & FAQ"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.tr("完成", "Done")) { dismiss() }
                }
            }
        }
    }

    private func intro(_ palette: WallpaperPalette) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(palette.highlight)
            Text(
                model.tr(
                    "照着下面做即可。全程已自动备份原图，随时能一键还原，放心操作。",
                    "Just follow the steps below. Originals are always backed up and one-tap restorable, so you can relax."
                )
            )
            .font(.callout)
            .foregroundStyle(palette.ink)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.soft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func card(
        _ palette: WallpaperPalette, icon: String, title: String, body: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(palette.highlight)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.ink)
            }
            Text(body)
                .font(.callout)
                .foregroundStyle(palette.info)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(palette.hairline, lineWidth: 0.5)
        )
    }
}

// MARK: - 通道策略、hotd0g 载体配置、worse_query 缓存修复与排障页

@MainActor
struct WallpaperTroubleshootView: View {
    @ObservedObject var model: CarPlayWallpaperController
    let onPickCarrierFolder: () -> Void

    var body: some View {
        let env = model.currentEnvironmentSnapshot()
        let buildText = env.osVersion.build.map { " (\($0))" } ?? ""
        let signingInfo = model.hotd0gProvider?.signingDiagnostics() ?? [:]

        Form {
            Section {
                Picker(model.tr("通道策略", "Access Route"), selection: $model.routePreference) {
                    ForEach(model.availableRoutePreferences, id: \.self) { pref in
                        Text(model.localizedPreferenceName(pref)).tag(pref)
                    }
                }
                LabeledContent(
                    model.tr("当前系统", "iOS Version"),
                    value: "iOS \(env.osVersion.versionString)\(buildText)"
                )
                LabeledContent(
                    model.tr("当前生效通道", "Active Route"),
                    value: model.activeRoute.map { model.localizedRouteName($0) }
                        ?? model.tr("未就绪", "Not Ready")
                )
                Toggle(
                    model.tr("写入后自动加锁防回收 (UF_IMMUTABLE)", "Lock Files After Write"),
                    isOn: $model.lockAfterWrite
                )
            } header: {
                Text(model.tr("跨容器访问通道（worse_query + hotd0g）", "Sandbox Escape Routes (Userspace)"))
            } footer: {
                Text(
                    model.tr(
                        "自动模式在 iOS 26.0–27.3 beta 1 且签名含 App Group 时优先使用 worse_query，失败自动回退 hotd0g；在 iOS 16–18、无 App Group 或 iOS 27.3 beta 2+（Apple 已修补 worse_query）上自动使用 hotd0g。",
                        "Automatic uses worse_query on iOS 26.0–27.3 beta 1 when signed with an App Group and falls back to hotd0g; on iOS 16–18, without an App Group, or on iOS 27.3 beta 2+, it uses hotd0g directly."
                    )
                )
            }

            Section(model.tr("hotd0g 通道与本地文件夹载体", "hotd0g Setup & Carrier")) {
                LabeledContent(
                    model.tr("hotd0g 状态", "Status"),
                    value: model.hotd0gProvider?.statusSummary() ?? "--"
                )
                LabeledContent(
                    model.tr("FileProvider 载体", "Carrier"),
                    value: model.hotd0gCarrierSummary()
                )
                if let seenID = signingInfo["siriClientBundleID"], !seenID.isEmpty {
                    LabeledContent(
                        model.tr("服务识别包名", "Siri Client ID"),
                        value: seenID
                    )
                }
                if let problem = signingInfo["identityProblem"], !problem.isEmpty {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button {
                    onPickCarrierFolder()
                } label: {
                    Label(
                        model.tr("选择「我的 iPhone」下文件夹配置载体…", "Choose Folder Under On My iPhone…"),
                        systemImage: "folder.badge.plus"
                    )
                }

                Button {
                    model.runHotd0gConnectionTest()
                } label: {
                    Label(
                        model.tr("测试 hotd0g 连接与目录列举", "Test hotd0g Connection & Listing"),
                        systemImage: "bolt.horizontal.circle"
                    )
                }
                .disabled(model.isWorking)
            }

            if WallpaperRoutePolicy.supportsWorseQueryOS(env.osVersion) {
                Section(model.tr("worse_query 通道与缓存交换", "worse_query & App Group")) {
                    LabeledContent(
                        "App Group",
                        value: model.entitledAppGroupsSummary()
                    )
                    Button {
                        model.repairWorseQueryAccessCache()
                    } label: {
                        Label(
                            model.tr("修复 App Group 缓存交换目录", "Reset App Group Access Cache"),
                            systemImage: "wrench.and.screwdriver"
                        )
                    }
                    .disabled(!env.hasAppGroup || model.isWorking)
                }
            }

            Section(model.tr("原图备份与回退编码", "Backups & Fallback Codec")) {
                LabeledContent(
                    model.tr("首次原样备份库", "Original Backups"),
                    value:
                        "\(model.originalBackupCount) · \(ByteCountFormatter.string(fromByteCount: Int64(model.originalBackupBytes), countStyle: .file))"
                )
                Picker(model.tr("模板回退像素顺序", "Template Channel Order"), selection: $model.channelOrder) {
                    ForEach(CPBitmapChannelOrder.allCases, id: \.self) { order in
                        Text(order.displayName).tag(order)
                    }
                }
            }

            Section(
                model.tr(
                    "最近诊断记录（\(model.diagnosticLogs.count)）", "Diagnostics (\(model.diagnosticLogs.count))")
            ) {
                if model.diagnosticLogs.isEmpty {
                    Text(model.tr("暂无记录", "No events yet")).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.diagnosticLogs.suffix(20).reversed().enumerated()), id: \.offset) {
                        _, event in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(event.stage.rawValue)] \(event.message)")
                                .font(.caption)
                            Text(event.timestamp.formatted(date: .omitted, time: .standard))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(model.tr("通道与排障", "Diagnostics"))
    }
}

// MARK: - 原生原地（asCopy: false）文件夹选择器适配（确保返回真实 FileProvider 作用域 URL）

private struct Hotd0gFolderPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onPicked: (URL) -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(isPresented: $isPresented) {
            IOSInPlaceFolderPicker(onPicked: onPicked)
        }
        #else
        content.fileImporter(
            isPresented: $isPresented,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let first = urls.first {
                onPicked(first)
            }
        }
        #endif
    }
}

#if os(iOS)
private struct IOSInPlaceFolderPicker: UIViewControllerRepresentable {
    let onPicked: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: (URL) -> Void
        let dismiss: DismissAction

        init(onPicked: @escaping (URL) -> Void, dismiss: DismissAction) {
            self.onPicked = onPicked
            self.dismiss = dismiss
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onPicked(first)
            }
            dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            dismiss()
        }
    }
}
#endif

#endif

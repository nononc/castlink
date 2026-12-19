import CarPlayWallpaperCore
import Foundation
import WallpaperEditing

#if canImport(SwiftUI)
import SwiftUI
#endif

#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// 按「槽位键 + 变体后缀」精确配对的亮/暗车载壁纸组（保证每一张已缓存文件都在界面中可见，绝不隐藏多后缀变体）。
public struct WallpaperSlotGroup: Identifiable, Equatable, Sendable {
    public var id: String { pairingKey }
    /// 配对唯一键：`slotKey + (variantSuffix ?? "")`。
    public let pairingKey: String
    public let slotKey: String
    public let variantSuffix: String?
    public let index: Int
    public let shortTitle: String
    public let light: WallpaperCacheEntry?
    public let dark: WallpaperCacheEntry?

    public static func makePairingKey(for descriptor: WallpaperSlotDescriptor) -> String {
        descriptor.slotKey + (descriptor.variantSuffix ?? "")
    }

    public var entries: [WallpaperCacheEntry] {
        [light, dark].compactMap { $0 }
    }

    public var resolutionText: String {
        if let size = light?.pixelSize ?? dark?.pixelSize {
            return "\(size.width) × \(size.height)"
        }
        return "--"
    }
}

/// 外观筛选。
public enum WallpaperAppearanceFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case light
    case dark

    public var id: String { rawValue }
}

/// 裁剪目标范围（严格对齐界面可见卡片范围）。
public enum WallpaperReplacementScope: String, CaseIterable, Identifiable, Sendable {
    case singleEntry
    case sameSlotPair
    case allMatchingAppearance
    case allCachedEntries

    public var id: String { rawValue }
}

/// 当前打开裁剪面板的目标。
public struct WallpaperCropRequest: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let primaryEntry: WallpaperCacheEntry
    public let defaultScope: WallpaperReplacementScope

    public init(primaryEntry: WallpaperCacheEntry, defaultScope: WallpaperReplacementScope = .singleEntry) {
        self.primaryEntry = primaryEntry
        self.defaultScope = defaultScope
    }
}

#if canImport(SwiftUI) && canImport(CoreGraphics) && canImport(ImageIO)
/// 裁剪面板专属的选图并发互斥会话：后一次选图或切换示例图立即淘汰前一次进行中的慢加载任务，绝不发生旧图反盖新图。
@MainActor
public final class CropPhotoSession: ObservableObject {
    @Published public private(set) var sourceImage: CGImage?
    @Published public private(set) var isImporting = false
    @Published public var errorMessage: String?

    private var activeTicket = UUID()
    private var activeTask: Task<Void, Never>?

    public init() {}

    public func importPhoto(_ loadRawData: @escaping @Sendable () async throws -> Data) {
        activeTask?.cancel()
        let ticket = UUID()
        activeTicket = ticket
        isImporting = true
        errorMessage = nil

        activeTask = Task { [weak self] in
            let outcome: Result<CGImage, Error>
            do {
                let raw = try await loadRawData()
                try Task.checkCancellation()
                let decoded = try await Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try WallpaperImageCodec.decodeInputPhoto(raw)
                }.value
                try Task.checkCancellation()
                outcome = .success(decoded)
            } catch {
                outcome = .failure(error)
            }

            guard let self, self.activeTicket == ticket else { return }
            self.isImporting = false
            self.activeTask = nil
            switch outcome {
            case .success(let img):
                self.sourceImage = img
                self.errorMessage = nil
            case .failure(let err):
                if !(err is CancellationError) {
                    self.errorMessage = err.localizedDescription
                }
            }
        }
    }

    public func selectSample(
        _ loadSample: @Sendable () throws -> CGImage = {
            try WallpaperImageCodec.loadBundledSamplePhoto()
        }
    ) {
        activeTask?.cancel()
        activeTask = nil
        activeTicket = UUID()
        isImporting = false
        do {
            sourceImage = try loadSample()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func cancel() {
        activeTask?.cancel()
        activeTask = nil
        activeTicket = UUID()
        isImporting = false
    }
}
#endif

#if canImport(SwiftUI)
/// 「修改壁纸」真机跨容器控制器（管理 `worse_query` + `hotd0g` 异步探测、预览缩略图、全有或全无原子暂存与异步事务）。
@MainActor
public final class CarPlayWallpaperController: ObservableObject {
    private static let routePrefDefaultsKey = "CastLink.Wallpaper.RoutePreference.v1"
    private static let lockAfterWriteDefaultsKey = "CastLink.Wallpaper.LockAfterWrite.v1"
    private static let channelOrderDefaultsKey = "CastLink.Wallpaper.ChannelOrder.v1"

    @Published public private(set) var probeStatus: WallpaperProbeStatus?
    @Published public private(set) var isProbing = false
    @Published public private(set) var isWorking = false
    @Published public private(set) var workingMessage: String?
    @Published public private(set) var lastProbeDurationSeconds: Double?
    @Published public var appearanceFilter: WallpaperAppearanceFilter = .all
    @Published public var routePreference: WallpaperRoutePreference {
        didSet {
            guard oldValue != routePreference else { return }
            defaults.set(routePreference.rawValue, forKey: Self.routePrefDefaultsKey)
            invalidateProviderSessions()
            runProbe(forceContainerRefresh: true)
        }
    }
    @Published public var lockAfterWrite: Bool {
        didSet {
            defaults.set(lockAfterWrite, forKey: Self.lockAfterWriteDefaultsKey)
        }
    }
    @Published public var channelOrder: CPBitmapChannelOrder {
        didSet {
            guard oldValue != channelOrder else { return }
            defaults.set(channelOrder.rawValue, forKey: Self.channelOrderDefaultsKey)
            reloadThumbnails()
        }
    }
    @Published public private(set) var stagedFileNames: Set<String> = []
    @Published public private(set) var lastTransactionReport: WallpaperTransactionReport?
    @Published public private(set) var diagnosticLogs: [WallpaperDiagnosticEvent] = []
    @Published public private(set) var originalBackupCount = 0
    @Published public private(set) var originalBackupBytes = 0
    @Published public private(set) var statusBannerMessage: String?
    @Published public var errorBannerMessage: String?
    @Published public var showsApplySheet = false
    @Published public var activeCropRequest: WallpaperCropRequest?

    #if canImport(CoreGraphics)
    @Published public private(set) var cacheThumbnails: [String: CGImage] = [:]
    @Published public private(set) var stagedThumbnails: [String: CGImage] = [:]
    #endif

    public let isDemoMode: Bool
    public let language: WallpaperLanguage
    public let suggestedSize: (width: Int, height: Int)?
    public let studioDirectory: URL
    public let hooks: WallpaperHostHooks
    public let engine: WallpaperTransactionEngine
    public let environmentProvider: @Sendable () -> WallpaperRouteEnvironment

    private let defaults: UserDefaults
    private var probeGeneration = 0
    private var probeTask: Task<Void, Never>?
    private var pendingProbeForceRefresh: Bool?
    private var thumbnailGeneration = 0
    private var stagedMutationEpoch = 0

    public init(
        registry: WallpaperProviderRegistry? = nil,
        storageDirectory: URL? = nil,
        studioDirectory: URL? = nil,
        hooks: WallpaperHostHooks = .standalone,
        language: WallpaperLanguage = .preferred,
        suggestedSize: (width: Int, height: Int)? = nil,
        isDemoMode: Bool = false,
        defaults: UserDefaults? = nil,
        environmentProvider: (@Sendable () -> WallpaperRouteEnvironment)? = nil
    ) {
        self.isDemoMode = isDemoMode

        let demoRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CastLinkWallpaperDemo", isDirectory: true)
        let resolvedDefaults: UserDefaults
        if let defaults {
            resolvedDefaults = defaults
        } else if isDemoMode {
            resolvedDefaults =
                UserDefaults(suiteName: WallpaperRuntimeBootstrap.demoDefaultsSuiteName)
                ?? .standard
        } else {
            resolvedDefaults = .standard
        }

        let resolvedRegistry: WallpaperProviderRegistry
        if let registry {
            resolvedRegistry = registry
        } else if isDemoMode {
            resolvedRegistry = WallpaperRuntimeBootstrap.makeDemoFixtureRegistry(
                in: demoRoot, defaults: resolvedDefaults)
        } else {
            resolvedRegistry = WallpaperRuntimeBootstrap.makeDefaultRegistry(defaults: resolvedDefaults)
        }

        let defaultAppSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory

        let resolvedStorageURL =
            storageDirectory
            ?? (isDemoMode
                ? demoRoot.appendingPathComponent("BackupStore", isDirectory: true)
                : defaultAppSupport.appendingPathComponent("CarPlayWallpaper", isDirectory: true))
        let resolvedStudioURL =
            studioDirectory
            ?? (isDemoMode
                ? demoRoot.appendingPathComponent("WallpaperStudio", isDirectory: true)
                : defaultAppSupport.appendingPathComponent("WallpaperStudio", isDirectory: true))

        let store = WallpaperBackupStore(rootDirectory: resolvedStorageURL)

        let envClosure =
            environmentProvider
            ?? {
                WallpaperRuntimeBootstrap.currentEnvironment(registry: resolvedRegistry)
            }
        let initialEnv = envClosure()
        let savedPref =
            resolvedDefaults.string(forKey: Self.routePrefDefaultsKey)
            .flatMap(WallpaperRoutePreference.init(rawValue:)) ?? .automatic
        self.routePreference = WallpaperRoutePolicy.normalizedUIPreference(
            savedPref, for: initialEnv.osVersion)
        if resolvedDefaults.object(forKey: Self.lockAfterWriteDefaultsKey) != nil {
            self.lockAfterWrite = resolvedDefaults.bool(forKey: Self.lockAfterWriteDefaultsKey)
        } else {
            self.lockAfterWrite = true
        }
        self.channelOrder =
            resolvedDefaults.string(forKey: Self.channelOrderDefaultsKey)
            .flatMap(CPBitmapChannelOrder.init(rawValue:)) ?? .bgra

        self.language = language
        self.suggestedSize = suggestedSize
        self.studioDirectory = resolvedStudioURL
        self.defaults = resolvedDefaults
        self.hooks = hooks
        self.environmentProvider = envClosure

        let relay = DiagnosticRelay()
        let combinedHooks = WallpaperHostHooks(
            isHostBusy: hooks.isHostBusy,
            hostBusyMessage: hooks.hostBusyMessage,
            onDiagnostic: { event in
                hooks.onDiagnostic?(event)
                relay.forward(event)
            }
        )
        self.engine = WallpaperTransactionEngine(
            registry: resolvedRegistry,
            backupStore: store,
            hooks: combinedHooks
        )

        relay.install { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.diagnosticLogs.append(event)
                if self.diagnosticLogs.count > 250 {
                    self.diagnosticLogs.removeFirst(self.diagnosticLogs.count - 250)
                }
            }
        }
        refreshLocalStoreState()
    }

    // MARK: - 派生状态

    public var isChinese: Bool { language == .chinese }

    public func tr(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    public var isHostBusy: Bool {
        hooks.isHostBusy()
    }

    public var currentEntries: [WallpaperCacheEntry] {
        switch probeStatus {
        case .probePass(_, _, let entries), .partialSet(_, _, let entries):
            return entries
        default:
            return []
        }
    }

    public var activeRoute: WallpaperAccessRoute? {
        switch probeStatus {
        case .probePass(let route, _, _),
            .partialSet(let route, _, _),
            .emptyCache(let route, _),
            .accessFailed(let route, _):
            return route
        case .unavailable, .none:
            return nil
        }
    }

    public var activeCacheDirectory: String? {
        switch probeStatus {
        case .probePass(_, let dir, _),
            .partialSet(_, let dir, _),
            .emptyCache(_, let dir):
            return dir
        default:
            return nil
        }
    }

    public var lockedCount: Int {
        currentEntries.filter(\.isLocked).count
    }

    public var needsHotd0gCarrierSetup: Bool {
        if case .unavailable(reason: .missingFileProviderCarrier) = probeStatus {
            return true
        }
        return false
    }

    /// 面向新手的「下一步该做什么」结论：界面据此给出单一主操作与是否显著摆出帮助入口。
    public var guidance: WallpaperGuidance {
        WallpaperGuidance.evaluate(
            status: probeStatus,
            isProbing: isProbing,
            stagedCount: stagedFileNames.count,
            backupCount: originalBackupCount
        )
    }

    public var availableRoutePreferences: [WallpaperRoutePreference] {
        let env = currentEnvironmentSnapshot()
        if WallpaperRoutePolicy.supportsWorseQueryOS(env.osVersion) {
            return WallpaperRoutePreference.allCases
        }
        return [.automatic, .preferHotd0g]
    }

    /// 按 `slotKey + variantSuffix` 配对，确保同一槽位下不同机型/版本后缀变体各自独立展示，绝不隐藏任何缓存文件。
    public var slotGroups: [WallpaperSlotGroup] {
        let grouped = Dictionary(grouping: currentEntries) {
            WallpaperSlotGroup.makePairingKey(for: $0.descriptor)
        }
        var variantsPerSlot: [String: Set<String>] = [:]
        for entry in currentEntries {
            variantsPerSlot[entry.descriptor.slotKey, default: []]
                .insert(entry.descriptor.variantSuffix ?? "")
        }

        let sortedKeys = grouped.keys.sorted()
        return sortedKeys.enumerated().map { index, pKey in
            let items = grouped[pKey] ?? []
            let light = items.first { $0.descriptor.appearance == .light }
            let dark = items.first { $0.descriptor.appearance == .dark }
            let sampleDesc = (light ?? dark)?.descriptor
            let slotKey = sampleDesc?.slotKey ?? pKey
            let suffix = sampleDesc?.variantSuffix
            let baseTitle = Self.readableSlotTitle(slotKey)
            let hasMultipleVariants = (variantsPerSlot[slotKey]?.count ?? 0) > 1
            let displayTitle: String
            if hasMultipleVariants, let suffix, !suffix.isEmpty {
                let cleanSuffix = suffix.hasPrefix("-") ? String(suffix.dropFirst()) : suffix
                displayTitle = "\(baseTitle) (\(cleanSuffix))"
            } else {
                displayTitle = baseTitle
            }

            return WallpaperSlotGroup(
                pairingKey: pKey,
                slotKey: slotKey,
                variantSuffix: suffix,
                index: index + 1,
                shortTitle: displayTitle,
                light: light,
                dark: dark
            )
        }
    }

    public var worseQueryProvider: WorseQueryWallpaperProvider? {
        engine.registry.provider(for: .worseQuery) as? WorseQueryWallpaperProvider
    }

    public var hotd0gProvider: Hotd0gWallpaperProvider? {
        engine.registry.provider(for: .hotd0g) as? Hotd0gWallpaperProvider
    }

    public func currentEnvironmentSnapshot() -> WallpaperRouteEnvironment {
        environmentProvider()
    }

    public func entitledAppGroupsSummary() -> String {
        guard let wq = worseQueryProvider else {
            return tr("未注册提供者", "Provider not registered")
        }
        let groups = wq.entitledAppGroups()
        if groups.isEmpty {
            return tr("无（签名未携带 App Group）", "None (no App Group in signature)")
        }
        return groups.joined(separator: ", ")
    }

    public func hotd0gCarrierSummary() -> String {
        guard let hd = hotd0gProvider else {
            return tr("未注册提供者", "Provider not registered")
        }
        if let source = hd.carrierStore.carrierSourceDescription() {
            let localizedSource = localizedCarrierSource(source)
            return tr("已就绪（\(localizedSource)）", "Ready (\(localizedSource))")
        }
        if hd.carrierStore.hasCarrier() {
            return tr("已就绪", "Ready")
        }
        let env = currentEnvironmentSnapshot()
        if !WallpaperRoutePolicy.hotd0gRequiresCarrier(env.osVersion) {
            return tr("当前系统免载体直连", "Not needed on this iOS version")
        }
        return tr("未配置（请选择一次本地文件夹）", "Not set (pick a local folder once)")
    }

    public func localizedCarrierSource(_ rawSource: String) -> String {
        guard !isChinese else { return rawSource }
        switch rawSource {
        case "已保存的本地文件夹", "已保存的文件夹载体":
            return "Saved Local Folder"
        case "应用自身 Documents 目录":
            return "App Documents"
        case "本地文件夹":
            return "Local Folder"
        default:
            return rawSource
        }
    }

    public func localizedRouteName(_ route: WallpaperAccessRoute) -> String {
        switch route {
        case .direct:
            return tr("直接访问", "Direct Access")
        case .worseQuery:
            return "worse_query"
        case .hotd0g:
            return "hotd0g"
        }
    }

    public func localizedPreferenceName(_ preference: WallpaperRoutePreference) -> String {
        switch preference {
        case .automatic:
            return tr("自动选择", "Automatic")
        case .preferHotd0g:
            return tr("优先 hotd0g", "Prefer hotd0g")
        case .worseQueryOnly:
            return tr("仅 worse_query", "worse_query Only")
        }
    }

    public func localizedUnavailableSummary(_ reason: WallpaperRouteUnavailableReason) -> String {
        guard !isChinese else { return reason.summary }
        switch reason {
        case .unsupportedOS(let version):
            return "iOS \(version) is outside the supported version range"
        case .worseQueryPatched:
            return "Apple patched worse_query starting in iOS 27.3 beta 2"
        case .missingAppGroup:
            return "App signature does not include an openable App Group"
        case .missingFileProviderCarrier:
            return "On iOS 18 / 27, hotd0g needs a FileProvider folder carrier (enable iCloud Drive or pick a local folder once)"
        case .providerNotRegistered(let route):
            return "Local \(localizedRouteName(route)) provider is not registered"
        }
    }

    public func localizedStep(_ step: WallpaperTransactionStep) -> (title: String, detail: String) {
        if isChinese {
            return (step.title, step.detail)
        }
        switch step.stage {
        case .hostGuard:
            return (
                "Host Activity & Whitelist Check",
                step.succeeded
                    ? "Host idle · Target container and file names passed whitelist checks"
                    : step.detail
            )
        case .backup:
            return (
                "Backup Originals & Safety Snapshot",
                step.succeeded
                    ? "Verified manifest.json saved for atomic rollback"
                    : step.detail
            )
        case .write:
            return (
                "Unlock & Write New .cpbitmap Files",
                step.succeeded
                    ? "Replaced target cache files in place without symlink traversal"
                    : step.detail
            )
        case .verify:
            return (
                "Byte-for-Byte SHA-256 Readback Check",
                step.succeeded
                    ? "All written files matched SHA-256 and 28-byte trailer signatures"
                    : step.detail
            )
        case .lock:
            return (
                lockAfterWrite ? "Re-lock Files Against Eviction" : "Finalize Staged State",
                "Updated lock flags and cleaned up staged files"
            )
        case .restore:
            return (
                "Verify & Restore Original Wallpapers",
                step.succeeded
                    ? "Verified and restored original .cpbitmap files"
                    : step.detail
            )
        case .rollback:
            return (
                "Automatic Rollback & Verification",
                step.succeeded
                    ? "Restored pre-operation snapshot and verified SHA-256"
                    : "Rollback error: \(step.detail)"
            )
        case .probe, .grant, .stage:
            return (step.stage.rawValue.capitalized, step.detail)
        }
    }

    // MARK: - 异步探测与缩略图刷新

    public func refreshLocalStoreState() {
        stagedFileNames = Set(engine.backupStore.stagedFileNames())
        let verifiedOriginals = engine.backupStore.listVerifiedOriginals()
        originalBackupCount = verifiedOriginals.count
        originalBackupBytes = verifiedOriginals.reduce(0) { $0 + $1.byteCount }
    }

    public func runProbe(forceContainerRefresh: Bool = false) {
        if isProbing {
            probeGeneration += 1
            pendingProbeForceRefresh = (pendingProbeForceRefresh ?? false) || forceContainerRefresh
            return
        }
        isProbing = true
        errorBannerMessage = nil
        probeGeneration += 1
        let currentGen = probeGeneration
        let engine = self.engine
        let envProvider = self.environmentProvider
        let pref = self.routePreference
        let wq = self.worseQueryProvider
        let hd = self.hotd0gProvider

        probeTask = Task.detached(priority: .userInitiated) { [weak self] in
            if forceContainerRefresh {
                wq?.invalidateState()
                hd?.invalidateState()
            }
            let started = Date()
            let env = envProvider()
            let effectivePref = WallpaperRoutePolicy.normalizedUIPreference(pref, for: env.osVersion)
            let status = engine.probe(environment: env, preference: effectivePref)
            let elapsed = Date().timeIntervalSince(started)

            await MainActor.run {
                guard let self else { return }
                if let nextForce = self.pendingProbeForceRefresh {
                    self.pendingProbeForceRefresh = nil
                    self.isProbing = false
                    self.probeTask = nil
                    self.runProbe(forceContainerRefresh: nextForce)
                    return
                }
                guard self.probeGeneration == currentGen else {
                    self.isProbing = false
                    self.probeTask = nil
                    return
                }
                self.probeStatus = status
                self.lastProbeDurationSeconds = elapsed
                self.isProbing = false
                self.probeTask = nil
                self.refreshLocalStoreState()
                self.reloadThumbnails()
            }
        }
    }

    public func reloadThumbnails() {
        #if canImport(CoreGraphics) && canImport(ImageIO)
        thumbnailGeneration += 1
        let myThumbGen = thumbnailGeneration
        let capturedStagedEpoch = stagedMutationEpoch
        guard let route = activeRoute,
            let provider = engine.registry.provider(for: route)
        else {
            cacheThumbnails = [:]
            return
        }
        let entries = currentEntries
        let stagedSet = stagedFileNames
        let order = channelOrder
        let store = engine.backupStore

        Task.detached(priority: .utility) { [weak self] in
            var decodedCache: [String: CGImage] = [:]
            var decodedStaged: [String: CGImage] = [:]

            for entry in entries {
                let fileName = entry.descriptor.fileName
                if let raw = try? provider.readFile(at: entry.fullPath),
                    let thumb = WallpaperImageCodec.decodePreviewThumbnail(from: raw, order: order)
                {
                    decodedCache[fileName] = thumb
                }
                if stagedSet.contains(fileName),
                    let stagedRaw = try? store.readStagedData(fileName: fileName),
                    let stagedThumb = WallpaperImageCodec.decodePreviewThumbnail(
                        from: stagedRaw, order: order)
                {
                    decodedStaged[fileName] = stagedThumb
                }
            }

            await MainActor.run { [decodedCache, decodedStaged] in
                guard let self, self.thumbnailGeneration == myThumbGen else { return }
                self.cacheThumbnails = decodedCache
                if self.stagedMutationEpoch == capturedStagedEpoch {
                    self.stagedThumbnails = decodedStaged
                } else {
                    for (name, thumb) in decodedStaged
                    where self.stagedFileNames.contains(name) && self.stagedThumbnails[name] == nil {
                        self.stagedThumbnails[name] = thumb
                    }
                }
            }
        }
        #endif
    }

    // MARK: - 裁剪与全有或全无原子批量暂存

    /// 严格按界面可见的 `slotGroups` 推导目标文件集合，保证确认数量与实际处理范围 1:1 一致。
    public func entries(for scope: WallpaperReplacementScope, primary: WallpaperCacheEntry)
        -> [WallpaperCacheEntry]
    {
        let groups = slotGroups
        switch scope {
        case .singleEntry:
            return [primary]
        case .sameSlotPair:
            let key = WallpaperSlotGroup.makePairingKey(for: primary.descriptor)
            guard let group = groups.first(where: { $0.pairingKey == key }) else {
                return [primary]
            }
            return group.entries
        case .allMatchingAppearance:
            return groups.compactMap { group in
                primary.descriptor.appearance == .light ? group.light : group.dark
            }
        case .allCachedEntries:
            return groups.flatMap(\.entries)
        }
    }

    #if canImport(CoreGraphics) && canImport(ImageIO)
    func stageReplacement(
        sourceImage: CGImage,
        primaryEntry: WallpaperCacheEntry,
        scope: WallpaperReplacementScope,
        framing: Framing,
        nightDimming: Double,
        applyDimmingToLight: Bool = false,
        completion: @escaping @MainActor (Result<Int, Error>) -> Void
    ) {
        guard let route = activeRoute,
            let provider = engine.registry.provider(for: route)
        else {
            completion(
                .failure(WallpaperTransactionError.providerUnavailable(.providerNotRegistered(.hotd0g))))
            return
        }

        let targets = entries(for: scope, primary: primaryEntry)
        guard !targets.isEmpty else {
            completion(.failure(WallpaperTransactionError.noChangesStaged))
            return
        }

        isWorking = true
        workingMessage = tr("正在按各槽位尺寸编码壁纸…", "Encoding wallpapers for target slots…")
        let order = channelOrder
        let store = engine.backupStore

        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<(count: Int, previews: [String: CGImage]), Error>
            do {
                // 先在内存中把整批目标全部编码完毕，再走全有或全无原子写盘；任一张失败绝不留下半批新图
                var encodedBatch: [(fileName: String, data: Data)] = []
                encodedBatch.reserveCapacity(targets.count)
                var newPreviews: [String: CGImage] = [:]

                for target in targets {
                    let fileName = target.descriptor.fileName
                    let referenceData: Data
                    if let originals = try? store.loadVerifiedOriginals(fileNames: [fileName]),
                        let first = originals.first
                    {
                        referenceData = first.1
                    } else {
                        referenceData = try provider.readFile(at: target.fullPath)
                    }

                    let dim =
                        (target.descriptor.appearance == .dark || applyDimmingToLight)
                        ? nightDimming : 0.0
                    let encoded = try WallpaperImageCodec.encodeReplacement(
                        sourceImage: sourceImage,
                        originalCPBitmapData: referenceData,
                        centerX: framing.x,
                        centerY: framing.y,
                        zoom: framing.zoom,
                        dimming: dim,
                        order: order
                    )
                    encodedBatch.append((fileName: fileName, data: encoded.cpbitmapData))
                    if let thumb = encoded.thumbnail {
                        newPreviews[fileName] = thumb
                    }
                }

                try store.stageReplacementsAtomically(encodedBatch)
                outcome = .success((encodedBatch.count, newPreviews))
            } catch {
                outcome = .failure(error)
            }

            await MainActor.run {
                guard let self else { return }
                self.isWorking = false
                self.workingMessage = nil
                switch outcome {
                case .success(let value):
                    self.stagedMutationEpoch += 1
                    for (k, v) in value.previews {
                        self.stagedThumbnails[k] = v
                    }
                    self.refreshLocalStoreState()
                    self.statusBannerMessage = self.tr(
                        "已暂存 \(value.count) 张壁纸，点击底部「应用修改」写入系统缓存",
                        "Staged \(value.count) wallpaper(s). Tap Apply below to write.")
                    completion(.success(value.count))
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }
    #endif

    public func cancelStagedEdit(for fileName: String) {
        stagedMutationEpoch += 1
        engine.backupStore.removeStaged(fileName: fileName)
        #if canImport(CoreGraphics)
        stagedThumbnails.removeValue(forKey: fileName)
        #endif
        refreshLocalStoreState()
    }

    public func clearAllStagedEdits() {
        stagedMutationEpoch += 1
        engine.backupStore.clearAllStaged()
        #if canImport(CoreGraphics)
        stagedThumbnails.removeAll()
        #endif
        refreshLocalStoreState()
    }

    // MARK: - 异步文件锁定、事务写入与恢复原装（不阻塞主线程）

    public func toggleLock(for entry: WallpaperCacheEntry) {
        guard !isHostBusy, !isWorking,
            let route = activeRoute,
            let provider = engine.registry.provider(for: route)
        else { return }
        let targetLocked = !entry.isLocked
        let fullPath = entry.fullPath
        isWorking = true
        workingMessage = tr("正在更新文件锁定状态…", "Updating file lock…")

        Task.detached(priority: .userInitiated) { [weak self] in
            let errText: String?
            do {
                try provider.setFileLocked(targetLocked, at: fullPath)
                errText = nil
            } catch {
                errText = error.localizedDescription
            }
            await MainActor.run {
                guard let self else { return }
                self.isWorking = false
                self.workingMessage = nil
                if let errText {
                    self.errorBannerMessage = errText
                } else {
                    self.runProbe()
                }
            }
        }
    }

    public func setAllLocked(_ locked: Bool) {
        guard !isHostBusy, !isWorking,
            let route = activeRoute,
            let provider = engine.registry.provider(for: route)
        else { return }
        let entries = currentEntries
        isWorking = true
        workingMessage = tr("正在批量更新锁定状态…", "Updating locks…")

        Task.detached(priority: .userInitiated) { [weak self] in
            for entry in entries {
                _ = try? provider.setFileLocked(locked, at: entry.fullPath)
            }
            await MainActor.run {
                guard let self else { return }
                self.isWorking = false
                self.workingMessage = nil
                self.runProbe()
            }
        }
    }

    public func applyAllStagedChanges() {
        Task {
            _ = await applyAllStagedChangesAsync()
        }
    }

    @discardableResult
    public func applyAllStagedChangesAsync() async -> WallpaperTransactionReport? {
        guard !isWorking else { return nil }
        while let inflightProbe = probeTask {
            await inflightProbe.value
        }
        guard let route = activeRoute, let cacheDir = activeCacheDirectory else { return nil }

        isWorking = true
        workingMessage = tr(
            "正在备份原图、写入系统缓存并核验 SHA-256…",
            "Backing up, writing & verifying SHA-256…"
        )
        errorBannerMessage = nil
        statusBannerMessage = nil

        let report = await engine.applyStagedChangesAsync(
            route: route,
            cacheDirectory: cacheDir,
            lockAfterWrite: lockAfterWrite
        )

        isWorking = false
        workingMessage = nil
        lastTransactionReport = report
        showsApplySheet = true
        #if canImport(CoreGraphics)
        if report.succeeded {
            stagedMutationEpoch += 1
            stagedThumbnails.removeAll()
        }
        #endif
        refreshLocalStoreState()
        if report.succeeded {
            runProbe()
        }
        return report
    }

    public func restoreAllOriginals() {
        Task {
            _ = await restoreAllOriginalsAsync()
        }
    }

    @discardableResult
    public func restoreAllOriginalsAsync() async -> WallpaperTransactionReport? {
        guard !isWorking else { return nil }
        while let inflightProbe = probeTask {
            await inflightProbe.value
        }
        guard let route = activeRoute, let cacheDir = activeCacheDirectory else { return nil }

        isWorking = true
        workingMessage = tr(
            "正在核验首次原图备份并写回恢复…",
            "Verifying & restoring original wallpapers…"
        )
        errorBannerMessage = nil
        statusBannerMessage = nil

        let report = await engine.restoreOriginalsAsync(route: route, cacheDirectory: cacheDir)

        isWorking = false
        workingMessage = nil
        lastTransactionReport = report
        showsApplySheet = true
        #if canImport(CoreGraphics)
        if report.succeeded {
            stagedMutationEpoch += 1
            stagedThumbnails.removeAll()
        }
        #endif
        refreshLocalStoreState()
        if report.succeeded {
            runProbe()
        }
        return report
    }

    // MARK: - hotd0g 载体配置、实测与 worse_query 缓存目录修复

    public func saveHotd0gCarrierFolder(_ url: URL) {
        guard let hd = hotd0gProvider else {
            errorBannerMessage = tr("当前未注册 hotd0g 提供者", "hotd0g provider is not registered")
            return
        }
        switch hd.carrierStore.savePickedFolderURL(url) {
        case .success(let folderName):
            errorBannerMessage = nil
            statusBannerMessage = tr(
                "已保存载体文件夹「\(folderName)」，正在重新连接检测…",
                "Saved carrier folder “\(folderName)”. Re-probing…")
            hd.invalidateState()
            runProbe(forceContainerRefresh: true)
        case .failure(let err):
            errorBannerMessage = err.localizedDescription
        }
    }

    public func runHotd0gConnectionTest() {
        guard let hd = hotd0gProvider else { return }
        isWorking = true
        workingMessage = tr("正在连接 VoiceShortcuts 并测试目录读取…", "Testing VoiceShortcuts & container listing…")
        errorBannerMessage = nil
        statusBannerMessage = nil

        Task.detached(priority: .userInitiated) { [weak self] in
            let res = hd.testConnectionAndListing()
            await MainActor.run {
                guard let self else { return }
                self.isWorking = false
                self.workingMessage = nil
                if res.ok {
                    self.statusBannerMessage = res.detail
                    self.runProbe(forceContainerRefresh: true)
                } else {
                    self.errorBannerMessage = res.detail
                }
            }
        }
    }

    public func repairWorseQueryAccessCache() {
        guard let wq = worseQueryProvider else { return }
        isWorking = true
        workingMessage = tr("正在无损修复 App Group Caches 交换目录…", "Repairing App Group Caches directory…")
        errorBannerMessage = nil
        statusBannerMessage = nil

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try wq.resetAccessCache() }
            await MainActor.run {
                guard let self else { return }
                self.isWorking = false
                self.workingMessage = nil
                switch result {
                case .success(let steps):
                    self.statusBannerMessage = steps.joined(separator: " · ")
                    self.runProbe(forceContainerRefresh: true)
                case .failure(let error):
                    self.errorBannerMessage = error.localizedDescription
                }
            }
        }
    }

    private func invalidateProviderSessions() {
        worseQueryProvider?.invalidateState()
        hotd0gProvider?.invalidateState()
    }

    private static func readableSlotTitle(_ slotKey: String) -> String {
        let trimmed = slotKey.replacingOccurrences(of: "CARWallpaper", with: "")
        return trimmed.isEmpty ? slotKey : trimmed
    }
}

#if DEBUG && targetEnvironment(simulator) && canImport(ImageIO)
extension CarPlayWallpaperController {
    func displayDemoAlbum(_ album: WallpaperDemoAlbum) {
        guard isDemoMode else { return }
        cacheThumbnails = album.photos
        stagedThumbnails = album.pending
        stagedFileNames = Set(album.pending.keys)
        probeStatus =
            album.entries.count == 12
            ? .probePass(route: .direct, cacheDirectory: "", entries: album.entries)
            : .partialSet(route: .direct, cacheDirectory: "", entries: album.entries)
    }
}
#endif

private final class DiagnosticRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (@Sendable (WallpaperDiagnosticEvent) -> Void)?

    func install(_ handler: @escaping @Sendable (WallpaperDiagnosticEvent) -> Void) {
        lock.lock()
        sink = handler
        lock.unlock()
    }

    func forward(_ event: WallpaperDiagnosticEvent) {
        lock.lock()
        let handler = sink
        lock.unlock()
        handler?(event)
    }
}
#endif

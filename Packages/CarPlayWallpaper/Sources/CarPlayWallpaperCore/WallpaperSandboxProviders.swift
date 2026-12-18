// 本文件中的 `worse_query` 与 `hotd0g` 跨容器访问提供者与 FileProvider 载体管理改写自：
// - forcequitOS/worse_query（https://github.com/forcequitOS/worse_query，提交 d1540e2，GPL-3.0）；
// - lostfnm/hotd0g（https://github.com/lostfnm/hotd0g，提交 7419636，GPL-3.0）；
// - kolbicz/WQFiles（https://github.com/kolbicz/WQFiles，提交 6ffccb4，GPL-3.0-or-later）的 `WQAccess.m` / `WQHotdog.m`。
// 完整开源声明见仓库根目录 `THIRD_PARTY_NOTICES.md`。

import Foundation

#if canImport(Darwin)
import Darwin
import WallpaperSandboxBridge
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - 可注入运行期桥接接口（真机默认走 WallpaperSandboxBridge，单测可全平台确定性注入仿真后端）

public struct Hotd0gBookmarkResolution: Equatable, Sendable {
    public let ok: Bool
    public let scope: Data?
    public let resolvedPath: String?
    public let promiseScope: Data?
    public let originalScope: Data?
    public let error: String?

    public init(
        ok: Bool,
        scope: Data? = nil,
        resolvedPath: String? = nil,
        promiseScope: Data? = nil,
        originalScope: Data? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.scope = scope
        self.resolvedPath = resolvedPath
        self.promiseScope = promiseScope
        self.originalScope = originalScope
        self.error = error
    }
}

public struct Hotd0gRuntimeBackend: Sendable {
    public var connect:
        @Sendable () -> (
            ok: Bool, error: String?, serviceRefused: Bool, identityProblem: String?
        )
    public var resetConnection: @Sendable () -> Void
    public var createBookmark:
        @Sendable (_ url: URL, _ securityScoped: Bool) -> Result<Data, WallpaperAccessError>
    public var resolveBookmark:
        @Sendable (_ bookmark: Data, _ timeout: TimeInterval) -> Hotd0gBookmarkResolution
    public var consumeScope: @Sendable (Data) -> Int64
    public var releaseHandle: @Sendable (Int64) -> Void
    public var signingDiagnostics: @Sendable () -> [String: String]
    public var hasUbiquityToken: @Sendable () -> Bool
    public var documentsDirectoryURL: @Sendable () -> URL?
    public var mobileDocumentsPath: String
    public var sharedAppGroupsPath: String
    public var mobileRootPath: String
    public var statInode: @Sendable (String) -> UInt64?
    public var readDirectoryEntriesWithInodes: @Sendable (String) -> [(name: String, inode: UInt64)]?
    public var isPathOpenable: @Sendable (String) -> Bool
    public var enumerateContainerManager:
        @Sendable () -> [(path: String, identifier: String?, hasConflict: Bool)]
    public var readContainerIdentifier: @Sendable (String) -> String?
    public var fastVolumeScan:
        @Sendable (TimeInterval) -> (
            directContainers: [String],
            launchServicesStores: [String],
            candidateContainers: [String]
        )

    public init(
        connect:
            @escaping @Sendable () -> (
                ok: Bool, error: String?, serviceRefused: Bool, identityProblem: String?
            ),
        resetConnection: @escaping @Sendable () -> Void,
        createBookmark:
            @escaping @Sendable (_ url: URL, _ securityScoped: Bool) -> Result<Data, WallpaperAccessError>,
        resolveBookmark:
            @escaping @Sendable (_ bookmark: Data, _ timeout: TimeInterval) -> Hotd0gBookmarkResolution,
        consumeScope: @escaping @Sendable (Data) -> Int64,
        releaseHandle: @escaping @Sendable (Int64) -> Void,
        signingDiagnostics: @escaping @Sendable () -> [String: String],
        hasUbiquityToken: @escaping @Sendable () -> Bool,
        documentsDirectoryURL: @escaping @Sendable () -> URL?,
        mobileDocumentsPath: String = "/private/var/mobile/Library/Mobile Documents",
        sharedAppGroupsPath: String = "/private/var/mobile/Containers/Shared/AppGroup",
        mobileRootPath: String = "/private/var/mobile",
        statInode: @escaping @Sendable (String) -> UInt64?,
        readDirectoryEntriesWithInodes: @escaping @Sendable (String) -> [(name: String, inode: UInt64)]?,
        isPathOpenable: @escaping @Sendable (String) -> Bool,
        enumerateContainerManager:
            @escaping @Sendable () -> [(path: String, identifier: String?, hasConflict: Bool)],
        readContainerIdentifier: @escaping @Sendable (String) -> String?,
        fastVolumeScan:
            @escaping @Sendable (TimeInterval) -> (
                directContainers: [String],
                launchServicesStores: [String],
                candidateContainers: [String]
            )
    ) {
        self.connect = connect
        self.resetConnection = resetConnection
        self.createBookmark = createBookmark
        self.resolveBookmark = resolveBookmark
        self.consumeScope = consumeScope
        self.releaseHandle = releaseHandle
        self.signingDiagnostics = signingDiagnostics
        self.hasUbiquityToken = hasUbiquityToken
        self.documentsDirectoryURL = documentsDirectoryURL
        self.mobileDocumentsPath = mobileDocumentsPath
        self.sharedAppGroupsPath = sharedAppGroupsPath
        self.mobileRootPath = mobileRootPath
        self.statInode = statInode
        self.readDirectoryEntriesWithInodes = readDirectoryEntriesWithInodes
        self.isPathOpenable = isPathOpenable
        self.enumerateContainerManager = enumerateContainerManager
        self.readContainerIdentifier = readContainerIdentifier
        self.fastVolumeScan = fastVolumeScan
    }

    public static let live: Hotd0gRuntimeBackend = {
        #if canImport(Darwin)
        return Hotd0gRuntimeBackend(
            connect: {
                var errText: NSString?
                var refused: ObjCBool = false
                var idProb: NSString?
                let ok = CLKWallpaperHotd0gConnect(&errText, &refused, &idProb)
                return (ok, errText as String?, refused.boolValue, idProb as String?)
            },
            resetConnection: {
                CLKWallpaperHotd0gResetConnection()
            },
            createBookmark: { url, scoped in
                var errText: NSString?
                guard let bm = CLKWallpaperCreateBookmark(url, scoped, &errText) else {
                    return .failure(
                        .ioFailed(
                            stage: "bookmark",
                            detail: (errText as String?) ?? "无法创建本地书签"
                        ))
                }
                return .success(bm)
            },
            resolveBookmark: { bm, timeout in
                let raw = CLKWallpaperHotd0gResolveBookmark(bm, timeout)
                return Hotd0gBookmarkResolution(
                    ok: (raw["ok"] as? Bool) == true,
                    scope: raw["scope"] as? Data,
                    resolvedPath: raw["resolvedPath"] as? String,
                    promiseScope: raw["promiseScope"] as? Data,
                    originalScope: raw["originalScope"] as? Data,
                    error: raw["error"] as? String
                )
            },
            consumeScope: { data in
                CLKWallpaperConsumeSandboxTokenData(data)
            },
            releaseHandle: { handle in
                CLKWallpaperReleaseSandboxHandle(handle)
            },
            signingDiagnostics: {
                let raw = CLKWallpaperSigningIdentityReport()
                var out: [String: String] = [:]
                for (k, v) in raw { out[k] = "\(v)" }
                return out
            },
            hasUbiquityToken: {
                FileManager.default.ubiquityIdentityToken != nil
            },
            documentsDirectoryURL: {
                FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            },
            statInode: { path in
                var st = stat()
                guard lstat(path, &st) == 0, st.st_ino != 0 else { return nil }
                return UInt64(st.st_ino)
            },
            readDirectoryEntriesWithInodes: { dirPath in
                guard let dir = opendir(dirPath) else { return nil }
                defer { closedir(dir) }
                var entries: [(String, UInt64)] = []
                while let ent = readdir(dir) {
                    let name = withUnsafePointer(to: ent.pointee.d_name) { ptr in
                        ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX)) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." || name.isEmpty { continue }
                    entries.append((name, UInt64(ent.pointee.d_ino)))
                }
                return entries
            },
            isPathOpenable: { path in
                POSIXSafeFileOps.isPathOpenable(path)
            },
            enumerateContainerManager: {
                CLKWallpaperEnumerateContainerManager(nil).compactMap { dict in
                    guard let p = dict["path"] else { return nil }
                    return (p, dict["identifier"], dict["identifierConflict"] == "true")
                }
            },
            readContainerIdentifier: { path in
                CLKWallpaperReadContainerIdentifier(path, nil)
            },
            fastVolumeScan: { budget in
                let res = CLKWallpaperFastVolumeScan(budget)
                return (
                    (res["directContainerPaths"] as? [String]) ?? [],
                    (res["launchServicesStorePaths"] as? [String]) ?? [],
                    (res["candidateContainerPaths"] as? [String]) ?? []
                )
            }
        )
        #else
        return Hotd0gRuntimeBackend(
            connect: { (false, "当前平台不支持 hotd0g XPC", false, nil) },
            resetConnection: {},
            createBookmark: { _, _ in
                .failure(.ioFailed(stage: "bookmark", detail: "当前平台不支持 NSURL 书签"))
            },
            resolveBookmark: { _, _ in
                Hotd0gBookmarkResolution(ok: false, error: "当前平台不支持 hotd0g XPC")
            },
            consumeScope: { _ in -1 },
            releaseHandle: { _ in },
            signingDiagnostics: { [:] },
            hasUbiquityToken: { false },
            documentsDirectoryURL: { nil },
            statInode: { path in
                var st = stat()
                guard lstat(path, &st) == 0, st.st_ino != 0 else { return nil }
                return UInt64(st.st_ino)
            },
            readDirectoryEntriesWithInodes: { dirPath in
                guard let dir = opendir(dirPath) else { return nil }
                defer { closedir(dir) }
                var entries: [(String, UInt64)] = []
                while let ent = readdir(dir) {
                    let name = withUnsafePointer(to: ent.pointee.d_name) { ptr in
                        ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX)) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." || name.isEmpty { continue }
                    entries.append((name, UInt64(ent.pointee.d_ino)))
                }
                return entries
            },
            isPathOpenable: { path in POSIXSafeFileOps.isPathOpenable(path) },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) }
        )
        #endif
    }()
}

public struct WorseQueryRuntimeBackend: Sendable {
    public var osMajorVersion: @Sendable () -> Int
    public var entitledAppGroups: @Sendable () -> [String]
    public var resolveAppGroupRoot: @Sendable (_ groupID: String) -> String?
    public var issueToken: @Sendable (_ groupID: String, _ altFlags: Bool, _ consume: Bool) -> Int64
    public var releaseHandle: @Sendable (Int64) -> Void
    public var pathExists: @Sendable (String) -> Bool
    public var isPathOpenable: @Sendable (String) -> Bool
    public var enumerateContainerManager:
        @Sendable () -> [(path: String, identifier: String?, hasConflict: Bool)]
    public var readContainerIdentifier: @Sendable (String) -> String?
    public var fastVolumeScan:
        @Sendable (TimeInterval) -> (
            directContainers: [String],
            launchServicesStores: [String],
            candidateContainers: [String]
        )

    public init(
        osMajorVersion: @escaping @Sendable () -> Int,
        entitledAppGroups: @escaping @Sendable () -> [String],
        resolveAppGroupRoot: @escaping @Sendable (_ groupID: String) -> String?,
        issueToken: @escaping @Sendable (_ groupID: String, _ altFlags: Bool, _ consume: Bool) -> Int64,
        releaseHandle: @escaping @Sendable (Int64) -> Void,
        pathExists: @escaping @Sendable (String) -> Bool,
        isPathOpenable: @escaping @Sendable (String) -> Bool,
        enumerateContainerManager:
            @escaping @Sendable () -> [(path: String, identifier: String?, hasConflict: Bool)],
        readContainerIdentifier: @escaping @Sendable (String) -> String?,
        fastVolumeScan:
            @escaping @Sendable (TimeInterval) -> (
                directContainers: [String],
                launchServicesStores: [String],
                candidateContainers: [String]
            )
    ) {
        self.osMajorVersion = osMajorVersion
        self.entitledAppGroups = entitledAppGroups
        self.resolveAppGroupRoot = resolveAppGroupRoot
        self.issueToken = issueToken
        self.releaseHandle = releaseHandle
        self.pathExists = pathExists
        self.isPathOpenable = isPathOpenable
        self.enumerateContainerManager = enumerateContainerManager
        self.readContainerIdentifier = readContainerIdentifier
        self.fastVolumeScan = fastVolumeScan
    }

    public static let live: WorseQueryRuntimeBackend = {
        #if canImport(Darwin)
        return WorseQueryRuntimeBackend(
            osMajorVersion: { ProcessInfo.processInfo.operatingSystemVersion.majorVersion },
            entitledAppGroups: { CLKWallpaperEntitledAppGroups() },
            resolveAppGroupRoot: { groupID in
                var diag: NSString?
                return CLKWallpaperResolveAppGroupRoot(groupID, &diag)
            },
            issueToken: { groupID, alt, consume in
                var errText: NSString?
                return CLKWallpaperWorseQueryIssueToken(groupID, alt, consume, nil, &errText)
            },
            releaseHandle: { handle in
                CLKWallpaperReleaseSandboxHandle(handle)
            },
            pathExists: { path in
                var st = stat()
                return lstat(path, &st) == 0
            },
            isPathOpenable: { path in
                POSIXSafeFileOps.isPathOpenable(path)
            },
            enumerateContainerManager: {
                CLKWallpaperEnumerateContainerManager(nil).compactMap { dict in
                    guard let p = dict["path"] else { return nil }
                    return (p, dict["identifier"], dict["identifierConflict"] == "true")
                }
            },
            readContainerIdentifier: { path in
                CLKWallpaperReadContainerIdentifier(path, nil)
            },
            fastVolumeScan: { budget in
                let res = CLKWallpaperFastVolumeScan(budget)
                return (
                    (res["directContainerPaths"] as? [String]) ?? [],
                    (res["launchServicesStorePaths"] as? [String]) ?? [],
                    (res["candidateContainerPaths"] as? [String]) ?? []
                )
            }
        )
        #else
        return WorseQueryRuntimeBackend(
            osMajorVersion: { ProcessInfo.processInfo.operatingSystemVersion.majorVersion },
            entitledAppGroups: { [] },
            resolveAppGroupRoot: { _ in nil },
            issueToken: { _, _, _ in -2 },
            releaseHandle: { _ in },
            pathExists: { path in
                var st = stat()
                return lstat(path, &st) == 0
            },
            isPathOpenable: { path in POSIXSafeFileOps.isPathOpenable(path) },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) }
        )
        #endif
    }()
}

// MARK: - hotd0g FileProvider 载体书签存储与自动发现

/// 管理 iOS 18 / 27 下 `hotd0g` 所需的 FileProvider 载体书签（持久化手选目录 + 自动探索 Documents / iCloud Drive）。
public final class Hotd0gCarrierStore: @unchecked Sendable {
    public static let bookmarkDefaultsKey = "CastLink.Wallpaper.Hotd0gCarrierBookmark.v1"
    public static let sourceNameDefaultsKey = "CastLink.Wallpaper.Hotd0gCarrierSource.v1"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let backend: Hotd0gRuntimeBackend
    private var cachedCarrier: (bookmark: Data, blob: String, source: String)?
    private var lastLightweightProbeTime: Date?
    private var lastAutoSearchTime: Date?
    private let autoSearchCooldownSeconds: TimeInterval

    public init(
        defaults: UserDefaults = .standard,
        backend: Hotd0gRuntimeBackend = .live,
        autoSearchCooldownSeconds: TimeInterval = 120
    ) {
        self.defaults = defaults
        self.backend = backend
        self.autoSearchCooldownSeconds = max(0, autoSearchCooldownSeconds)
    }

    /// 当前是否已有经 `0x2070` 书签核验的可用载体（绝不仅凭 Apple ID 登录状态误判，冷却期内零磁盘/书签 I/O）。
    public func hasCarrier() -> Bool {
        lock.lock()
        if cachedCarrier != nil {
            lock.unlock()
            return true
        }
        lock.unlock()

        if let saved = defaults.data(forKey: Self.bookmarkDefaultsKey),
            let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: saved)
        {
            let source = defaults.string(forKey: Self.sourceNameDefaultsKey) ?? "已保存的本地文件夹"
            install(bookmark: saved, blob: blob, source: source, persist: false)
            return true
        }

        lock.lock()
        if let last = lastLightweightProbeTime,
            Date().timeIntervalSince(last) < autoSearchCooldownSeconds
        {
            lock.unlock()
            return false
        }
        lastLightweightProbeTime = Date()
        lock.unlock()

        if let auto = probeLightweightAutomaticCarrier() {
            install(bookmark: auto.bookmark, blob: auto.blob, source: auto.source, persist: true)
            return true
        }
        return false
    }

    /// 返回当前已核验载体来源描述（供排障界面展示，仅在实际持有有效 `0x2070` 载体书签时返回非空）。
    public func carrierSourceDescription() -> String? {
        lock.lock()
        if let source = cachedCarrier?.source {
            lock.unlock()
            return source
        }
        lock.unlock()
        if let saved = defaults.data(forKey: Self.bookmarkDefaultsKey),
            let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: saved)
        {
            let source = defaults.string(forKey: Self.sourceNameDefaultsKey) ?? "已保存的本地文件夹"
            install(bookmark: saved, blob: blob, source: source, persist: false)
            return source
        }
        return nil
    }

    /// 保存用户在系统文件夹选择器中选定的目录（只生成系统书签，不读取或修改目录内容）。
    public func savePickedFolderURL(_ url: URL) -> Result<String, WallpaperAccessError> {
        let bm: Data
        switch backend.createBookmark(url, true) {
        case .success(let data):
            bm = data
        case .failure(let err):
            return .failure(err)
        }
        guard let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: bm) else {
            return .failure(
                .ioFailed(
                    stage: "carrier-bookmark",
                    detail: "所选目录不包含 FileProvider 标识，请选择「我的 iPhone」或 iCloud 云盘下的文件夹"
                ))
        }
        let label = url.lastPathComponent.isEmpty ? "本地文件夹" : url.lastPathComponent
        install(bookmark: bm, blob: blob, source: label, persist: true)
        return .success(label)
    }

    public func clearSavedCarrier() {
        lock.lock()
        cachedCarrier = nil
        lastLightweightProbeTime = nil
        lastAutoSearchTime = nil
        lock.unlock()
        defaults.removeObject(forKey: Self.bookmarkDefaultsKey)
        defaults.removeObject(forKey: Self.sourceNameDefaultsKey)
    }

    /// 获取或自动探索载体书签与 `<blob>` 前缀。
    public func resolveCarrier(
        extraScopeSink: ((Int64) -> Void)? = nil
    ) -> (bookmark: Data, blob: String, source: String)? {
        lock.lock()
        if let current = cachedCarrier {
            lock.unlock()
            return current
        }
        lock.unlock()

        if let saved = defaults.data(forKey: Self.bookmarkDefaultsKey),
            let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: saved)
        {
            let source = defaults.string(forKey: Self.sourceNameDefaultsKey) ?? "已保存的本地文件夹"
            install(bookmark: saved, blob: blob, source: source, persist: false)
            return (saved, blob, source)
        } else if defaults.data(forKey: Self.bookmarkDefaultsKey) != nil {
            defaults.removeObject(forKey: Self.bookmarkDefaultsKey)
        }

        lock.lock()
        if let last = lastAutoSearchTime, Date().timeIntervalSince(last) < autoSearchCooldownSeconds {
            lock.unlock()
            return nil
        }
        lastAutoSearchTime = Date()
        lastLightweightProbeTime = Date()
        lock.unlock()

        if let found = discoverAutomaticCarrier(extraScopeSink: extraScopeSink) {
            install(bookmark: found.bookmark, blob: found.blob, source: found.source, persist: true)
            return found
        }
        return nil
    }

    private func install(bookmark: Data, blob: String, source: String, persist: Bool) {
        lock.lock()
        cachedCarrier = (bookmark, blob, source)
        lastLightweightProbeTime = nil
        lastAutoSearchTime = nil
        lock.unlock()
        if persist {
            defaults.set(bookmark, forKey: Self.bookmarkDefaultsKey)
            defaults.set(source, forKey: Self.sourceNameDefaultsKey)
        }
    }

    private func probeLightweightAutomaticCarrier() -> (bookmark: Data, blob: String, source: String)? {
        if let docsURL = backend.documentsDirectoryURL(),
            FileManager.default.fileExists(atPath: docsURL.path),
            case .success(let bm) = backend.createBookmark(docsURL, false),
            let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: bm)
        {
            return (bm, blob, "应用自身 Documents 目录")
        }

        let mobileDocs = backend.mobileDocumentsPath
        for (path, label) in [
            (mobileDocs, "Mobile Documents"),
            (mobileDocs + "/com~apple~CloudDocs", "iCloud Drive"),
        ] {
            guard backend.statInode(path) != nil else { continue }
            if case .success(let bm) = backend.createBookmark(URL(fileURLWithPath: path), false),
                let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: bm)
            {
                return (bm, blob, label)
            }
        }
        return nil
    }

    private func discoverAutomaticCarrier(
        extraScopeSink: ((Int64) -> Void)?
    ) -> (bookmark: Data, blob: String, source: String)? {
        if let light = probeLightweightAutomaticCarrier() {
            return light
        }

        let mobileDocs = backend.mobileDocumentsPath
        if case .success(let docsBM) = backend.createBookmark(URL(fileURLWithPath: mobileDocs), false) {
            let reply = backend.resolveBookmark(docsBM, 4.0)
            if let scope = reply.scope, !scope.isEmpty {
                let h = backend.consumeScope(scope)
                extraScopeSink?(h)
            }
            var candidates = [mobileDocs + "/com~apple~CloudDocs"]
            if let children = try? FileManager.default.contentsOfDirectory(atPath: mobileDocs) {
                for name in children.sorted().prefix(16) where !name.hasPrefix(".") {
                    candidates.append(mobileDocs + "/" + name)
                }
            }
            for candidate in candidates {
                guard backend.statInode(candidate) != nil else { continue }
                if case .success(let bm) = backend.createBookmark(URL(fileURLWithPath: candidate), false),
                    let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: bm)
                {
                    return (bm, blob, "iCloud Drive (\((candidate as NSString).lastPathComponent))")
                }
            }
        }

        let sharedGroups = backend.sharedAppGroupsPath
        if let groups = try? FileManager.default.contentsOfDirectory(atPath: sharedGroups) {
            for group in groups.prefix(24) {
                let fpStorage = sharedGroups + "/" + group + "/File Provider Storage"
                guard backend.statInode(fpStorage) != nil else { continue }
                if case .success(let bm) = backend.createBookmark(URL(fileURLWithPath: fpStorage), false),
                    let blob = Hotd0gBookmarkCodec.extractCarrierBlob(from: bm)
                {
                    return (bm, blob, "File Provider Storage")
                }
            }
        }
        return nil
    }
}

// MARK: - worse_query 跨容器访问提供者（iOS 26.0–27.3 beta 1）

/// 基于 `worse_query`（App Group `Library/Caches` 崩溃安全交换 + `containermanagerd` class-7 令牌）的壁纸访问提供者。
public final class WorseQueryWallpaperProvider: WallpaperAccessProvider, @unchecked Sendable {
    public let route: WallpaperAccessRoute = .worseQuery
    public let enforcesCanonicalContainerRoot: Bool

    private let lock = NSRecursiveLock()
    private let backend: WorseQueryRuntimeBackend
    private let handleLimiter: SandboxHandleLimiter
    private let locator: CarPlayContainerLocator
    private let customLocatorCallbacks: CarPlayContainerLocator.EnvironmentCallbacks?
    private var resolvedGroupCache: (groupID: String, rootPath: String)?
    private var preferredAltFlags: Bool?
    private var lastAutoRepairTime: Date?

    public init(
        locator: CarPlayContainerLocator = CarPlayContainerLocator(),
        backend: WorseQueryRuntimeBackend = .live,
        enforcesCanonicalContainerRoot: Bool = true,
        customLocatorCallbacks: CarPlayContainerLocator.EnvironmentCallbacks? = nil,
        maxHandles: Int = 192
    ) {
        self.locator = locator
        self.backend = backend
        self.enforcesCanonicalContainerRoot = enforcesCanonicalContainerRoot
        self.customLocatorCallbacks = customLocatorCallbacks
        self.handleLimiter = SandboxHandleLimiter(maxPrimaryHandles: maxHandles) { handle in
            backend.releaseHandle(handle)
        }
    }

    /// 当前进程签名实际携带的 App Group 标识列表。
    public func entitledAppGroups() -> [String] {
        backend.entitledAppGroups()
    }

    /// 解析并缓存当前可用的 App Group 标识与真实容器根目录。
    public func resolveActiveAppGroup() -> (groupID: String, rootPath: String)? {
        lock.lock()
        if let cached = resolvedGroupCache {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let groups = backend.entitledAppGroups()
        guard !groups.isEmpty else { return nil }
        let osMajor = backend.osMajorVersion()

        for candidate in groups {
            if let root = backend.resolveAppGroupRoot(candidate) {
                if osMajor >= 26 {
                    _ = WorseQueryCacheSwap.recoverIfNeeded(atLibraryPath: root + "/Library")
                }
                let pair = (candidate, root)
                lock.lock()
                resolvedGroupCache = pair
                lock.unlock()
                return pair
            }
        }
        return nil
    }

    /// 手动修复当前 App Group 下的 `Library/Caches` 交换目录（不删除任何缓存文件）。
    public func resetAccessCache() throws -> [String] {
        guard let active = resolveActiveAppGroup() else {
            throw WallpaperAccessError.ioFailed(
                stage: "worse_query", detail: "当前签名未包含可用的 App Group")
        }
        return try WorseQueryCacheSwap.resetAccessCache(atLibraryPath: active.rootPath + "/Library")
    }

    public func invalidateState() {
        locator.invalidateCache()
        handleLimiter.releaseAll()
        lock.lock()
        preferredAltFlags = nil
        resolvedGroupCache = nil
        lock.unlock()
    }

    /// 为指定绝对目录申请并消费 `worse_query` 沙盒扩展句柄。
    public func grantDirectory(_ rawPath: String) -> Bool {
        let osMajor = backend.osMajorVersion()
        guard osMajor >= 26 else { return false }
        let canonical = Hotd0gBookmarkCodec.canonicalMobilePath(rawPath)
        guard !canonical.isEmpty else { return false }

        if handleLimiter.touch(canonical) && backend.isPathOpenable(canonical) {
            return true
        }
        handleLimiter.invalidate(canonical)

        guard backend.pathExists(canonical) else {
            return false
        }

        guard let group = resolveActiveAppGroup() else { return false }
        let libraryPath = group.rootPath + "/Library"

        lock.lock()
        let altFirst = preferredAltFlags ?? (osMajor == 26)
        lock.unlock()

        for attemptAlt in [altFirst, !altFirst] {
            if let handle = issueOnce(
                groupID: group.groupID,
                libraryPath: libraryPath,
                targetPath: canonical,
                altFlags: attemptAlt
            ) {
                if backend.isPathOpenable(canonical) {
                    handleLimiter.insert(handle, for: canonical)
                    lock.lock()
                    if preferredAltFlags == nil {
                        preferredAltFlags = attemptAlt
                    }
                    lock.unlock()
                    return true
                }
                backend.releaseHandle(handle)
            }
        }
        return false
    }

    private func issueOnce(
        groupID: String,
        libraryPath: String,
        targetPath: String,
        altFlags: Bool
    ) -> Int64? {
        do {
            let handle = try WorseQueryCacheSwap.withSwappedCaches(
                libraryPath: libraryPath,
                targetPath: targetPath
            ) {
                backend.issueToken(groupID, altFlags, true)
            }
            return handle >= 0 ? handle : nil
        } catch is WorseQueryCacheSwap.SwapError {
            lock.lock()
            let canAutoRepair = lastAutoRepairTime.map { Date().timeIntervalSince($0) > 60 } ?? true
            if canAutoRepair { lastAutoRepairTime = Date() }
            lock.unlock()

            if canAutoRepair, (try? WorseQueryCacheSwap.resetAccessCache(atLibraryPath: libraryPath)) != nil {
                let retried = try? WorseQueryCacheSwap.withSwappedCaches(
                    libraryPath: libraryPath,
                    targetPath: targetPath
                ) {
                    backend.issueToken(groupID, altFlags, true)
                }
                if let retried, retried >= 0 {
                    return retried
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - WallpaperAccessProvider

    public func locateCacheDirectory() throws -> String {
        let callbacks = customLocatorCallbacks ?? makeDefaultLocatorCallbacks()
        let resolved = try locator.resolve(using: callbacks)
        grantCacheHierarchy(forContainer: resolved.containerPath, cacheDirectory: resolved.cacheDirectoryPath)
        return resolved.cacheDirectoryPath
    }

    public func cacheDirectoryExists(at directoryPath: String) throws -> Bool {
        _ = try validateAndEnsureDirectoryGrants(forCacheDirectory: directoryPath)
        return try POSIXSafeFileOps.directoryExistsNoFollow(at: directoryPath)
    }

    public func listFileNames(in directoryPath: String) throws -> [String] {
        _ = try validateAndEnsureDirectoryGrants(forCacheDirectory: directoryPath)
        return try POSIXSafeFileOps.listFileNamesNoFollow(in: directoryPath)
    }

    public func readFile(at filePath: String) throws -> Data {
        _ = try validateFilePathAndEnsureGrants(filePath)
        return try POSIXSafeFileOps.readFileNoFollow(at: filePath)
    }

    public func replaceFile(at filePath: String, with data: Data) throws {
        _ = try validateFilePathAndEnsureGrants(filePath)
        try POSIXSafeFileOps.replaceFileNoFollow(at: filePath, with: data)
    }

    public func deleteFile(at filePath: String) throws {
        _ = try validateFilePathAndEnsureGrants(filePath)
        try POSIXSafeFileOps.deleteFileNoFollow(at: filePath)
    }

    public func isFileLocked(at filePath: String) throws -> Bool {
        _ = try validateFilePathAndEnsureGrants(filePath)
        return try POSIXSafeFileOps.isFileImmutable(at: filePath)
    }

    public func setFileLocked(_ locked: Bool, at filePath: String) throws {
        _ = try validateFilePathAndEnsureGrants(filePath)
        try POSIXSafeFileOps.setFileImmutable(locked, at: filePath)
    }

    // MARK: - 内部校验与层级授权

    private func validateAndEnsureDirectoryGrants(forCacheDirectory directoryPath: String) throws -> String {
        if enforcesCanonicalContainerRoot {
            guard WallpaperWhitelist.isAllowedCacheDirectory(directoryPath) else {
                throw WallpaperAccessError.outsideWhitelist(directoryPath)
            }
        } else {
            guard !directoryPath.isEmpty, !directoryPath.contains(".."), !directoryPath.contains("\0") else {
                throw WallpaperAccessError.outsideWhitelist(directoryPath)
            }
        }
        let suffix = "/" + WallpaperWhitelist.cacheRelativePath
        let containerPath =
            directoryPath.hasSuffix(suffix)
            ? String(directoryPath.dropLast(suffix.count))
            : (directoryPath as NSString).deletingLastPathComponent
        grantCacheHierarchy(forContainer: containerPath, cacheDirectory: directoryPath)
        return containerPath
    }

    private func validateFilePathAndEnsureGrants(_ filePath: String) throws -> String {
        let dirPath = (filePath as NSString).deletingLastPathComponent
        guard
            WallpaperWhitelist.isAllowedCacheFile(
                filePath,
                in: dirPath,
                enforceCanonicalContainerRoot: enforcesCanonicalContainerRoot
            )
        else {
            throw WallpaperAccessError.outsideWhitelist(filePath)
        }
        _ = try validateAndEnsureDirectoryGrants(forCacheDirectory: dirPath)
        return dirPath
    }

    private func grantCacheHierarchy(forContainer containerPath: String, cacheDirectory: String) {
        let chain = [
            containerPath,
            containerPath + "/Library",
            containerPath + "/Library/Caches",
            containerPath + "/Library/Caches/MappedImageCache",
            cacheDirectory,
        ]
        for step in chain {
            _ = grantDirectory(step)
        }
    }

    private func makeDefaultLocatorCallbacks() -> CarPlayContainerLocator.EnvironmentCallbacks {
        let backend = self.backend
        return CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { [weak self] path in
                self?.grantDirectory(path) ?? false
            },
            listContainerParent: nil,
            enumerateContainerManager: backend.enumerateContainerManager,
            readContainerIdentifier: backend.readContainerIdentifier,
            fastVolumeScan: backend.fastVolumeScan,
            statDirectoryIdentity: { path in
                CarPlayContainerLocator.defaultStatDirectoryIdentity(path)
            },
            hasWallpaperCacheSubdirectory: { [weak self] containerPath in
                guard let cacheDir = WallpaperWhitelist.cacheDirectory(forContainer: containerPath) else {
                    return false
                }
                self?.grantCacheHierarchy(forContainer: containerPath, cacheDirectory: cacheDir)
                return (try? POSIXSafeFileOps.directoryExistsNoFollow(at: cacheDir)) == true
            },
            readLaunchServicesStore: { [weak self] storePath in
                CarPlayContainerLocator.defaultReadStableStore(at: storePath) { parent in
                    self?.grantDirectory(parent) ?? false
                }
            }
        )
    }
}

// MARK: - hotd0g 跨容器访问提供者（iOS 16–18 与 iOS 26 / 27.3+）

/// 基于 `hotd0g`（`VoiceShortcuts` XPC 书签解析 + `PhotosFileProvider` / `LocalStorage` / 普通书签三级回退）的壁纸访问提供者。
public final class Hotd0gWallpaperProvider: WallpaperAccessProvider, @unchecked Sendable {
    public let route: WallpaperAccessRoute = .hotd0g
    public let enforcesCanonicalContainerRoot: Bool
    public let carrierStore: Hotd0gCarrierStore

    private let lock = NSRecursiveLock()
    private let backend: Hotd0gRuntimeBackend
    private let handleLimiter: SandboxHandleLimiter
    private let locator: CarPlayContainerLocator
    private let customLocatorCallbacks: CarPlayContainerLocator.EnvironmentCallbacks?
    private let failureCooldownSeconds: TimeInterval
    private var knownInodes: [String: UInt64] = [:]
    private var recentFailedPaths: [String: Date] = [:]
    private var lastStatusDetail: String = "尚未探测"

    public init(
        carrierStore: Hotd0gCarrierStore? = nil,
        locator: CarPlayContainerLocator = CarPlayContainerLocator(),
        backend: Hotd0gRuntimeBackend = .live,
        enforcesCanonicalContainerRoot: Bool = true,
        customLocatorCallbacks: CarPlayContainerLocator.EnvironmentCallbacks? = nil,
        failureCooldownSeconds: TimeInterval = 5.0,
        maxHandles: Int = 192
    ) {
        self.backend = backend
        self.carrierStore = carrierStore ?? Hotd0gCarrierStore(backend: backend)
        self.locator = locator
        self.enforcesCanonicalContainerRoot = enforcesCanonicalContainerRoot
        self.customLocatorCallbacks = customLocatorCallbacks
        self.failureCooldownSeconds = max(0, failureCooldownSeconds)
        self.handleLimiter = SandboxHandleLimiter(maxPrimaryHandles: maxHandles) { handle in
            backend.releaseHandle(handle)
        }
    }

    public func statusSummary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lastStatusDetail
    }

    public func signingDiagnostics() -> [String: String] {
        backend.signingDiagnostics()
    }

    public func invalidateState() {
        locator.invalidateCache()
        handleLimiter.releaseAll()
        lock.lock()
        recentFailedPaths.removeAll()
        knownInodes.removeAll()
        lock.unlock()
        backend.resetConnection()
    }

    /// 供「通道与排障」页实测 `hotd0g` 连接与容器父目录读取能力。
    public func testConnectionAndListing(
        targetDirectory: String = "/private/var/mobile/Containers/Data/Application"
    ) -> (ok: Bool, containerCount: Int, detail: String) {
        lock.lock()
        recentFailedPaths.removeAll()
        lock.unlock()

        let conn = backend.connect()
        guard conn.ok else {
            let msg = conn.identityProblem ?? conn.error ?? "无法连接 VoiceShortcuts 服务"
            setStatus(msg)
            return (false, 0, msg)
        }
        if let children = listDirectoryWithGrant(targetDirectory), !children.isEmpty {
            let msg = "已通过 hotd0g 连通并列出 \(children.count) 个应用数据容器"
            setStatus(msg)
            return (true, children.count, msg)
        }
        let msg = statusSummary()
        return (false, 0, msg)
    }

    /// 为指定目录或文件路径申请 `hotd0g` 沙盒扩展令牌（依次尝试 `PhotosFileProvider` → `LocalStorage fid=` → 普通书签）。
    public func grantPath(_ rawPath: String) -> Bool {
        let canonical = Hotd0gBookmarkCodec.canonicalMobilePath(rawPath)
        if enforcesCanonicalContainerRoot {
            guard Hotd0gBookmarkCodec.isReachableByHotd0g(canonical) else { return false }
        } else {
            guard !canonical.isEmpty, !rawPath.contains(".."), !rawPath.contains("\0") else { return false }
        }

        if handleLimiter.touch(canonical) && backend.isPathOpenable(canonical) {
            return true
        }
        handleLimiter.invalidate(canonical)

        if isRecentlyFailed(canonical) {
            return false
        }

        let conn = backend.connect()
        guard conn.ok else {
            noteFailure(canonical)
            setStatus(conn.identityProblem ?? conn.error ?? "VoiceShortcuts XPC 连接失败")
            return false
        }

        var errors: [String] = []
        if let carrier = carrierStore.resolveCarrier(extraScopeSink: { [weak self] h in
            self?.handleLimiter.holdExtra(h)
        }) {
            // 1. PhotosFileProvider 相对路径遍历（最快，无需先 stat 目标路径）
            if let item = Hotd0gBookmarkCodec.photosRelativeItem(forPath: canonical),
                let forged = Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                    carrierBookmark: carrier.bookmark,
                    blob: carrier.blob,
                    provider: Hotd0gBookmarkCodec.photosProviderIdentifier,
                    domain: "",
                    item: item
                )
            {
                if let handle = resolveAndVerify(bookmark: forged, targetPath: canonical, errorSink: &errors)
                {
                    handleLimiter.insert(handle, for: canonical)
                    setStatus("已通过 PhotosFileProvider 授权（载体：\(carrier.source)）")
                    return true
                }
            }

            // 2. LocalStorage fid=<inode> 路由（含自顶向下目录 inode 步进）
            if let ino = resolveInode(forCanonicalPath: canonical, carrier: (carrier.bookmark, carrier.blob)),
                let forged = Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                    carrierBookmark: carrier.bookmark,
                    blob: carrier.blob,
                    provider: Hotd0gBookmarkCodec.localStorageProviderIdentifier,
                    domain: "",
                    item: "fid=\(ino)"
                )
            {
                if let handle = resolveAndVerify(bookmark: forged, targetPath: canonical, errorSink: &errors)
                {
                    handleLimiter.insert(handle, for: canonical)
                    setStatus("已通过 LocalStorage fid=\(ino) 授权")
                    return true
                }
            }
        } else {
            errors.append("缺少 FileProvider 载体")
        }

        // 3. 普通书签直解（iOS 16 / 17 无需任何载体即可直接解析打开）
        switch backend.createBookmark(URL(fileURLWithPath: canonical), false) {
        case .success(let plainBM):
            let stripped = Hotd0gBookmarkCodec.strippingSandboxExtensions(from: plainBM)
            if let handle = resolveAndVerify(bookmark: stripped, targetPath: canonical, errorSink: &errors) {
                handleLimiter.insert(handle, for: canonical)
                setStatus("已通过普通书签直解授权（免载体）")
                return true
            }
        case .failure(let bmErr):
            errors.append("plain(\(bmErr.localizedDescription))")
        }

        noteFailure(canonical)
        setStatus("授权未通过：\(errors.joined(separator: "；"))")
        return false
    }

    public func listDirectoryWithGrant(_ rawPath: String) -> [String]? {
        let canonical = Hotd0gBookmarkCodec.canonicalMobilePath(rawPath)
        if enforcesCanonicalContainerRoot {
            guard Hotd0gBookmarkCodec.isReachableByHotd0g(canonical) else { return nil }
        }
        if !backend.isPathOpenable(canonical) {
            guard grantPath(canonical) else { return nil }
        }
        guard let items = backend.readDirectoryEntriesWithInodes(canonical) else {
            return nil
        }
        return items.map(\.name).sorted().map { canonical + "/" + $0 }
    }

    private func resolveAndVerify(
        bookmark: Data,
        targetPath: String,
        errorSink: inout [String]
    ) -> Int64? {
        let reply = backend.resolveBookmark(bookmark, 8.0)
        if let pScope = reply.promiseScope, !pScope.isEmpty {
            handleLimiter.holdExtra(backend.consumeScope(pScope))
        }
        if let oScope = reply.originalScope, !oScope.isEmpty {
            handleLimiter.holdExtra(backend.consumeScope(oScope))
        }
        guard reply.ok, let scope = reply.scope, !scope.isEmpty else {
            if let err = reply.error, !err.isEmpty {
                errorSink.append(err)
            }
            return nil
        }
        let handle = backend.consumeScope(scope)
        guard handle >= 0 else {
            errorSink.append("令牌消费失败")
            return nil
        }
        guard backend.isPathOpenable(targetPath) else {
            backend.releaseHandle(handle)
            errorSink.append("令牌未打开目标路径")
            return nil
        }
        return handle
    }

    private func resolveInode(
        forCanonicalPath path: String,
        carrier: (bookmark: Data, blob: String)
    ) -> UInt64? {
        if let directIno = backend.statInode(path), directIno != 0 {
            return directIno
        }
        lock.lock()
        if let known = knownInodes[path] {
            lock.unlock()
            return known
        }
        lock.unlock()

        let bootRoot = Hotd0gBookmarkCodec.canonicalMobilePath(backend.mobileRootPath)
        guard path == bootRoot || path.hasPrefix(bootRoot + "/") else { return nil }
        let deadline = Date().addingTimeInterval(6.0)

        var currentInode: UInt64 = 0
        lock.lock()
        let cachedRoot = knownInodes[bootRoot]
        lock.unlock()

        if let cachedRoot {
            currentInode = cachedRoot
        } else if let bootIno = backend.statInode(bootRoot), bootIno != 0 {
            currentInode = bootIno
            lock.lock()
            knownInodes[bootRoot] = bootIno
            lock.unlock()
        } else {
            for candidateIno: UInt64 in 1...512 {
                if Date() >= deadline { return nil }
                guard
                    let forged = Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                        carrierBookmark: carrier.bookmark,
                        blob: carrier.blob,
                        provider: Hotd0gBookmarkCodec.localStorageProviderIdentifier,
                        domain: "",
                        item: "fid=\(candidateIno)")
                else { continue }
                let reply = backend.resolveBookmark(forged, 3.0)
                guard reply.ok, let scope = reply.scope else { continue }
                let h = backend.consumeScope(scope)
                let resolved = Hotd0gBookmarkCodec.canonicalMobilePath(reply.resolvedPath ?? "")
                backend.releaseHandle(h)
                if resolved == bootRoot {
                    currentInode = candidateIno
                    lock.lock()
                    knownInodes[bootRoot] = candidateIno
                    lock.unlock()
                    break
                }
            }
        }
        guard currentInode != 0 else { return nil }

        let rootComponents = (bootRoot as NSString).pathComponents
        let targetComponents = (path as NSString).pathComponents
        guard targetComponents.count >= rootComponents.count else { return nil }

        var currentPath = bootRoot
        for idx in rootComponents.count..<targetComponents.count {
            if Date() >= deadline { return nil }
            let want = targetComponents[idx]
            let nextPath = (currentPath as NSString).appendingPathComponent(want)
            lock.lock()
            let cachedStep = knownInodes[nextPath]
            lock.unlock()
            if let cachedStep {
                currentInode = cachedStep
                currentPath = nextPath
                continue
            }
            if let childIno = backend.statInode(nextPath), childIno != 0 {
                currentInode = childIno
                currentPath = nextPath
                lock.lock()
                knownInodes[nextPath] = childIno
                lock.unlock()
                continue
            }
            guard
                let parentBM = Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                    carrierBookmark: carrier.bookmark,
                    blob: carrier.blob,
                    provider: Hotd0gBookmarkCodec.localStorageProviderIdentifier,
                    domain: "",
                    item: "fid=\(currentInode)")
            else { return nil }
            let reply = backend.resolveBookmark(parentBM, 5.0)
            guard reply.ok, let scope = reply.scope else { return nil }
            let parentHandle = backend.consumeScope(scope)
            defer { backend.releaseHandle(parentHandle) }
            guard let dirItems = backend.readDirectoryEntriesWithInodes(currentPath),
                let matched = dirItems.first(where: { $0.name == want }),
                matched.inode != 0
            else {
                return nil
            }
            currentInode = matched.inode
            currentPath = nextPath
            lock.lock()
            knownInodes[nextPath] = matched.inode
            lock.unlock()
        }
        return currentInode
    }

    // MARK: - WallpaperAccessProvider

    public func locateCacheDirectory() throws -> String {
        let callbacks = customLocatorCallbacks ?? makeDefaultLocatorCallbacks()
        let resolved = try locator.resolve(using: callbacks)
        _ = grantPath(resolved.containerPath)
        _ = grantPath(resolved.cacheDirectoryPath)
        return resolved.cacheDirectoryPath
    }

    public func cacheDirectoryExists(at directoryPath: String) throws -> Bool {
        try ensureCacheDirectoryGranted(directoryPath)
        return try POSIXSafeFileOps.directoryExistsNoFollow(at: directoryPath)
    }

    public func listFileNames(in directoryPath: String) throws -> [String] {
        try ensureCacheDirectoryGranted(directoryPath)
        return try POSIXSafeFileOps.listFileNamesNoFollow(in: directoryPath)
    }

    public func readFile(at filePath: String) throws -> Data {
        try ensureFileGranted(filePath)
        return try POSIXSafeFileOps.readFileNoFollow(at: filePath)
    }

    public func replaceFile(at filePath: String, with data: Data) throws {
        try ensureFileGranted(filePath)
        try POSIXSafeFileOps.replaceFileNoFollow(at: filePath, with: data)
    }

    public func deleteFile(at filePath: String) throws {
        try ensureFileGranted(filePath)
        try POSIXSafeFileOps.deleteFileNoFollow(at: filePath)
    }

    public func isFileLocked(at filePath: String) throws -> Bool {
        try ensureFileGranted(filePath)
        return try POSIXSafeFileOps.isFileImmutable(at: filePath)
    }

    public func setFileLocked(_ locked: Bool, at filePath: String) throws {
        try ensureFileGranted(filePath)
        try POSIXSafeFileOps.setFileImmutable(locked, at: filePath)
    }

    // MARK: - 内部辅助

    private func ensureCacheDirectoryGranted(_ directoryPath: String) throws {
        if enforcesCanonicalContainerRoot {
            guard WallpaperWhitelist.isAllowedCacheDirectory(directoryPath) else {
                throw WallpaperAccessError.outsideWhitelist(directoryPath)
            }
        } else {
            guard !directoryPath.isEmpty, !directoryPath.contains(".."), !directoryPath.contains("\0") else {
                throw WallpaperAccessError.outsideWhitelist(directoryPath)
            }
        }
        let suffix = "/" + WallpaperWhitelist.cacheRelativePath
        let containerPath =
            directoryPath.hasSuffix(suffix)
            ? String(directoryPath.dropLast(suffix.count))
            : (directoryPath as NSString).deletingLastPathComponent
        _ = grantPath(containerPath)
        _ = grantPath(directoryPath)
    }

    private func ensureFileGranted(_ filePath: String) throws {
        let dir = (filePath as NSString).deletingLastPathComponent
        guard
            WallpaperWhitelist.isAllowedCacheFile(
                filePath,
                in: dir,
                enforceCanonicalContainerRoot: enforcesCanonicalContainerRoot
            )
        else {
            throw WallpaperAccessError.outsideWhitelist(filePath)
        }
        try ensureCacheDirectoryGranted(dir)
        _ = grantPath(filePath)
    }

    private func isRecentlyFailed(_ canonical: String) -> Bool {
        guard failureCooldownSeconds > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let at = recentFailedPaths[canonical] else { return false }
        return Date().timeIntervalSince(at) < failureCooldownSeconds
    }

    private func noteFailure(_ canonical: String) {
        guard failureCooldownSeconds > 0 else { return }
        lock.lock()
        if recentFailedPaths.count > 1024 { recentFailedPaths.removeAll() }
        recentFailedPaths[canonical] = Date()
        lock.unlock()
    }

    private func setStatus(_ text: String) {
        lock.lock()
        lastStatusDetail = text
        lock.unlock()
    }

    private func makeDefaultLocatorCallbacks() -> CarPlayContainerLocator.EnvironmentCallbacks {
        let backend = self.backend
        return CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { [weak self] path in
                self?.grantPath(path) ?? false
            },
            listContainerParent: { [weak self] parent in
                self?.listDirectoryWithGrant(parent)
            },
            enumerateContainerManager: backend.enumerateContainerManager,
            readContainerIdentifier: backend.readContainerIdentifier,
            fastVolumeScan: backend.fastVolumeScan,
            statDirectoryIdentity: { path in
                CarPlayContainerLocator.defaultStatDirectoryIdentity(path)
            },
            hasWallpaperCacheSubdirectory: { [weak self] containerPath in
                guard let cacheDir = WallpaperWhitelist.cacheDirectory(forContainer: containerPath) else {
                    return false
                }
                _ = self?.grantPath(containerPath)
                _ = self?.grantPath(cacheDir)
                return (try? POSIXSafeFileOps.directoryExistsNoFollow(at: cacheDir)) == true
            },
            readLaunchServicesStore: { [weak self] storePath in
                CarPlayContainerLocator.defaultReadStableStore(at: storePath) { parent in
                    self?.grantPath(parent) ?? false
                }
            }
        )
    }
}

// MARK: - 默认注册表工厂与运行期环境快照生成

public enum WallpaperRuntimeBootstrap {
    /// 创建默认注册了 `worse_query` 与 `hotd0g` 双通道提供者的注册表。
    public static func makeDefaultRegistry(
        defaults: UserDefaults = .standard
    ) -> WallpaperProviderRegistry {
        let locator = CarPlayContainerLocator(defaults: defaults)
        let carrierStore = Hotd0gCarrierStore(defaults: defaults)
        let worseQuery = WorseQueryWallpaperProvider(locator: locator)
        let hotd0g = Hotd0gWallpaperProvider(carrierStore: carrierStore, locator: locator)
        return WallpaperProviderRegistry(initial: [worseQuery, hotd0g])
    }

    /// 创建包含 6 槽 × 亮/暗（12 张合法 `.cpbitmap`）本地演示夹具的注册表（与正常模式的用户偏好完全隔离）。
    public static let demoDefaultsSuiteName = "org.castlink.wallpaper.demo"

    public static func makeDemoFixtureRegistry(
        in baseDirectory: URL? = nil,
        defaults: UserDefaults? = nil
    ) -> WallpaperProviderRegistry {
        let root =
            baseDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "CastLinkWallpaperDemo", isDirectory: true)
        let cacheDir = root.appendingPathComponent(
            "com.apple.CarPlayApp.wallpaper-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let slotNames = [
            "CARWallpaperAuroraDynamic",
            "CARWallpaperCoastlineDynamic",
            "CARWallpaperDuneDynamic",
            "CARWallpaperHorizonDynamic",
            "CARWallpaperNebulaDynamic",
            "CARWallpaperRibbonDynamic",
        ]
        for (index, slot) in slotNames.enumerated() {
            for (appearance, baseFill) in [("Light", UInt8(0xB8)), ("Dark", UInt8(0x28))] {
                let fileName = "\(slot)-\(appearance).cpbitmap"
                let fileURL = cacheDir.appendingPathComponent(fileName)
                if !FileManager.default.fileExists(atPath: fileURL.path),
                    let sample = try? CPBitmapTemplate.makeValidCPBitmap(
                        width: 480,
                        height: 270,
                        fillByte: baseFill &+ UInt8(index * 9)
                    )
                {
                    try? sample.write(to: fileURL, options: .atomic)
                }
            }
        }
        let direct = DirectPOSIXWallpaperProvider(
            cacheDirectoryPath: cacheDir.path,
            enforcesCanonicalContainerRoot: false
        )
        let demoDefaults = defaults ?? UserDefaults(suiteName: demoDefaultsSuiteName) ?? .standard
        let registry = makeDefaultRegistry(defaults: demoDefaults)
        registry.register(direct)
        return registry
    }

    /// 采集当前设备真实的系统版本、构建号、App Group 签名权限与 FileProvider 载体就绪状态。
    public static func currentEnvironment(
        registry: WallpaperProviderRegistry
    ) -> WallpaperRouteEnvironment {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let version = OSBuildVersion(
            major: os.majorVersion,
            minor: os.minorVersion,
            patch: os.patchVersion,
            build: systemBuildString()
        )
        let routes = registry.registeredRoutes()

        let hasAppGroup: Bool
        if let wq = registry.provider(for: .worseQuery) as? WorseQueryWallpaperProvider {
            hasAppGroup = !wq.entitledAppGroups().isEmpty
        } else {
            #if canImport(Darwin)
            hasAppGroup = !CLKWallpaperEntitledAppGroups().isEmpty
            #else
            hasAppGroup = false
            #endif
        }

        let hasCarrier: Bool
        if let hd = registry.provider(for: .hotd0g) as? Hotd0gWallpaperProvider {
            hasCarrier = hd.carrierStore.hasCarrier()
        } else {
            hasCarrier = false
        }

        return WallpaperRouteEnvironment(
            osVersion: version,
            hasDirectAccess: routes.contains(.direct),
            hasAppGroup: hasAppGroup,
            hasFileProviderCarrier: hasCarrier,
            hasRegisteredWorseQueryProvider: routes.contains(.worseQuery),
            hasRegisteredHotd0gProvider: routes.contains(.hotd0g)
        )
    }

    public static func systemBuildString() -> String? {
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return nil }
        let utf8 = bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: utf8, as: UTF8.self)
        #else
        return nil
        #endif
    }
}

// 本文件中的多级容器定位（containermanagerd 映射 → 直接目录枚举 → LaunchServices CSStore2 → fsgetpath 回退扫描）
// 与目录设备/inode 绑定思路改写自：
// - kolbicz/WQFiles（https://github.com/kolbicz/WQFiles，提交 6ffccb4，GPL-3.0-or-later）的 `WQAccess.m` / `WQLaunchServices.m`；
// - LinkPass888/CarCanvas（https://github.com/LinkPass888/CarCanvas，提交 1378038，GPL-3.0）的 `ContainerResolver.swift` / `CacheAccess.swift`。
// 完整开源声明见仓库根目录 `THIRD_PARTY_NOTICES.md`。

import Foundation

#if canImport(Darwin)
import Darwin
import WallpaperSandboxBridge
#elseif canImport(Glibc)
import Glibc
#endif

/// 已验证的 `com.apple.CarPlayWallpaper` 容器定位器（支持依赖注入在 Linux 单测完整跑通多级检索流水线）。
public final class CarPlayContainerLocator: @unchecked Sendable {
    public struct ResolvedContainer: Equatable, Sendable {
        public let containerPath: String
        public let cacheDirectoryPath: String
        public let discoverySource: String

        public init(containerPath: String, cacheDirectoryPath: String, discoverySource: String) {
            self.containerPath = containerPath
            self.cacheDirectoryPath = cacheDirectoryPath
            self.discoverySource = discoverySource
        }
    }

    public struct EnvironmentCallbacks: Sendable {
        /// 对指定目录申请跨容器访问令牌（成功并可打开返回 `true`）。
        public var grantDirectory: @Sendable (String) -> Bool
        /// 可选的容器父目录直接列举（`hotd0g` 可直接列举 `/private/var/mobile/Containers/Data/...` 子项，无需扫描 inode）。
        public var listContainerParent: (@Sendable (String) -> [String]?)?
        /// 读取 `containermanagerd` 枚举的 `(path, identifier?, hasConflict)` 列表。
        public var enumerateContainerManager:
            @Sendable () -> [(path: String, identifier: String?, hasConflict: Bool)]
        /// 读取单个已授权容器目录的身份标识（`xattr` / `metadata.plist`）。
        public var readContainerIdentifier: @Sendable (String) -> String?
        /// 执行快速有界 `fsgetpath` 扫描。
        public var fastVolumeScan:
            @Sendable (TimeInterval) -> (
                directContainers: [String],
                launchServicesStores: [String],
                candidateContainers: [String]
            )
        /// 检查目录身份 `(device, inode)`（拒绝符号链接与非目录）。
        public var statDirectoryIdentity: @Sendable (String) -> DirectoryIdentity?
        /// 检查给定容器下是否已存在非符号链接的真实壁纸缓存子目录。
        public var hasWallpaperCacheSubdirectory: @Sendable (String) -> Bool
        /// 安全读取 LaunchServices CSStore2 文件数据（两遍 stat 一致性保护）。
        public var readLaunchServicesStore: @Sendable (String) -> Data?

        public init(
            grantDirectory: @escaping @Sendable (String) -> Bool,
            listContainerParent: (@Sendable (String) -> [String]?)? = nil,
            enumerateContainerManager:
                @escaping @Sendable () -> [(path: String, identifier: String?, hasConflict: Bool)],
            readContainerIdentifier: @escaping @Sendable (String) -> String?,
            fastVolumeScan:
                @escaping @Sendable (TimeInterval) -> (
                    directContainers: [String],
                    launchServicesStores: [String],
                    candidateContainers: [String]
                ),
            statDirectoryIdentity: @escaping @Sendable (String) -> DirectoryIdentity?,
            hasWallpaperCacheSubdirectory: @escaping @Sendable (String) -> Bool,
            readLaunchServicesStore: @escaping @Sendable (String) -> Data?
        ) {
            self.grantDirectory = grantDirectory
            self.listContainerParent = listContainerParent
            self.enumerateContainerManager = enumerateContainerManager
            self.readContainerIdentifier = readContainerIdentifier
            self.fastVolumeScan = fastVolumeScan
            self.statDirectoryIdentity = statDirectoryIdentity
            self.hasWallpaperCacheSubdirectory = hasWallpaperCacheSubdirectory
            self.readLaunchServicesStore = readLaunchServicesStore
        }
    }

    public struct DirectoryIdentity: Equatable, Sendable {
        public let device: UInt64
        public let inode: UInt64

        public init(device: UInt64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
    }

    public static let cachedContainerDefaultsKey = "CastLink.Wallpaper.VerifiedContainerPath.v1"
    public static let cachedLSStoreDefaultsKey = "CastLink.Wallpaper.LaunchServicesStorePath.v1"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let scanBudgetSeconds: TimeInterval
    private var verifiedSessionContainer: (resolved: ResolvedContainer, identity: DirectoryIdentity)?

    public init(
        defaults: UserDefaults = .standard,
        scanBudgetSeconds: TimeInterval = 12.0
    ) {
        self.defaults = defaults
        self.scanBudgetSeconds = max(1.0, scanBudgetSeconds)
    }

    public func invalidateCache() {
        lock.lock()
        verifiedSessionContainer = nil
        lock.unlock()
    }

    /// 定位并校验 `com.apple.CarPlayWallpaper` 容器及其固定壁纸缓存目录。
    public func resolve(
        using callbacks: EnvironmentCallbacks,
        forceRefresh: Bool = false
    ) throws -> ResolvedContainer {
        if !forceRefresh {
            lock.lock()
            let current = verifiedSessionContainer
            lock.unlock()
            if let current,
                revalidateBoundContainer(
                    current.resolved.containerPath,
                    expectedIdentity: current.identity,
                    callbacks: callbacks)
            {
                return current.resolved
            }
        }

        let deadline = Date().addingTimeInterval(scanBudgetSeconds)
        var mappedIDs: [String: String] = [:]
        var conflicts = Set<String>()
        var orderedCandidates: [String] = []
        var seenCandidates = Set<String>()

        func registerCandidate(_ rawPath: String, mappedID: String?, conflict: Bool = false) {
            guard let canonical = WallpaperWhitelist.canonicalContainerPath(rawPath) else { return }
            if seenCandidates.insert(canonical).inserted {
                orderedCandidates.append(canonical)
            }
            if conflict {
                conflicts.insert(canonical)
                mappedIDs.removeValue(forKey: canonical)
                return
            }
            guard let mappedID, !mappedID.isEmpty, !conflicts.contains(canonical) else { return }
            if let prev = mappedIDs[canonical], prev != mappedID {
                conflicts.insert(canonical)
                mappedIDs.removeValue(forKey: canonical)
            } else {
                mappedIDs[canonical] = mappedID
            }
        }

        // 第 0 层：优先核验上次持久化的容器路径（毫秒级）
        if let remembered = defaults.string(forKey: Self.cachedContainerDefaultsKey),
            let canonical = WallpaperWhitelist.canonicalContainerPath(remembered),
            let verified = verifyCandidate(
                canonical,
                mappedID: nil,
                allowCacheDirProofWhenIDUnreadable: false,
                source: "cached-container",
                callbacks: callbacks)
        {
            return verified
        }

        // 第 1 层：containermanagerd 枚举映射
        for entry in callbacks.enumerateContainerManager() {
            registerCandidate(entry.path, mappedID: entry.identifier, conflict: entry.hasConflict)
        }
        for path in orderedCandidates where mappedIDs[path] == WallpaperWhitelist.targetContainerIdentifier {
            if let verified = verifyCandidate(
                path,
                mappedID: mappedIDs[path],
                allowCacheDirProofWhenIDUnreadable: false,
                source: "containermanagerd",
                callbacks: callbacks)
            {
                return verified
            }
        }

        // 第 2 层：若支持直接列举容器父目录（hotd0g），先直接扫描真实子目录
        if let listParent = callbacks.listContainerParent {
            let parentRoots = [
                "/private/var/mobile/Containers/Data/Application",
                "/private/var/mobile/Containers/Data/PluginKitPlugin",
                "/private/var/mobile/Containers/Data/InternalDaemon",
            ]
            // 顺手查找 InternalDaemon 下的 LaunchServices CSStore2
            var discoveredStores: [String] = []
            if let rememberedStore = defaults.string(forKey: Self.cachedLSStoreDefaultsKey),
                !rememberedStore.isEmpty
            {
                discoveredStores.append(rememberedStore)
            }

            var directListedContainers: [String] = []
            for parent in parentRoots {
                guard let children = listParent(parent) else { continue }
                for child in children {
                    registerCandidate(child, mappedID: nil)
                    if let canonical = WallpaperWhitelist.canonicalContainerPath(child) {
                        directListedContainers.append(canonical)
                    }
                    if parent.hasSuffix("/InternalDaemon") {
                        let cachesDir = Hotd0gBookmarkCodec.canonicalMobilePath(child) + "/Library/Caches"
                        if let cacheItems = listParent(cachesDir) {
                            for item in cacheItems
                            where item.contains("/com.apple.LaunchServices-") && item.hasSuffix(".csstore") {
                                discoveredStores.append(item)
                            }
                        }
                    }
                }
            }

            // 先用 LaunchServices CSStore2 精确匹配 com.apple.CarPlayWallpaper
            for storePath in discoveredStores {
                if let verified = tryResolveFromLaunchServicesStore(
                    storePath: storePath,
                    mappedIDs: &mappedIDs,
                    conflicts: &conflicts,
                    callbacks: callbacks)
                {
                    return verified
                }
            }

            // 2a. 先对已经包含 com.apple.CarPlayApp.wallpaper-images 子目录的容器做严格正身份核验
            var unidentifiedCacheHits: [String] = []
            for candidate in directListedContainers {
                if let known = mappedIDs[candidate], known != WallpaperWhitelist.targetContainerIdentifier {
                    continue
                }
                if callbacks.hasWallpaperCacheSubdirectory(candidate) {
                    if let verified = verifyCandidate(
                        candidate,
                        mappedID: mappedIDs[candidate],
                        allowCacheDirProofWhenIDUnreadable: false,
                        source: "direct-parent-cache-hit",
                        callbacks: callbacks)
                    {
                        return verified
                    }
                    if mappedIDs[candidate] == nil && !conflicts.contains(candidate) {
                        unidentifiedCacheHits.append(candidate)
                    }
                }
            }

            // 2b. 逐个在预算内探测未知容器的真实身份（确保有可读正身份的容器一定优先胜出）
            for candidate in directListedContainers where mappedIDs[candidate] == nil {
                guard Date() < deadline else { break }
                if let verified = verifyCandidate(
                    candidate,
                    mappedID: nil,
                    allowCacheDirProofWhenIDUnreadable: false,
                    source: "direct-parent-id-probe",
                    callbacks: callbacks)
                {
                    return verified
                }
            }

            // 2c. 仅当全机没有任何正身份可读结果且同名缓存子目录严格唯一（无伪造歧义）时，才放行单候选
            let uniqueUnidentified = Array(Set(unidentifiedCacheHits))
            if uniqueUnidentified.count == 1,
                let verified = verifyCandidate(
                    uniqueUnidentified[0],
                    mappedID: nil,
                    allowCacheDirProofWhenIDUnreadable: true,
                    source: "direct-parent-cache-hit",
                    callbacks: callbacks)
            {
                return verified
            }
        }

        // 第 3 层：已记忆的 LaunchServices CSStore2（worse_query 下无需扫描即可毫秒级命中）
        if let rememberedStore = defaults.string(forKey: Self.cachedLSStoreDefaultsKey),
            !rememberedStore.isEmpty,
            let verified = tryResolveFromLaunchServicesStore(
                storePath: rememberedStore,
                mappedIDs: &mappedIDs,
                conflicts: &conflicts,
                callbacks: callbacks)
        {
            return verified
        }

        // 第 4 层：有界快速反向 fsgetpath 扫描（先解析 .csstore 权威映射排除伪造容器，再核验候选容器）
        let remaining = deadline.timeIntervalSinceNow
        if remaining > 0.2 {
            let scan = callbacks.fastVolumeScan(remaining)

            // 4a. 优先解析扫描过程中发现的 LaunchServices CSStore2，建立全表身份映射与冲突集
            for storePath in scan.launchServicesStores {
                if let verified = tryResolveFromLaunchServicesStore(
                    storePath: storePath,
                    mappedIDs: &mappedIDs,
                    conflicts: &conflicts,
                    callbacks: callbacks)
                {
                    return verified
                }
            }

            // 4b. 对直接命中 wallpaper-images 的容器先做正身份校验
            var unidentifiedDirect: [String] = []
            for rawDirect in scan.directContainers {
                guard let canonical = WallpaperWhitelist.canonicalContainerPath(rawDirect) else { continue }
                if let known = mappedIDs[canonical], known != WallpaperWhitelist.targetContainerIdentifier {
                    continue
                }
                if let verified = verifyCandidate(
                    canonical,
                    mappedID: mappedIDs[canonical],
                    allowCacheDirProofWhenIDUnreadable: false,
                    source: "fsgetpath-direct-cache",
                    callbacks: callbacks)
                {
                    return verified
                }
                if mappedIDs[canonical] == nil && !conflicts.contains(canonical) {
                    unidentifiedDirect.append(canonical)
                }
            }

            // 4c. 在剩余预算内探测扫描到的未知容器根目录正身份
            for rawCandidate in scan.candidateContainers {
                guard Date() < deadline else { break }
                registerCandidate(rawCandidate, mappedID: nil)
                guard let canonical = WallpaperWhitelist.canonicalContainerPath(rawCandidate),
                    mappedIDs[canonical] == nil
                else { continue }
                if let verified = verifyCandidate(
                    canonical,
                    mappedID: nil,
                    allowCacheDirProofWhenIDUnreadable: false,
                    source: "fsgetpath-candidate",
                    callbacks: callbacks)
                {
                    return verified
                }
            }

            // 4d. 兜底：仅当无任何正身份命中且无冲突直接命中容器严格唯一时放行
            let uniqueDirect = Array(Set(unidentifiedDirect)).filter {
                callbacks.hasWallpaperCacheSubdirectory($0)
            }
            if uniqueDirect.count == 1,
                let verified = verifyCandidate(
                    uniqueDirect[0],
                    mappedID: nil,
                    allowCacheDirProofWhenIDUnreadable: true,
                    source: "fsgetpath-direct-cache",
                    callbacks: callbacks)
            {
                return verified
            }
        }

        throw WallpaperAccessError.containerNotFound
    }

    // MARK: - 内部核验

    private func tryResolveFromLaunchServicesStore(
        storePath: String,
        mappedIDs: inout [String: String],
        conflicts: inout Set<String>,
        callbacks: EnvironmentCallbacks
    ) -> ResolvedContainer? {
        guard let storeData = callbacks.readLaunchServicesStore(storePath) else { return nil }
        let map = LaunchServicesStoreParser.parseContainerMap(from: storeData)
        guard !map.isEmpty else { return nil }
        defaults.set(storePath, forKey: Self.cachedLSStoreDefaultsKey)

        for (path, bid) in map {
            if conflicts.contains(path) { continue }
            if let existing = mappedIDs[path], existing != bid {
                conflicts.insert(path)
                mappedIDs.removeValue(forKey: path)
            } else {
                mappedIDs[path] = bid
            }
        }

        for (path, bid) in map
        where bid == WallpaperWhitelist.targetContainerIdentifier && !conflicts.contains(path) {
            if let verified = verifyCandidate(
                path,
                mappedID: bid,
                allowCacheDirProofWhenIDUnreadable: true,
                source: "launchservices-csstore",
                callbacks: callbacks)
            {
                return verified
            }
        }
        return nil
    }

    private func verifyCandidate(
        _ canonicalContainer: String,
        mappedID: String?,
        allowCacheDirProofWhenIDUnreadable: Bool,
        source: String,
        callbacks: EnvironmentCallbacks
    ) -> ResolvedContainer? {
        guard let cacheDir = WallpaperWhitelist.cacheDirectory(forContainer: canonicalContainer),
            WallpaperWhitelist.isAllowedCacheDirectory(cacheDir)
        else {
            return nil
        }

        if let mappedID, mappedID != WallpaperWhitelist.targetContainerIdentifier {
            return nil
        }

        let preIdentity = callbacks.statDirectoryIdentity(canonicalContainer)
        guard callbacks.grantDirectory(canonicalContainer) else {
            return nil
        }
        guard let postIdentity = callbacks.statDirectoryIdentity(canonicalContainer) else {
            return nil
        }
        if let preIdentity, preIdentity != postIdentity {
            return nil
        }

        let observedID = callbacks.readContainerIdentifier(canonicalContainer)
        if let observedID, observedID != WallpaperWhitelist.targetContainerIdentifier {
            return nil
        }

        let effectiveID = observedID ?? mappedID
        let accepted: Bool
        if let effectiveID {
            accepted = WallpaperWhitelist.isAllowedContainer(canonicalContainer, identifier: effectiveID)
        } else if allowCacheDirProofWhenIDUnreadable {
            // 当 xattr 与 0600 metadata.plist 均无法由 mobile 读取时，仅在目标固定缓存目录真实存在且无任何映射冲突时放行。
            _ = callbacks.grantDirectory(cacheDir)
            accepted = callbacks.hasWallpaperCacheSubdirectory(canonicalContainer)
        } else {
            accepted = false
        }

        guard accepted,
            callbacks.statDirectoryIdentity(canonicalContainer) == postIdentity
        else {
            return nil
        }

        let resolved = ResolvedContainer(
            containerPath: canonicalContainer,
            cacheDirectoryPath: cacheDir,
            discoverySource: source
        )
        defaults.set(canonicalContainer, forKey: Self.cachedContainerDefaultsKey)
        lock.lock()
        verifiedSessionContainer = (resolved, postIdentity)
        lock.unlock()
        return resolved
    }

    private func revalidateBoundContainer(
        _ containerPath: String,
        expectedIdentity: DirectoryIdentity,
        callbacks: EnvironmentCallbacks
    ) -> Bool {
        guard callbacks.grantDirectory(containerPath),
            callbacks.statDirectoryIdentity(containerPath) == expectedIdentity
        else {
            return false
        }
        if let observed = callbacks.readContainerIdentifier(containerPath),
            observed != WallpaperWhitelist.targetContainerIdentifier
        {
            return false
        }
        return true
    }

    // MARK: - 默认系统环境回调辅助

    public static func defaultStatDirectoryIdentity(_ path: String) -> DirectoryIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return DirectoryIdentity(
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino)
        )
    }

    public static func defaultReadStableStore(
        at storePath: String,
        grantParent: (String) -> Bool
    ) -> Data? {
        let canonical = Hotd0gBookmarkCodec.canonicalMobilePath(storePath)
        let parent = (canonical as NSString).deletingLastPathComponent
        _ = grantParent(parent)
        _ = grantParent(canonical)

        var before = stat()
        guard lstat(canonical, &before) == 0,
            (before.st_mode & S_IFMT) == S_IFREG,
            before.st_size >= LaunchServicesStoreParser.minStoreBytes,
            before.st_size <= LaunchServicesStoreParser.maxStoreBytes
        else {
            return nil
        }
        guard
            let data = try? POSIXSafeFileOps.readFileNoFollow(
                at: canonical, maxBytes: LaunchServicesStoreParser.maxStoreBytes),
            data.prefix(4) == Data("bdsl".utf8)
        else {
            return nil
        }
        var after = stat()
        guard lstat(canonical, &after) == 0,
            before.st_dev == after.st_dev,
            before.st_ino == after.st_ino,
            before.st_size == after.st_size
        else {
            return nil
        }
        return data
    }
}

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 备份清单单条记录。
public struct WallpaperBackupEntry: Equatable, Hashable, Codable, Sendable {
    public let fileName: String
    public let byteCount: Int
    public let sha256: String
    public let wasLocked: Bool
    public let capturedAt: Date

    public init(
        fileName: String,
        byteCount: Int,
        sha256: String,
        wasLocked: Bool,
        capturedAt: Date = Date()
    ) {
        self.fileName = fileName
        self.byteCount = byteCount
        self.sha256 = sha256
        self.wasLocked = wasLocked
        self.capturedAt = capturedAt
    }
}

public enum WallpaperBackupKind: String, Codable, Sendable {
    /// 首次发现的系统原样备份（永不被后续替换覆盖）。
    case original
    /// 应用修改前的事务快照（用于失败回滚）。
    case preApplySnapshot
    /// 恢复原壁纸前的安全快照（用于恢复失败时回退）。
    case preRestoreSnapshot
}

/// 持久化到 `manifest.json` 的备份清单。
public struct WallpaperBackupManifest: Equatable, Codable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let kind: WallpaperBackupKind
    public let createdAt: Date
    public let entries: [WallpaperBackupEntry]

    public init(
        version: Int = currentVersion,
        kind: WallpaperBackupKind,
        createdAt: Date = Date(),
        entries: [WallpaperBackupEntry]
    ) {
        self.version = version
        self.kind = kind
        self.createdAt = createdAt
        self.entries = entries
    }
}

public enum WallpaperBackupError: Error, Equatable, Sendable, LocalizedError {
    case invalidFileName(String)
    case manifestMissing(String)
    case backupCorrupted(fileName: String, expectedSHA256: String, actualSHA256: String)
    case missingBackupFile(String)
    case invalidCPBitmapStaged(String)
    case lockFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFileName(let name):
            return "非法文件名，已拒绝备份或暂存：\(name)"
        case .manifestMissing(let dir):
            return "缺少备份清单 manifest.json：\(dir)"
        case .backupCorrupted(let name, let expected, let actual):
            return "备份文件 \(name) 校验失败（预期 \(expected.prefix(12))，实际 \(actual.prefix(12))）"
        case .missingBackupFile(let name):
            return "备份目录中缺少文件：\(name)"
        case .invalidCPBitmapStaged(let name):
            return "待应用文件 \(name) 未通过 .cpbitmap 格式签名校验"
        case .lockFailed(let detail):
            return "备份存储锁获取失败：\(detail)"
        }
    }
}

/// 管理子包私有的三类存储区：`originals/`（首次原样）、`snapshots/`（有上限的事务快照）、`staged/`（全有或全无暂存）。
///
/// 并发与持久性契约：
/// - 同一 `rootDirectory` 的多个 `WallpaperBackupStore` 实例（甚至跨进程）通过全局路径递归锁 + `.backup-store.lock` `flock(LOCK_EX)` 严格串行化；
/// - `originals/<fileName>` 一旦首次落盘，任何后续调用（包括 `manifest.json` 丢失或损坏后）绝不覆盖已有原图文件；
/// - `manifest.json` 缺失或损坏时自动从磁盘上通过 `.cpbitmap` 签名核验的原图文件自愈重建清单；
/// - `snapshots/` 自动清理半途失败目录并按 `maxRetainedSnapshots` 淘汰最旧历史副本，避免无限占用存储空间。
public final class WallpaperBackupStore: @unchecked Sendable {
    private final class PathMutexTable: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: NSRecursiveLock] = [:]

        func mutex(for key: String) -> NSRecursiveLock {
            lock.lock()
            defer { lock.unlock() }
            if let existing = map[key] { return existing }
            let created = NSRecursiveLock()
            map[key] = created
            return created
        }
    }

    private static let pathMutexTable = PathMutexTable()

    private static func mutex(for standardizedRootPath: String) -> NSRecursiveLock {
        pathMutexTable.mutex(for: standardizedRootPath)
    }

    public let rootDirectory: URL
    public let maxRetainedSnapshots: Int
    public var originalsDirectory: URL {
        rootDirectory.appendingPathComponent("originals", isDirectory: true)
    }
    public var snapshotsDirectory: URL {
        rootDirectory.appendingPathComponent("snapshots", isDirectory: true)
    }
    public var stagedDirectory: URL {
        rootDirectory.appendingPathComponent("staged", isDirectory: true)
    }

    private let standardizedRootKey: String
    private let fileManager = FileManager.default

    public init(rootDirectory: URL, maxRetainedSnapshots: Int = 2) {
        let standardized = rootDirectory.standardizedFileURL
        self.rootDirectory = standardized
        self.standardizedRootKey = standardized.resolvingSymlinksInPath().path
        self.maxRetainedSnapshots = max(1, maxRetainedSnapshots)
    }

    public func ensureDirectories() throws {
        for dir in [rootDirectory, originalsDirectory, snapshotsDirectory, stagedDirectory] {
            #if canImport(Darwin)
            var target = dir
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? target.setResourceValues(values)
            #else
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            #endif
        }
    }

    // MARK: - 跨实例 + 跨进程目录文件锁

    private func withStoreLock<T>(_ body: () throws -> T) throws -> T {
        let inProcessMutex = Self.mutex(for: standardizedRootKey)
        inProcessMutex.lock()
        defer { inProcessMutex.unlock() }

        try ensureDirectories()
        let lockPath = rootDirectory.appendingPathComponent(".backup-store.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw WallpaperBackupError.lockFailed(String(cString: strerror(errno)))
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw WallpaperBackupError.lockFailed(String(cString: strerror(errno)))
        }
        return try body()
    }

    // MARK: - 首次原样备份（永不覆盖 + 清单自愈）

    /// 若 `originals/` 中尚无该白名单文件的原图，则持久化保存并更新 `manifest.json`；
    /// 若磁盘上已存在同名原图文件（即便 `manifest.json` 丢失或损坏），绝不覆盖磁盘文件，而是修复清单并返回 `false`。
    @discardableResult
    public func recordOriginalIfMissing(
        fileName: String,
        data: Data,
        wasLocked: Bool
    ) throws -> Bool {
        guard WallpaperWhitelist.parseFileName(fileName) != nil else {
            throw WallpaperBackupError.invalidFileName(fileName)
        }
        return try withStoreLock {
            var entries = reconcileOriginalsLocked()
            let fileURL = originalsDirectory.appendingPathComponent(fileName)

            var st = stat()
            if lstat(fileURL.path, &st) == 0 {
                // 磁盘上已有首次原图：严禁覆盖！若合法则确保其存在于清单中，若损坏则报错阻止污染。
                guard (st.st_mode & S_IFMT) == S_IFREG,
                    let onDisk = try? POSIXSafeFileOps.readFileNoFollow(at: fileURL.path),
                    CPBitmapTemplate.hasCPBitmapSignature(onDisk)
                else {
                    throw WallpaperBackupError.backupCorrupted(
                        fileName: fileName, expectedSHA256: "valid-cpbitmap", actualSHA256: "corrupt-on-disk")
                }
                let onDiskHash = WallpaperSHA256.hexDigest(of: onDisk)
                if let existingEntry = entries.first(where: { $0.fileName == fileName }) {
                    guard existingEntry.sha256 == onDiskHash, existingEntry.byteCount == onDisk.count else {
                        throw WallpaperBackupError.backupCorrupted(
                            fileName: fileName, expectedSHA256: existingEntry.sha256, actualSHA256: onDiskHash
                        )
                    }
                    return false
                }
                // 清单曾丢失但磁盘原图完好：采纳磁盘原图补回清单，不写新数据
                entries.append(
                    WallpaperBackupEntry(
                        fileName: fileName,
                        byteCount: onDisk.count,
                        sha256: onDiskHash,
                        wasLocked: wasLocked
                    )
                )
                entries.sort { $0.fileName < $1.fileName }
                try writeManifestUnlocked(
                    WallpaperBackupManifest(kind: .original, entries: entries),
                    in: originalsDirectory
                )
                return false
            }

            let expectedHash = WallpaperSHA256.hexDigest(of: data)
            try POSIXSafeFileOps.replaceFileNoFollow(at: fileURL.path, with: data)
            let readBack = try POSIXSafeFileOps.readFileNoFollow(at: fileURL.path)
            let actualHash = WallpaperSHA256.hexDigest(of: readBack)
            guard actualHash == expectedHash else {
                try? POSIXSafeFileOps.deleteFileNoFollow(at: fileURL.path)
                throw WallpaperBackupError.backupCorrupted(
                    fileName: fileName, expectedSHA256: expectedHash, actualSHA256: actualHash)
            }

            entries.removeAll { $0.fileName == fileName }
            entries.append(
                WallpaperBackupEntry(
                    fileName: fileName,
                    byteCount: data.count,
                    sha256: expectedHash,
                    wasLocked: wasLocked
                )
            )
            entries.sort { $0.fileName < $1.fileName }
            try writeManifestUnlocked(
                WallpaperBackupManifest(kind: .original, entries: entries),
                in: originalsDirectory
            )
            return true
        }
    }

    /// 返回当前实际存在且通过 SHA-256 与 `.cpbitmap` 签名核验的可恢复原图条目（界面计数与实际可恢复数量严格相等）。
    public func listVerifiedOriginals() -> [WallpaperBackupEntry] {
        (try? withStoreLock {
            let entries = reconcileOriginalsLocked()
            return entries.filter { entry in
                let path = originalsDirectory.appendingPathComponent(entry.fileName).path
                guard let data = try? POSIXSafeFileOps.readFileNoFollow(at: path),
                    data.count == entry.byteCount,
                    CPBitmapTemplate.hasCPBitmapSignature(data),
                    WallpaperSHA256.hexDigest(of: data) == entry.sha256
                else {
                    return false
                }
                return true
            }
        }) ?? []
    }

    /// 兼容旧接口：返回经过核验的可恢复原图条目。
    public func listOriginals() -> [WallpaperBackupEntry] {
        listVerifiedOriginals()
    }

    /// 返回 `originals/` 下已存在但未通过 `.cpbitmap` 签名或 SHA-256 完整性核验的损坏备份文件名列表。
    public func corruptedOriginalFileNames() -> [String] {
        (try? withStoreLock {
            let entries = reconcileOriginalsLocked()
            var corrupted = Set<String>()
            for entry in entries {
                let path = originalsDirectory.appendingPathComponent(entry.fileName).path
                guard let data = try? POSIXSafeFileOps.readFileNoFollow(at: path),
                    data.count == entry.byteCount,
                    CPBitmapTemplate.hasCPBitmapSignature(data),
                    WallpaperSHA256.hexDigest(of: data) == entry.sha256
                else {
                    if fileManager.fileExists(atPath: path) {
                        corrupted.insert(entry.fileName)
                    }
                    continue
                }
            }
            let diskItems = (try? fileManager.contentsOfDirectory(atPath: originalsDirectory.path)) ?? []
            for name in diskItems where name != "manifest.json" && !name.hasPrefix(".") {
                guard WallpaperWhitelist.parseFileName(name) != nil else { continue }
                let path = originalsDirectory.appendingPathComponent(name).path
                guard let data = try? POSIXSafeFileOps.readFileNoFollow(at: path),
                    CPBitmapTemplate.hasCPBitmapSignature(data)
                else {
                    corrupted.insert(name)
                    continue
                }
            }
            return corrupted.sorted()
        }) ?? []
    }

    /// 核验并读出 `originals/` 中指定文件列表的原样字节数据。
    public func loadVerifiedOriginals(fileNames: [String]? = nil) throws -> [(WallpaperBackupEntry, Data)] {
        try withStoreLock {
            let reconciled = reconcileOriginalsLocked()
            if reconciled.isEmpty, !fileManager.fileExists(atPath: manifestURL(in: originalsDirectory).path) {
                throw WallpaperBackupError.manifestMissing(originalsDirectory.path)
            }
            let manifest = try loadManifestUnlocked(in: originalsDirectory)
            let targetEntries: [WallpaperBackupEntry]
            if let fileNames {
                let wanted = Set(fileNames)
                targetEntries = manifest.entries.filter { wanted.contains($0.fileName) }
                for name in fileNames where !targetEntries.contains(where: { $0.fileName == name }) {
                    throw WallpaperBackupError.missingBackupFile(name)
                }
            } else {
                // 未指定具体文件名时，仅加载经核验可恢复的条目（若全部损坏则由 verifyAndReadEntries 抛出明细错误）
                let verifiedNames = Set(
                    manifest.entries.compactMap { entry -> String? in
                        let path = originalsDirectory.appendingPathComponent(entry.fileName).path
                        guard let d = try? POSIXSafeFileOps.readFileNoFollow(at: path),
                            d.count == entry.byteCount,
                            CPBitmapTemplate.hasCPBitmapSignature(d),
                            WallpaperSHA256.hexDigest(of: d) == entry.sha256
                        else { return nil }
                        return entry.fileName
                    }
                )
                targetEntries =
                    verifiedNames.isEmpty
                    ? manifest.entries
                    : manifest.entries.filter { verifiedNames.contains($0.fileName) }
            }
            return try verifyAndReadEntries(targetEntries, in: originalsDirectory)
        }
    }

    /// 当 `originals/manifest.json` 缺失或损坏时，从磁盘上已存在的合法白名单 `.cpbitmap` 原图自愈重建清单；
    /// 当清单可读时，保留清单中所有记录，并补入磁盘上存在但清单漏记的合法原图文件。
    @discardableResult
    private func reconcileOriginalsLocked() -> [WallpaperBackupEntry] {
        let existingManifest = try? loadManifestUnlocked(in: originalsDirectory)
        var byName: [String: WallpaperBackupEntry] = [:]
        if let existingManifest {
            for entry in existingManifest.entries {
                byName[entry.fileName] = entry
            }
        }

        var needsRewrite = (existingManifest == nil)
        let diskItems = (try? fileManager.contentsOfDirectory(atPath: originalsDirectory.path)) ?? []
        for name in diskItems.sorted() {
            guard name != "manifest.json",
                !name.hasPrefix("."),
                WallpaperWhitelist.parseFileName(name) != nil
            else { continue }

            if byName[name] != nil { continue }
            let fullPath = originalsDirectory.appendingPathComponent(name).path
            guard let data = try? POSIXSafeFileOps.readFileNoFollow(at: fullPath),
                CPBitmapTemplate.hasCPBitmapSignature(data)
            else {
                continue
            }
            let digest = WallpaperSHA256.hexDigest(of: data)
            byName[name] = WallpaperBackupEntry(
                fileName: name,
                byteCount: data.count,
                sha256: digest,
                wasLocked: false
            )
            needsRewrite = true
        }

        let merged = byName.values.sorted { $0.fileName < $1.fileName }
        if needsRewrite && !merged.isEmpty {
            try? writeManifestUnlocked(
                WallpaperBackupManifest(kind: .original, entries: merged),
                in: originalsDirectory
            )
        }
        return merged
    }

    // MARK: - 事务快照（操作前落盘 + 失败自动清除半成品 + 历史数量上限）

    /// 将当前目标文件完整备份到新的事务快照目录，逐个读回核对 SHA-256 并持久化 `manifest.json`。
    /// 若中途失败则自动删除半份快照目录；完成后自动清理超出 `maxRetainedSnapshots` 的旧快照。
    public func createSnapshot(
        kind: WallpaperBackupKind,
        files: [(fileName: String, data: Data, wasLocked: Bool)]
    ) throws -> (directory: URL, manifest: WallpaperBackupManifest) {
        try withStoreLock {
            let snapshotID = "\(kind.rawValue)-\(UUID().uuidString.lowercased())"
            let dir = snapshotsDirectory.appendingPathComponent(snapshotID, isDirectory: true)
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

            do {
                var entries: [WallpaperBackupEntry] = []
                entries.reserveCapacity(files.count)
                for item in files {
                    guard WallpaperWhitelist.parseFileName(item.fileName) != nil else {
                        throw WallpaperBackupError.invalidFileName(item.fileName)
                    }
                    let expectedHash = WallpaperSHA256.hexDigest(of: item.data)
                    let destURL = dir.appendingPathComponent(item.fileName)
                    try POSIXSafeFileOps.replaceFileNoFollow(at: destURL.path, with: item.data)
                    let readBack = try POSIXSafeFileOps.readFileNoFollow(at: destURL.path)
                    let actualHash = WallpaperSHA256.hexDigest(of: readBack)
                    guard actualHash == expectedHash else {
                        throw WallpaperBackupError.backupCorrupted(
                            fileName: item.fileName, expectedSHA256: expectedHash, actualSHA256: actualHash)
                    }
                    entries.append(
                        WallpaperBackupEntry(
                            fileName: item.fileName,
                            byteCount: item.data.count,
                            sha256: expectedHash,
                            wasLocked: item.wasLocked
                        )
                    )
                }
                entries.sort { $0.fileName < $1.fileName }
                let manifest = WallpaperBackupManifest(kind: kind, entries: entries)
                try writeManifestUnlocked(manifest, in: dir)
                pruneSnapshotsUnlocked(keepingLatest: maxRetainedSnapshots, excluding: dir)
                return (dir, manifest)
            } catch {
                try? fileManager.removeItem(at: dir)
                throw error
            }
        }
    }

    /// 校验并读出某个事务快照目录中的全部文件，供回滚使用。
    public func loadVerifiedSnapshot(in directory: URL) throws -> [(WallpaperBackupEntry, Data)] {
        try withStoreLock {
            let manifest = try loadManifestUnlocked(in: directory)
            return try verifyAndReadEntries(manifest.entries, in: directory)
        }
    }

    /// 清理无清单的半份残留快照以及超出上限的历史快照目录。
    public func pruneSnapshots(keepingLatest keepCount: Int? = nil, excluding activeDirectory: URL? = nil) {
        _ = try? withStoreLock {
            pruneSnapshotsUnlocked(
                keepingLatest: keepCount ?? maxRetainedSnapshots,
                excluding: activeDirectory
            )
        }
    }

    public func snapshotDirectoryCount() -> Int {
        (try? withStoreLock {
            let items =
                (try? fileManager.contentsOfDirectory(
                    at: snapshotsDirectory,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
            return items.count
        }) ?? 0
    }

    private func pruneSnapshotsUnlocked(keepingLatest keepCount: Int, excluding activeDirectory: URL?) {
        let cap = max(0, keepCount)
        let activePath = activeDirectory?.standardizedFileURL.path
        guard
            let children = try? fileManager.contentsOfDirectory(
                at: snapshotsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return
        }

        var validSnapshots: [(url: URL, createdAt: Date)] = []
        for url in children {
            let stdPath = url.standardizedFileURL.path
            if stdPath == activePath { continue }
            guard let manifest = try? loadManifestUnlocked(in: url) else {
                // 没有合法 manifest.json 的半份残留目录立即清理
                try? fileManager.removeItem(at: url)
                continue
            }
            validSnapshots.append((url, manifest.createdAt))
        }

        // 若 activeDirectory 自身也占用 1 个保留名额，其余保留 cap - 1（当 cap >= 1 且有 active 时至少留 active + cap-1）
        let allowedOthers = (activePath != nil && cap > 0) ? (cap - 1) : cap
        validSnapshots.sort { $0.createdAt > $1.createdAt }
        if validSnapshots.count > allowedOthers {
            for stale in validSnapshots.dropFirst(allowedOthers) {
                try? fileManager.removeItem(at: stale.url)
            }
        }
    }

    // MARK: - 本地暂存（单张与全有或全无原子批量暂存）

    /// 将单张编码完成的 `.cpbitmap` 写入本地暂存区。
    public func stageReplacement(fileName: String, data: Data) throws -> String {
        try stageReplacementsAtomically([(fileName: fileName, data: data)])
        return WallpaperSHA256.hexDigest(of: data)
    }

    /// 全有或全无原子批量暂存：任一条校验或写盘失败时，整批无损回滚至本次调用前的暂存状态，绝不留下半批新图。
    public func stageReplacementsAtomically(_ items: [(fileName: String, data: Data)]) throws {
        guard !items.isEmpty else { return }
        for item in items {
            guard WallpaperWhitelist.parseFileName(item.fileName) != nil else {
                throw WallpaperBackupError.invalidFileName(item.fileName)
            }
            guard CPBitmapTemplate.hasCPBitmapSignature(item.data) else {
                throw WallpaperBackupError.invalidCPBitmapStaged(item.fileName)
            }
        }

        try withStoreLock {
            var previousByFile: [String: Data?] = [:]
            for item in items where previousByFile[item.fileName] == nil {
                let path = stagedDirectory.appendingPathComponent(item.fileName).path
                if fileManager.fileExists(atPath: path),
                    let old = try? POSIXSafeFileOps.readFileNoFollow(at: path)
                {
                    previousByFile[item.fileName] = .some(old)
                } else {
                    previousByFile[item.fileName] = .some(nil)
                }
            }

            do {
                for item in items {
                    let path = stagedDirectory.appendingPathComponent(item.fileName).path
                    try POSIXSafeFileOps.replaceFileNoFollow(at: path, with: item.data)
                }
            } catch {
                // 回滚整批暂存至调用前状态
                for (name, maybeOld) in previousByFile {
                    let path = stagedDirectory.appendingPathComponent(name).path
                    if let oldData = maybeOld {
                        try? POSIXSafeFileOps.replaceFileNoFollow(at: path, with: oldData)
                    } else {
                        try? POSIXSafeFileOps.deleteFileNoFollow(at: path)
                    }
                }
                throw error
            }
        }
    }

    public func stagedFileNames() -> [String] {
        (try? withStoreLock {
            guard let names = try? fileManager.contentsOfDirectory(atPath: stagedDirectory.path) else {
                return [String]()
            }
            return names.filter { WallpaperWhitelist.parseFileName($0) != nil }.sorted()
        }) ?? []
    }

    public func readStagedData(fileName: String) throws -> Data {
        guard WallpaperWhitelist.parseFileName(fileName) != nil else {
            throw WallpaperBackupError.invalidFileName(fileName)
        }
        return try withStoreLock {
            let path = stagedDirectory.appendingPathComponent(fileName).path
            let data = try POSIXSafeFileOps.readFileNoFollow(at: path)
            guard CPBitmapTemplate.hasCPBitmapSignature(data) else {
                throw WallpaperBackupError.invalidCPBitmapStaged(fileName)
            }
            return data
        }
    }

    public func removeStaged(fileName: String) {
        guard WallpaperWhitelist.parseFileName(fileName) != nil else { return }
        _ = try? withStoreLock {
            let path = stagedDirectory.appendingPathComponent(fileName).path
            try? POSIXSafeFileOps.deleteFileNoFollow(at: path)
        }
    }

    public func clearAllStaged() {
        _ = try? withStoreLock {
            let names = (try? fileManager.contentsOfDirectory(atPath: stagedDirectory.path)) ?? []
            for name in names where WallpaperWhitelist.parseFileName(name) != nil {
                let path = stagedDirectory.appendingPathComponent(name).path
                try? POSIXSafeFileOps.deleteFileNoFollow(at: path)
            }
        }
    }

    // MARK: - Private helpers

    private func manifestURL(in directory: URL) -> URL {
        directory.appendingPathComponent("manifest.json")
    }

    private func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    private func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    private func writeManifestUnlocked(_ manifest: WallpaperBackupManifest, in directory: URL) throws {
        let data = try makeEncoder().encode(manifest)
        let path = manifestURL(in: directory).path
        try POSIXSafeFileOps.replaceFileNoFollow(at: path, with: data)
    }

    public func loadManifest(in directory: URL) throws -> WallpaperBackupManifest {
        try withStoreLock {
            try loadManifestUnlocked(in: directory)
        }
    }

    private func loadManifestUnlocked(in directory: URL) throws -> WallpaperBackupManifest {
        let url = manifestURL(in: directory)
        guard fileManager.fileExists(atPath: url.path) else {
            throw WallpaperBackupError.manifestMissing(directory.path)
        }
        let data = try POSIXSafeFileOps.readFileNoFollow(at: url.path)
        return try makeDecoder().decode(WallpaperBackupManifest.self, from: data)
    }

    private func verifyAndReadEntries(
        _ entries: [WallpaperBackupEntry],
        in directory: URL
    ) throws -> [(WallpaperBackupEntry, Data)] {
        var result: [(WallpaperBackupEntry, Data)] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            let filePath = directory.appendingPathComponent(entry.fileName).path
            guard fileManager.fileExists(atPath: filePath) else {
                throw WallpaperBackupError.missingBackupFile(entry.fileName)
            }
            let data = try POSIXSafeFileOps.readFileNoFollow(at: filePath)
            let actualHash = WallpaperSHA256.hexDigest(of: data)
            guard actualHash == entry.sha256, data.count == entry.byteCount else {
                throw WallpaperBackupError.backupCorrupted(
                    fileName: entry.fileName,
                    expectedSHA256: entry.sha256,
                    actualSHA256: actualHash
                )
            }
            result.append((entry, data))
        }
        return result
    }
}

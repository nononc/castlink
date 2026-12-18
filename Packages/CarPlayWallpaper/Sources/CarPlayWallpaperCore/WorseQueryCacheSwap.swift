// 本文件中的 App Group `Library/Caches` 幂等持久化标记交换、异常中断恢复与隔离修复逻辑改写自：
// - kolbicz/WQFiles（https://github.com/kolbicz/WQFiles，提交 6ffccb4，GPL-3.0-or-later）的 `WQAccessSafety.h`。
// 完整开源声明见仓库根目录 `THIRD_PARTY_NOTICES.md`。

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `worse_query` 的崩溃安全 App Group `Library/Caches` 符号链接交换器（POSIX 实现，Linux 与 Apple 平台同测）。
///
/// 核心安全契约：
/// 1. 打开 `<AppGroup>/Library` 时严格带 `O_NOFOLLOW`，绝不跟随符号链接；
/// 2. 通过 `.wq-caches-lock` 文件加 `flock(LOCK_EX | LOCK_NB)` 跨进程互斥；
/// 3. 在把原 `Caches` 重命名为 `.wq-caches-preserved` 前，先原子落盘 `.wq-caches-swap.plist`（记录 `Device`、`Inode`、`Target`）；
/// 4. 查询结束后立即在 `defer` 中核验符号链接指向并无损还原原 `Caches` 目录，绝不删除原有缓存内容。
public enum WorseQueryCacheSwap: Sendable {
    public static let markerFileName = ".wq-caches-swap.plist"
    public static let markerTempFileName = ".wq-caches-swap.plist.tmp"
    public static let preservedCachesName = ".wq-caches-preserved"
    public static let lockFileName = ".wq-caches-lock"

    public enum SwapError: Error, Equatable, Sendable, LocalizedError {
        case invalidLibraryPath(String)
        case lockBusyOrMalformed(String)
        case swapSetupFailed(String)
        case recoveryFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidLibraryPath(let detail):
                return "App Group Library 目录不可用：\(detail)"
            case .lockBusyOrMalformed(let detail):
                return "App Group 缓存交换锁不可用：\(detail)"
            case .swapSetupFailed(let detail):
                return "App Group Caches 符号链接交换准备失败：\(detail)"
            case .recoveryFailed(let detail):
                return "App Group Caches 交换目录恢复失败（已保留原缓存内容）：\(detail)"
            }
        }
    }

    private struct MarkerRecord: Codable, Equatable {
        let Format: Int
        let Device: Int64
        let Inode: UInt64
        let Target: String
    }

    /// 在受保护的 `Library/Caches -> targetPath` 临时交换窗口内执行 `operation`，并在退出前无条件恢复。
    public static func withSwappedCaches<T>(
        libraryPath: String,
        targetPath: String,
        operation: () throws -> T
    ) throws -> T {
        guard !libraryPath.isEmpty, !targetPath.isEmpty,
            !libraryPath.contains("\0"), !targetPath.contains("\0")
        else {
            throw SwapError.invalidLibraryPath("路径为空或含非法字节")
        }

        try FileManager.default.createDirectory(
            atPath: libraryPath, withIntermediateDirectories: true)

        let libFD = openDirectoryNoFollow(libraryPath)
        guard libFD >= 0 else {
            throw SwapError.invalidLibraryPath(errnoText())
        }
        defer { close(libFD) }

        let lockFD = openRegularAt(libFD, name: lockFileName, flags: O_RDWR | O_CREAT, mode: 0o600)
        guard lockFD >= 0 else {
            throw SwapError.lockBusyOrMalformed(errnoText())
        }
        defer { close(lockFD) }

        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw SwapError.lockBusyOrMalformed(errnoText())
        }

        try beginSwapLocked(libraryFD: libFD, targetPath: targetPath)
        let result: Result<T, Error>
        do {
            result = .success(try operation())
        } catch {
            result = .failure(error)
        }

        try recoverLocked(libraryFD: libFD)
        return try result.get()
    }

    /// 启动时轻量自检：仅当存在上次遗留的交换标记或 `.wq-caches-preserved` 时才加锁执行恢复。
    @discardableResult
    public static func recoverIfNeeded(atLibraryPath libraryPath: String) -> Bool {
        let libFD = openDirectoryNoFollow(libraryPath)
        if libFD < 0 {
            return errno == ENOENT
        }
        defer { close(libFD) }

        var st = stat()
        let hasMarker = fstatat(libFD, markerFileName, &st, AT_SYMLINK_NOFOLLOW) == 0
        let markerErr = hasMarker ? 0 : errno
        let hasSaved = fstatat(libFD, preservedCachesName, &st, AT_SYMLINK_NOFOLLOW) == 0
        let savedErr = hasSaved ? 0 : errno
        if (!hasMarker && markerErr != ENOENT) || (!hasSaved && savedErr != ENOENT) {
            return false
        }
        if !hasMarker && !hasSaved {
            return true
        }

        let lockFD = openRegularAt(libFD, name: lockFileName, flags: O_RDWR | O_CREAT, mode: 0o600)
        guard lockFD >= 0 else { return false }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return false }
        return (try? recoverLocked(libraryFD: libFD)) != nil
    }

    /// 手动/自动修复（「通道与排障 → 修复缓存交换目录」）：
    /// 不删除任何用户目录内容，将异常残留符号链接移除并恢复 `.wq-caches-preserved` 为正常 `Caches` 文件夹。
    public static func resetAccessCache(atLibraryPath libraryPath: String) throws -> [String] {
        try FileManager.default.createDirectory(
            atPath: libraryPath, withIntermediateDirectories: true)

        let libFD = openDirectoryNoFollow(libraryPath)
        guard libFD >= 0 else {
            throw SwapError.invalidLibraryPath(errnoText())
        }
        defer { close(libFD) }

        var actions: [String] = []
        let lockFD = try openLockForRepair(libraryFD: libFD, actions: &actions)
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw SwapError.lockBusyOrMalformed(errnoText())
        }

        if unlinkat(libFD, markerTempFileName, 0) == 0 {
            actions.append("清理临时标记文件")
        }

        var st = stat()
        if fstatat(libFD, "Caches", &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                guard unlinkat(libFD, "Caches", 0) == 0 else {
                    throw SwapError.recoveryFailed("移除残留符号链接失败：\(errnoText())")
                }
                actions.append("移除残留 Caches 符号链接")
            } else if mode != S_IFDIR {
                let quarantine = ".wq-caches-reset-\(UUID().uuidString)"
                guard renameExclusive(in: libFD, from: "Caches", to: quarantine) else {
                    throw SwapError.recoveryFailed("隔离异常 Caches 条目失败：\(errnoText())")
                }
                actions.append("隔离非目录 Caches 至 \(quarantine)")
            }
        } else if errno != ENOENT {
            throw SwapError.recoveryFailed(errnoText())
        }

        if fstatat(libFD, preservedCachesName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            var checkCaches = stat()
            let cachesAbsent =
                fstatat(libFD, "Caches", &checkCaches, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
            if cachesAbsent {
                guard renameExclusive(in: libFD, from: preservedCachesName, to: "Caches") else {
                    throw SwapError.recoveryFailed("还原原 Caches 目录失败：\(errnoText())")
                }
                actions.append("还原保留的原 Caches 目录")
            } else {
                let aside = ".wq-caches-reset-\(UUID().uuidString)"
                guard renameExclusive(in: libFD, from: preservedCachesName, to: aside) else {
                    throw SwapError.recoveryFailed("转移保留目录失败：\(errnoText())")
                }
                actions.append("保留目录已另存为 \(aside)")
            }
        } else if errno != ENOENT {
            throw SwapError.recoveryFailed(errnoText())
        }

        if unlinkat(libFD, markerFileName, 0) == 0 {
            actions.append("移除交换标记")
        } else if errno != ENOENT {
            throw SwapError.recoveryFailed(errnoText())
        }

        if fstatat(libFD, "Caches", &st, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT, mkdirat(libFD, "Caches", 0o755) == 0 else {
                throw SwapError.recoveryFailed("重建 Caches 目录失败：\(errnoText())")
            }
            actions.append("新建干净的 Caches 目录")
        } else if (st.st_mode & S_IFMT) != S_IFDIR {
            throw SwapError.recoveryFailed("Caches 当前仍非普通目录")
        }

        _ = fsync(libFD)
        if actions.isEmpty {
            actions.append("目录状态正常，无需修复")
        }
        return actions
    }

    // MARK: - 内部加锁交换与恢复

    private static func beginSwapLocked(libraryFD: Int32, targetPath: String) throws {
        try recoverLocked(libraryFD: libraryFD)

        var st = stat()
        if fstatat(libraryFD, "Caches", &st, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT,
                mkdirat(libraryFD, "Caches", 0o755) == 0,
                fstatat(libraryFD, "Caches", &st, AT_SYMLINK_NOFOLLOW) == 0
            else {
                throw SwapError.swapSetupFailed("创建 Caches 初始目录失败：\(errnoText())")
            }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw SwapError.swapSetupFailed("Caches 不是普通文件夹（可能残留外部符号链接）")
        }

        let record = MarkerRecord(
            Format: 1,
            Device: Int64(st.st_dev),
            Inode: UInt64(st.st_ino),
            Target: targetPath
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let markerBytes = try encoder.encode(record)

        _ = unlinkat(libraryFD, markerTempFileName, 0)
        let tmpFD = openRegularAt(
            libraryFD, name: markerTempFileName, flags: O_WRONLY | O_CREAT | O_EXCL, mode: 0o600)
        guard tmpFD >= 0 else {
            throw SwapError.swapSetupFailed("无法创建临时标记文件：\(errnoText())")
        }
        let wroteOK = writeAllAndSync(fd: tmpFD, data: markerBytes)
        let closedOK = close(tmpFD) == 0
        guard wroteOK && closedOK else {
            _ = unlinkat(libraryFD, markerTempFileName, 0)
            throw SwapError.swapSetupFailed("写入标记文件失败：\(errnoText())")
        }

        guard renameExclusive(in: libraryFD, from: markerTempFileName, to: markerFileName) else {
            _ = unlinkat(libraryFD, markerTempFileName, 0)
            throw SwapError.swapSetupFailed("激活交换标记失败：\(errnoText())")
        }

        guard renameExclusive(in: libraryFD, from: "Caches", to: preservedCachesName) else {
            _ = unlinkat(libraryFD, markerFileName, 0)
            throw SwapError.swapSetupFailed("备份原 Caches 目录失败：\(errnoText())")
        }

        let symOK = targetPath.withCString { cTarget in
            symlinkat(cTarget, libraryFD, "Caches") == 0
        }
        guard symOK else {
            let errText = errnoText()
            _ = try? recoverLocked(libraryFD: libraryFD)
            throw SwapError.swapSetupFailed("创建符号链接失败：\(errText)")
        }
    }

    private static func recoverLocked(libraryFD: Int32) throws {
        let markerFD = openRegularAt(libraryFD, name: markerFileName, flags: O_RDONLY, mode: 0)
        if markerFD < 0 {
            if errno != ENOENT {
                throw SwapError.recoveryFailed("读取交换标记失败：\(errnoText())")
            }
            var saved = stat()
            if fstatat(libraryFD, preservedCachesName, &saved, AT_SYMLINK_NOFOLLOW) == 0 {
                throw SwapError.recoveryFailed("缺少交换标记但存在保留目录")
            }
            if errno != ENOENT {
                throw SwapError.recoveryFailed(errnoText())
            }
            return
        }

        var markerStat = stat()
        guard fstat(markerFD, &markerStat) == 0,
            markerStat.st_size > 0,
            markerStat.st_size <= 65_536
        else {
            close(markerFD)
            if discardInvalidMarkerIfSafe(libraryFD: libraryFD) { return }
            throw SwapError.recoveryFailed("交换标记大小异常")
        }

        guard let markerData = readAll(fd: markerFD, count: Int(markerStat.st_size)) else {
            close(markerFD)
            if discardInvalidMarkerIfSafe(libraryFD: libraryFD) { return }
            throw SwapError.recoveryFailed("交换标记读取失败")
        }
        close(markerFD)

        guard let record = try? PropertyListDecoder().decode(MarkerRecord.self, from: markerData),
            record.Format == 1
        else {
            if discardInvalidMarkerIfSafe(libraryFD: libraryFD) { return }
            throw SwapError.recoveryFailed("交换标记格式校验未通过")
        }

        var savedStat = stat()
        let savedExists = fstatat(libraryFD, preservedCachesName, &savedStat, AT_SYMLINK_NOFOLLOW) == 0
        if !savedExists && errno != ENOENT {
            throw SwapError.recoveryFailed(errnoText())
        }
        if savedExists {
            guard (savedStat.st_mode & S_IFMT) == S_IFDIR,
                Int64(savedStat.st_dev) == record.Device,
                UInt64(savedStat.st_ino) == record.Inode
            else {
                throw SwapError.recoveryFailed("保留目录的设备或 inode 与标记不一致")
            }
        }

        var currentStat = stat()
        let cachesExists = fstatat(libraryFD, "Caches", &currentStat, AT_SYMLINK_NOFOLLOW) == 0
        if !cachesExists && errno != ENOENT {
            throw SwapError.recoveryFailed(errnoText())
        }

        if savedExists {
            if cachesExists {
                guard (currentStat.st_mode & S_IFMT) == S_IFLNK else {
                    throw SwapError.recoveryFailed("保留目录存在时 Caches 非预期符号链接")
                }
                guard let linkTarget = readSymlinkAt(libraryFD: libraryFD, name: "Caches"),
                    isMatchingTarget(recorded: record.Target, actualLink: linkTarget)
                else {
                    throw SwapError.recoveryFailed("Caches 符号链接指向与本机交换标记不匹配")
                }
                guard unlinkat(libraryFD, "Caches", 0) == 0 else {
                    throw SwapError.recoveryFailed("移除临时 Caches 符号链接失败：\(errnoText())")
                }
            }
            guard renameExclusive(in: libraryFD, from: preservedCachesName, to: "Caches") else {
                throw SwapError.recoveryFailed("还原保留 Caches 目录失败：\(errnoText())")
            }
        } else {
            guard cachesExists,
                (currentStat.st_mode & S_IFMT) == S_IFDIR,
                Int64(currentStat.st_dev) == record.Device,
                UInt64(currentStat.st_ino) == record.Inode
            else {
                throw SwapError.recoveryFailed("原 Caches 目录缺失或 inode 不一致")
            }
        }

        guard unlinkat(libraryFD, markerFileName, 0) == 0 else {
            throw SwapError.recoveryFailed("清理交换标记失败：\(errnoText())")
        }
    }

    private static func discardInvalidMarkerIfSafe(libraryFD: Int32) -> Bool {
        var saved = stat()
        if fstatat(libraryFD, preservedCachesName, &saved, AT_SYMLINK_NOFOLLOW) == 0 {
            return false
        }
        guard errno == ENOENT else { return false }
        var caches = stat()
        guard fstatat(libraryFD, "Caches", &caches, AT_SYMLINK_NOFOLLOW) == 0,
            (caches.st_mode & S_IFMT) == S_IFDIR,
            unlinkat(libraryFD, markerFileName, 0) == 0
        else {
            return false
        }
        _ = fsync(libraryFD)
        return true
    }

    private static func openLockForRepair(libraryFD: Int32, actions: inout [String]) throws -> Int32 {
        let fd = openRegularAt(libraryFD, name: lockFileName, flags: O_RDWR | O_CREAT, mode: 0o600)
        if fd >= 0 { return fd }

        var st = stat()
        guard fstatat(libraryFD, lockFileName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw SwapError.lockBusyOrMalformed(errnoText())
        }
        if (st.st_mode & S_IFMT) == S_IFREG {
            throw SwapError.lockBusyOrMalformed("锁文件正被占用")
        }
        let quarantine = ".wq-caches-lock-quarantine-\(UUID().uuidString)"
        guard renameExclusive(in: libraryFD, from: lockFileName, to: quarantine) else {
            throw SwapError.lockBusyOrMalformed(errnoText())
        }
        actions.append("隔离异常锁条目至 \(quarantine)")
        let fresh = openRegularAt(
            libraryFD, name: lockFileName, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
        guard fresh >= 0 else {
            throw SwapError.lockBusyOrMalformed(errnoText())
        }
        return fresh
    }

    private static func isMatchingTarget(recorded: String, actualLink: String) -> Bool {
        if recorded == actualLink { return true }
        return recorded.precomposedStringWithCanonicalMapping
            == actualLink.precomposedStringWithCanonicalMapping
    }

    // MARK: - POSIX 辅助

    private static func openDirectoryNoFollow(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    private static func openRegularAt(
        _ parentFD: Int32,
        name: String,
        flags: Int32,
        mode: mode_t
    ) -> Int32 {
        var entry = stat()
        if fstatat(parentFD, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
            if (entry.st_mode & S_IFMT) != S_IFREG {
                errno = EINVAL
                return -1
            }
        } else if errno != ENOENT || (flags & O_CREAT) == 0 {
            return -1
        }
        let fd = openat(parentFD, name, flags | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            let saved = errno == 0 ? EINVAL : errno
            close(fd)
            errno = saved
            return -1
        }
        return fd
    }

    private static func renameExclusive(in dirFD: Int32, from oldName: String, to newName: String) -> Bool {
        #if canImport(Darwin)
        return renameatx_np(dirFD, oldName, dirFD, newName, UInt32(RENAME_EXCL)) == 0
        #else
        var probe = stat()
        if fstatat(dirFD, newName, &probe, AT_SYMLINK_NOFOLLOW) == 0 {
            errno = EEXIST
            return false
        }
        guard errno == ENOENT else { return false }
        return renameat(dirFD, oldName, dirFD, newName) == 0
        #endif
    }

    private static func readSymlinkAt(libraryFD: Int32, name: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let n = readlinkat(libraryFD, name, &buf, Int(PATH_MAX))
        guard n > 0 else { return nil }
        let bytes = buf.prefix(n).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func writeAllAndSync(fd: Int32, data: Data) -> Bool {
        var written = 0
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return data.isEmpty }
            while written < data.count {
                let n = write(fd, base.advanced(by: written), data.count - written)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        return ok && fsync(fd) == 0
    }

    private static func readAll(fd: Int32, count: Int) -> Data? {
        var buffer = Data(count: count)
        var offset = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return count == 0 }
            while offset < count {
                let n = read(fd, base.advanced(by: offset), count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        return ok ? buffer : nil
    }

    private static func errnoText() -> String {
        String(cString: strerror(errno)) + " (errno \(errno))"
    }
}

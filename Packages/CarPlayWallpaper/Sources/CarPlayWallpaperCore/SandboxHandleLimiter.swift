import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 进程级沙盒扩展句柄有界 LRU 池（纯 Swift，跨平台可测）。
///
/// 内核限制单个进程同时持有的沙盒扩展数量；此处将主路径句柄限制在 `maxPrimaryHandles`（默认 192），
/// 附加作用域句柄（`promiseScope` / `originalScope`）限制在 `maxExtraHandles`（默认 32），淘汰最久未用项时自动释放。
public final class SandboxHandleLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxPrimaryHandles: Int
    private let maxExtraHandles: Int
    private let releaseHandle: @Sendable (Int64) -> Void

    private var primaryMap: [String: Int64] = [:]
    private var primaryOrder: [String] = []
    private var extraHandles: [Int64] = []

    public init(
        maxPrimaryHandles: Int = 192,
        maxExtraHandles: Int = 32,
        releaseHandle: @escaping @Sendable (Int64) -> Void
    ) {
        self.maxPrimaryHandles = max(1, maxPrimaryHandles)
        self.maxExtraHandles = max(1, maxExtraHandles)
        self.releaseHandle = releaseHandle
    }

    /// 若指定路径已有活跃句柄则将其刷新至队尾并返回 `true`。
    public func touch(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard primaryMap[key] != nil else { return false }
        if let idx = primaryOrder.firstIndex(of: key) {
            primaryOrder.remove(at: idx)
        }
        primaryOrder.append(key)
        return true
    }

    /// 登记一条新消费的沙盒扩展句柄；超出容量时在锁外安全释放最旧句柄。
    public func insert(_ handle: Int64, for key: String) {
        guard handle >= 0 else { return }
        var evicted: [Int64] = []
        lock.lock()
        if let existing = primaryMap[key] {
            if existing != handle {
                evicted.append(existing)
            }
            if let idx = primaryOrder.firstIndex(of: key) {
                primaryOrder.remove(at: idx)
            }
        } else {
            while primaryOrder.count >= maxPrimaryHandles {
                let oldestKey = primaryOrder.removeFirst()
                if let oldHandle = primaryMap.removeValue(forKey: oldestKey) {
                    evicted.append(oldHandle)
                }
            }
        }
        primaryMap[key] = handle
        primaryOrder.append(key)
        lock.unlock()

        for old in evicted {
            releaseHandle(old)
        }
    }

    /// 移除并释放指定路径的缓存句柄（例如发现旧句柄失效时）。
    public func invalidate(_ key: String) {
        var removed: Int64?
        lock.lock()
        removed = primaryMap.removeValue(forKey: key)
        if let idx = primaryOrder.firstIndex(of: key) {
            primaryOrder.remove(at: idx)
        }
        lock.unlock()
        if let removed {
            releaseHandle(removed)
        }
    }

    /// 登记 `FPSandboxingURLWrapper` 附带的额外扩展句柄并淘汰超限旧项。
    public func holdExtra(_ handle: Int64) {
        guard handle >= 0 else { return }
        var evicted: [Int64] = []
        lock.lock()
        extraHandles.append(handle)
        while extraHandles.count > maxExtraHandles {
            evicted.append(extraHandles.removeFirst())
        }
        lock.unlock()
        for old in evicted {
            releaseHandle(old)
        }
    }

    /// 清空并释放全部已持有的沙盒扩展句柄（切换路由策略时调用）。
    public func releaseAll() {
        lock.lock()
        let allPrimary = Array(primaryMap.values)
        let allExtra = extraHandles
        primaryMap.removeAll()
        primaryOrder.removeAll()
        extraHandles.removeAll()
        lock.unlock()

        for h in allPrimary { releaseHandle(h) }
        for h in allExtra { releaseHandle(h) }
    }

    public var activePrimaryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return primaryMap.count
    }
}

/// 跨提供者复用的反符号链接 POSIX 安全文件原语（全程 `lstat` + `O_NOFOLLOW` + `fsync`）。
public enum POSIXSafeFileOps: Sendable {
    public static func directoryExistsNoFollow(at directoryPath: String) throws -> Bool {
        var st = stat()
        if lstat(directoryPath, &st) != 0 {
            if errno == ENOENT { return false }
            throw WallpaperAccessError.ioFailed(
                stage: "lstat", detail: String(cString: strerror(errno)))
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw WallpaperAccessError.symlinkRejected(directoryPath)
        }
        guard fileType == S_IFDIR else {
            throw WallpaperAccessError.outsideWhitelist(directoryPath)
        }
        let fd = open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ELOOP {
                throw WallpaperAccessError.symlinkRejected(directoryPath)
            }
            throw WallpaperAccessError.ioFailed(
                stage: "open(directory)", detail: String(cString: strerror(errno)))
        }
        close(fd)
        return true
    }

    public static func listFileNamesNoFollow(in directoryPath: String) throws -> [String] {
        guard try directoryExistsNoFollow(at: directoryPath) else {
            throw WallpaperAccessError.cacheDirectoryMissing(directoryPath)
        }
        return try FileManager.default.contentsOfDirectory(atPath: directoryPath).sorted()
    }

    public static func readFileNoFollow(at filePath: String, maxBytes: Int = CPBitmapTemplate.maxFileBytes)
        throws
        -> Data
    {
        let fd = open(filePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ELOOP {
                throw WallpaperAccessError.symlinkRejected(filePath)
            }
            throw WallpaperAccessError.ioFailed(
                stage: "open(read)", detail: String(cString: strerror(errno)))
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw WallpaperAccessError.ioFailed(
                stage: "fstat", detail: String(cString: strerror(errno)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw WallpaperAccessError.outsideWhitelist(filePath)
        }
        let byteCount = Int(st.st_size)
        guard byteCount >= 0, byteCount <= maxBytes else {
            throw WallpaperAccessError.ioFailed(stage: "read", detail: "文件体积超出安全上限")
        }
        if byteCount == 0 { return Data() }

        var buffer = Data(count: byteCount)
        var totalRead = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < byteCount {
                let n = read(fd, base.advanced(by: totalRead), byteCount - totalRead)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                totalRead += n
            }
            return true
        }
        guard ok else {
            throw WallpaperAccessError.ioFailed(
                stage: "read", detail: String(cString: strerror(errno)))
        }
        return buffer
    }

    public static func replaceFileNoFollow(at filePath: String, with data: Data) throws {
        var st = stat()
        if lstat(filePath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw WallpaperAccessError.symlinkRejected(filePath)
            }
            guard unlink(filePath) == 0 else {
                throw WallpaperAccessError.ioFailed(
                    stage: "unlink", detail: String(cString: strerror(errno)))
            }
        }
        let fd = open(filePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if fd < 0 {
            throw WallpaperAccessError.ioFailed(
                stage: "open(write)", detail: String(cString: strerror(errno)))
        }
        defer { close(fd) }

        var totalWritten = 0
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return data.isEmpty }
            while totalWritten < data.count {
                let n = write(fd, base.advanced(by: totalWritten), data.count - totalWritten)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                totalWritten += n
            }
            return true
        }
        guard ok else {
            throw WallpaperAccessError.ioFailed(
                stage: "write", detail: String(cString: strerror(errno)))
        }
        _ = fsync(fd)
    }

    public static func deleteFileNoFollow(at filePath: String) throws {
        var st = stat()
        guard lstat(filePath, &st) == 0 else {
            if errno == ENOENT { return }
            throw WallpaperAccessError.ioFailed(
                stage: "lstat(delete)", detail: String(cString: strerror(errno)))
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw WallpaperAccessError.symlinkRejected(filePath)
        }
        guard unlink(filePath) == 0 else {
            throw WallpaperAccessError.ioFailed(
                stage: "unlink", detail: String(cString: strerror(errno)))
        }
    }

    public static func isFileImmutable(at filePath: String) throws -> Bool {
        #if canImport(Darwin)
        var st = stat()
        guard lstat(filePath, &st) == 0 else {
            throw WallpaperAccessError.ioFailed(
                stage: "lstat(flags)", detail: String(cString: strerror(errno)))
        }
        return (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
        #else
        var st = stat()
        guard lstat(filePath, &st) == 0 else {
            throw WallpaperAccessError.ioFailed(
                stage: "lstat(flags)", detail: String(cString: strerror(errno)))
        }
        return false
        #endif
    }

    public static func setFileImmutable(_ locked: Bool, at filePath: String) throws {
        #if canImport(Darwin)
        var st = stat()
        guard lstat(filePath, &st) == 0 else {
            throw WallpaperAccessError.ioFailed(
                stage: "lstat(chflags)", detail: String(cString: strerror(errno)))
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw WallpaperAccessError.symlinkRejected(filePath)
        }
        let targetFlags =
            locked
            ? (st.st_flags | UInt32(UF_IMMUTABLE))
            : (st.st_flags & ~UInt32(UF_IMMUTABLE))
        guard chflags(filePath, targetFlags) == 0 else {
            throw WallpaperAccessError.ioFailed(
                stage: "chflags", detail: String(cString: strerror(errno)))
        }
        #else
        _ = (locked, filePath)
        #endif
    }

    public static func isPathOpenable(_ path: String) -> Bool {
        let dirFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD >= 0 {
            close(dirFD)
            return true
        }
        let fileFD = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fileFD >= 0 {
            close(fileFD)
            return true
        }
        return false
    }
}

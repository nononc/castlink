import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 已发现的单个壁纸缓存文件元数据。
public struct WallpaperCacheEntry: Equatable, Hashable, Sendable, Codable, Identifiable {
    public var id: String { descriptor.fileName }
    public let descriptor: WallpaperSlotDescriptor
    public let fullPath: String
    public let byteCount: Int
    public let pixelSize: WallpaperPixelSize?
    public let isLocked: Bool
    public let sha256: String

    public init(
        descriptor: WallpaperSlotDescriptor,
        fullPath: String,
        byteCount: Int,
        pixelSize: WallpaperPixelSize?,
        isLocked: Bool,
        sha256: String
    ) {
        self.descriptor = descriptor
        self.fullPath = fullPath
        self.byteCount = byteCount
        self.pixelSize = pixelSize
        self.isLocked = isLocked
        self.sha256 = sha256
    }
}

/// 目标容器定位与探测的 4 态分类（严格区分授权失败、目录缺失、部分文件集与完整 12 文件集）。
public enum WallpaperProbeStatus: Equatable, Sendable {
    /// 完整 6 槽 × 亮/暗（12 个合法 .cpbitmap）全部就绪。
    case probePass(route: WallpaperAccessRoute, cacheDirectory: String, entries: [WallpaperCacheEntry])
    /// 目录可读，已发现 1–11 个合法 .cpbitmap（可单独替换，或锁定后凑满 12 张）。
    case partialSet(route: WallpaperAccessRoute, cacheDirectory: String, entries: [WallpaperCacheEntry])
    /// 容器可达，但缓存目录尚不存在或无合法文件（需先连接车机在设置中切换系统壁纸）。
    case emptyCache(route: WallpaperAccessRoute, cacheDirectory: String)
    /// 系统版本、签名或访问通道未就绪（Fail-Closed）。
    case unavailable(reason: WallpaperRouteUnavailableReason)
    /// 探测或目录打开失败（附带明确原因，不误报为空目录）。
    case accessFailed(route: WallpaperAccessRoute, detail: String)
}

/// 跨容器访问提供者的标准化错误。
public enum WallpaperAccessError: Error, Equatable, Sendable, LocalizedError {
    case outsideWhitelist(String)
    case symlinkRejected(String)
    case containerNotFound
    case cacheDirectoryMissing(String)
    case ioFailed(stage: String, detail: String)
    case lockUnsupported(String)

    public var errorDescription: String? {
        switch self {
        case .outsideWhitelist(let path):
            return "路径超出静态白名单允许范围：\(path)"
        case .symlinkRejected(let path):
            return "检测到符号链接，已按安全策略拒绝访问：\(path)"
        case .containerNotFound:
            return "未定位到目标壁纸容器（\(WallpaperWhitelist.targetContainerIdentifier)）"
        case .cacheDirectoryMissing(let dir):
            return "壁纸缓存目录尚未生成：\(dir)"
        case .ioFailed(let stage, let detail):
            return "\(stage) 失败：\(detail)"
        case .lockUnsupported(let detail):
            return "当前环境不支持文件不可变锁：\(detail)"
        }
    }
}

/// 可插拔的跨容器访问协议。
///
/// 子包内默认仅提供 `DirectPOSIXWallpaperProvider`（用于直接可读目录、模拟器与夹具测试）。
/// 若宿主/用户在外部自行维护了合规的 `worse_query` 或 `hotd0g` 实现，只需实现此协议并向
/// `WallpaperProviderRegistry` 注册，无需改动核心事务引擎或 SwiftUI 界面。
public protocol WallpaperAccessProvider: Sendable {
    var route: WallpaperAccessRoute { get }
    /// 是否强制要求路径位于真实 iOS `/var/mobile/Containers/Data/...` 容器根下（本地夹具可设为 false）。
    var enforcesCanonicalContainerRoot: Bool { get }

    /// 定位目标容器的缓存目录绝对路径；若缓存目录尚未创建，返回预期目录路径并由 `cacheDirectoryExists` 判定。
    func locateCacheDirectory() throws -> String

    /// 校验目标缓存目录是否存在（拒绝符号链接，权限错误抛出异常而不返回 false）。
    func cacheDirectoryExists(at directoryPath: String) throws -> Bool

    /// 列举目标缓存目录下直接子文件名（只返回文件名，不递归）。
    func listFileNames(in directoryPath: String) throws -> [String]

    /// 读取单个文件字节（实现层必须使用 `O_NOFOLLOW` 拒绝符号链接）。
    func readFile(at filePath: String) throws -> Data

    /// 删除并按原文件名重新写入目标文件（保证不跟随符号链接）。
    func replaceFile(at filePath: String, with data: Data) throws

    /// 删除目标文件。
    func deleteFile(at filePath: String) throws

    /// 读取文件是否带有 `UF_IMMUTABLE` 防回收锁。
    func isFileLocked(at filePath: String) throws -> Bool

    /// 设置或解除文件 `UF_IMMUTABLE` 防回收锁。
    func setFileLocked(_ locked: Bool, at filePath: String) throws
}

/// 线程安全的访问提供者注册表。
public final class WallpaperProviderRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var providers: [WallpaperAccessRoute: any WallpaperAccessProvider] = [:]

    public init(initial: [any WallpaperAccessProvider] = []) {
        for provider in initial {
            providers[provider.route] = provider
        }
    }

    public func register(_ provider: any WallpaperAccessProvider) {
        lock.lock()
        defer { lock.unlock() }
        providers[provider.route] = provider
    }

    public func unregister(_ route: WallpaperAccessRoute) {
        lock.lock()
        defer { lock.unlock() }
        providers.removeValue(forKey: route)
    }

    public func provider(for route: WallpaperAccessRoute) -> (any WallpaperAccessProvider)? {
        lock.lock()
        defer { lock.unlock() }
        return providers[route]
    }

    public func registeredRoutes() -> Set<WallpaperAccessRoute> {
        lock.lock()
        defer { lock.unlock() }
        return Set(providers.keys)
    }
}

/// 直接 POSIX 文件访问提供者（零漏洞、零私有调用；支持本地夹具、模拟器或本身无沙盒的目录）。
///
/// 全程使用 `lstat` 与 `O_NOFOLLOW` 校验，严格拒绝符号链接穿透。
public final class DirectPOSIXWallpaperProvider: WallpaperAccessProvider, @unchecked Sendable {
    public let route: WallpaperAccessRoute = .direct
    public let enforcesCanonicalContainerRoot: Bool
    private let cacheDirectoryPath: String

    public init(cacheDirectoryPath: String, enforcesCanonicalContainerRoot: Bool = false) {
        self.cacheDirectoryPath =
            cacheDirectoryPath.hasSuffix("/")
            ? String(cacheDirectoryPath.dropLast())
            : cacheDirectoryPath
        self.enforcesCanonicalContainerRoot = enforcesCanonicalContainerRoot
    }

    public func locateCacheDirectory() throws -> String {
        if enforcesCanonicalContainerRoot {
            guard WallpaperWhitelist.isAllowedCacheDirectory(cacheDirectoryPath) else {
                throw WallpaperAccessError.outsideWhitelist(cacheDirectoryPath)
            }
        }
        return cacheDirectoryPath
    }

    public func cacheDirectoryExists(at directoryPath: String) throws -> Bool {
        try validateDirectoryPath(directoryPath)
        return try POSIXSafeFileOps.directoryExistsNoFollow(at: directoryPath)
    }

    public func listFileNames(in directoryPath: String) throws -> [String] {
        try validateDirectoryPath(directoryPath)
        return try POSIXSafeFileOps.listFileNamesNoFollow(in: directoryPath)
    }

    public func readFile(at filePath: String) throws -> Data {
        try validateFilePath(filePath)
        return try POSIXSafeFileOps.readFileNoFollow(at: filePath)
    }

    public func replaceFile(at filePath: String, with data: Data) throws {
        try validateFilePath(filePath)
        try POSIXSafeFileOps.replaceFileNoFollow(at: filePath, with: data)
    }

    public func deleteFile(at filePath: String) throws {
        try validateFilePath(filePath)
        try POSIXSafeFileOps.deleteFileNoFollow(at: filePath)
    }

    public func isFileLocked(at filePath: String) throws -> Bool {
        try validateFilePath(filePath)
        return try POSIXSafeFileOps.isFileImmutable(at: filePath)
    }

    public func setFileLocked(_ locked: Bool, at filePath: String) throws {
        try validateFilePath(filePath)
        try POSIXSafeFileOps.setFileImmutable(locked, at: filePath)
    }

    private func validateDirectoryPath(_ directoryPath: String) throws {
        guard directoryPath == cacheDirectoryPath else {
            throw WallpaperAccessError.outsideWhitelist(directoryPath)
        }
        if enforcesCanonicalContainerRoot {
            guard WallpaperWhitelist.isAllowedCacheDirectory(directoryPath) else {
                throw WallpaperAccessError.outsideWhitelist(directoryPath)
            }
        }
    }

    private func validateFilePath(_ filePath: String) throws {
        guard
            WallpaperWhitelist.isAllowedCacheFile(
                filePath,
                in: cacheDirectoryPath,
                enforceCanonicalContainerRoot: enforcesCanonicalContainerRoot)
        else {
            throw WallpaperAccessError.outsideWhitelist(filePath)
        }
    }
}

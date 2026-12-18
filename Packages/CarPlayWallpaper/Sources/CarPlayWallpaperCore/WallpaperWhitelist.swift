import Foundation

/// 壁纸亮/暗外观分类。
public enum WallpaperAppearance: String, Codable, Sendable, CaseIterable, Hashable {
    case light
    case dark

    public var displayName: String {
        switch self {
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 由缓存文件名解析出的槽位与外观标识。
public struct WallpaperSlotDescriptor: Equatable, Hashable, Sendable, Codable {
    /// 文件名原文，写入与恢复必须严格沿用，不凭空构造。
    public let fileName: String
    /// 槽位键（例如 `CARWallpaperSolidDynamic`）。
    public let slotKey: String
    /// 亮色或深色。
    public let appearance: WallpaperAppearance
    /// 可选机型/版本后缀（例如 `-14`），无后缀时为 nil。
    public let variantSuffix: String?

    public init(
        fileName: String,
        slotKey: String,
        appearance: WallpaperAppearance,
        variantSuffix: String? = nil
    ) {
        self.fileName = fileName
        self.slotKey = slotKey
        self.appearance = appearance
        self.variantSuffix = variantSuffix
    }
}

/// 静态白名单：严格限制仅允许访问已验身的目标壁纸容器及固定缓存文件命名。
///
/// 安全边界：绝不接受用户任意路径输入，不提供通用文件浏览能力。
public enum WallpaperWhitelist: Sendable {
    /// 目标系统容器标识。
    public static let targetContainerIdentifier = "com.apple.CarPlayWallpaper"

    /// 允许的容器根目录前缀（含 `/private` 规范化变体）。
    public static let allowedContainerRoots: [String] = [
        "/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Containers/Data/Application",
        "/var/mobile/Containers/Data/PluginKitPlugin",
        "/private/var/mobile/Containers/Data/PluginKitPlugin",
        "/var/mobile/Containers/Data/InternalDaemon",
        "/private/var/mobile/Containers/Data/InternalDaemon",
    ]

    /// 容器内固定相对缓存目录。
    public static let cacheRelativePath =
        "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images"

    /// 完整 6 槽 × 亮/暗缓存文件数。
    public static let expectedFullFileCount = 12
    public static let expectedFullSlotCount = 6

    /// 仅匹配 `CARWallpaper<Letters>-(Dark|Light)(-<digits>)?.cpbitmap`。
    private static let fileNamePattern = #"^(CARWallpaper[A-Za-z]+)-(Dark|Light)(-\d+)?\.cpbitmap$"#

    /// 将 `/private/var/...` 统一折算为 `/var/...`，并校验是否为允许容器根下的直接 UUID 子目录。
    public static func canonicalContainerPath(_ path: String) -> String? {
        guard !path.isEmpty, !path.contains(".."), !path.contains("\0") else { return nil }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let normalized = trimmed.hasPrefix("/private/var/") ? String(trimmed.dropFirst(8)) : trimmed

        for root in [
            "/var/mobile/Containers/Data/Application",
            "/var/mobile/Containers/Data/PluginKitPlugin",
            "/var/mobile/Containers/Data/InternalDaemon",
        ] {
            let prefix = root + "/"
            guard normalized.hasPrefix(prefix) else { continue }
            let remainder = String(normalized.dropFirst(prefix.count))
            guard !remainder.contains("/"),
                let uuid = UUID(uuidString: remainder),
                uuid.uuidString.caseInsensitiveCompare(remainder) == .orderedSame
            else {
                return nil
            }
            return normalized
        }
        return nil
    }

    /// 最终容器准入校验：路径形制与容器标识必须同时匹配。
    public static func isAllowedContainer(_ path: String, identifier: String) -> Bool {
        identifier == targetContainerIdentifier && canonicalContainerPath(path) != nil
    }

    /// 校验目标缓存目录是否为合法容器下的固定相对后缀。
    public static func isAllowedCacheDirectory(_ path: String) -> Bool {
        guard !path.contains(".."), !path.contains("\0") else { return false }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let suffix = "/" + cacheRelativePath
        guard trimmed.hasSuffix(suffix) else { return false }
        let containerPath = String(trimmed.dropLast(suffix.count))
        return canonicalContainerPath(containerPath) != nil
    }

    /// 由已验身容器路径拼接固定缓存目录路径。
    public static func cacheDirectory(forContainer containerPath: String) -> String? {
        guard let canonical = canonicalContainerPath(containerPath) else { return nil }
        return canonical + "/" + cacheRelativePath
    }

    /// 校验单个缓存文件名是否符合白名单规范并解析槽位与亮/暗属性。
    public static func parseFileName(_ fileName: String) -> WallpaperSlotDescriptor? {
        guard !fileName.isEmpty,
            !fileName.contains("/"),
            !fileName.contains(".."),
            !fileName.contains("\0"),
            let regex = try? NSRegularExpression(pattern: fileNamePattern)
        else { return nil }
        let nsRange = NSRange(fileName.startIndex..., in: fileName)
        guard let match = regex.firstMatch(in: fileName, range: nsRange),
            match.numberOfRanges == 4,
            let slotRange = Range(match.range(at: 1), in: fileName),
            let appearanceRange = Range(match.range(at: 2), in: fileName)
        else {
            return nil
        }
        let appearanceRaw = String(fileName[appearanceRange]).lowercased()
        guard let appearance = WallpaperAppearance(rawValue: appearanceRaw) else { return nil }
        let variantSuffix: String?
        if match.range(at: 3).location != NSNotFound,
            let suffixRange = Range(match.range(at: 3), in: fileName)
        {
            variantSuffix = String(fileName[suffixRange])
        } else {
            variantSuffix = nil
        }
        return WallpaperSlotDescriptor(
            fileName: fileName,
            slotKey: String(fileName[slotRange]),
            appearance: appearance,
            variantSuffix: variantSuffix
        )
    }

    /// 校验完整文件路径是否严格位于已授权的缓存目录下且文件名符合白名单。
    public static func isAllowedCacheFile(
        _ filePath: String,
        in cacheDirectory: String,
        enforceCanonicalContainerRoot: Bool = true
    ) -> Bool {
        guard !filePath.contains(".."), !filePath.contains("\0") else { return false }
        let cleanDir = cacheDirectory.hasSuffix("/") ? String(cacheDirectory.dropLast()) : cacheDirectory
        if enforceCanonicalContainerRoot {
            guard isAllowedCacheDirectory(cleanDir) else { return false }
        } else {
            guard !cleanDir.isEmpty, !cleanDir.contains("..") else { return false }
        }
        let prefix = cleanDir + "/"
        guard filePath.hasPrefix(prefix) else { return false }
        let fileName = String(filePath.dropFirst(prefix.count))
        guard !fileName.contains("/") else { return false }
        return parseFileName(fileName) != nil
    }

    /// 判断一组合法缓存文件是否构成完整的 6 槽 × 亮/暗（12 文件）集合。
    public static func isCompleteTwelveFileSet(_ descriptors: [WallpaperSlotDescriptor]) -> Bool {
        guard descriptors.count == expectedFullFileCount else { return false }
        let uniqueNames = Set(descriptors.map(\.fileName))
        guard uniqueNames.count == expectedFullFileCount else { return false }
        var bySlot: [String: Set<WallpaperAppearance>] = [:]
        for item in descriptors {
            bySlot[item.slotKey, default: []].insert(item.appearance)
        }
        guard bySlot.count == expectedFullSlotCount else { return false }
        return bySlot.values.allSatisfy { $0 == [.light, .dark] }
    }
}

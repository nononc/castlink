import Foundation

/// 跨容器访问通道类型（仅保留纯用户态方案与无沙盒直通，不包含内核漏洞链）。
public enum WallpaperAccessRoute: String, Codable, Sendable, CaseIterable, Hashable {
    /// 进程本身具备目录访问权限（如模拟器夹具、测试目录或已授权无沙盒环境）。
    case direct
    /// iOS 26.0–27.3 beta 1 的 App Group 授权通道（需要外部本地注册实现）。
    case worseQuery = "worse_query"
    /// iOS 16–18 与 iOS 27.3 beta 2+ 的通用通道（需要外部本地注册实现）。
    case hotd0g = "hotd0g"

    public var displayName: String {
        switch self {
        case .direct: return "直接访问"
        case .worseQuery: return "worse_query"
        case .hotd0g: return "hotd0g"
        }
    }
}

/// 用户在「通道与排障」页选择的策略偏好。
public enum WallpaperRoutePreference: String, Codable, Sendable, CaseIterable, Hashable {
    case automatic
    case preferHotd0g
    case worseQueryOnly

    public var displayName: String {
        switch self {
        case .automatic: return "自动选择"
        case .preferHotd0g: return "优先 hotd0g"
        case .worseQueryOnly: return "仅 worse_query"
        }
    }
}

/// iOS 版本与构建号（用于 Fail-Closed 版本门禁）。
public struct OSBuildVersion: Equatable, Hashable, Sendable, Codable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    /// 系统构建号，例如 `24C5049d`、`23B85`。
    public let build: String?

    public init(major: Int, minor: Int, patch: Int = 0, build: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.build = build
    }

    public var versionString: String {
        patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
    }

    /// 构建号末位是否为数字（用于排除带字母后缀的未验证 beta/RC 构建）。
    public var hasNumericBuildSuffix: Bool {
        guard let last = build?.last else { return false }
        return last.isASCII && last.isNumber
    }
}

/// 运行环境快照，供纯函数路由策略判定。
public struct WallpaperRouteEnvironment: Equatable, Sendable {
    public let osVersion: OSBuildVersion
    public let hasDirectAccess: Bool
    public let hasAppGroup: Bool
    public let hasFileProviderCarrier: Bool
    public let hasRegisteredWorseQueryProvider: Bool
    public let hasRegisteredHotd0gProvider: Bool

    public init(
        osVersion: OSBuildVersion,
        hasDirectAccess: Bool = false,
        hasAppGroup: Bool = false,
        hasFileProviderCarrier: Bool = false,
        hasRegisteredWorseQueryProvider: Bool = false,
        hasRegisteredHotd0gProvider: Bool = false
    ) {
        self.osVersion = osVersion
        self.hasDirectAccess = hasDirectAccess
        self.hasAppGroup = hasAppGroup
        self.hasFileProviderCarrier = hasFileProviderCarrier
        self.hasRegisteredWorseQueryProvider = hasRegisteredWorseQueryProvider
        self.hasRegisteredHotd0gProvider = hasRegisteredHotd0gProvider
    }
}

/// 路由策略不可用的结构化原因。
public enum WallpaperRouteUnavailableReason: Equatable, Sendable {
    case unsupportedOS(String)
    case worseQueryPatched
    case missingAppGroup
    case missingFileProviderCarrier
    case providerNotRegistered(WallpaperAccessRoute)

    public var summary: String {
        switch self {
        case .unsupportedOS(let version):
            return "当前系统版本（iOS \(version)）不在支持范围内"
        case .worseQueryPatched:
            return "Apple 已在 iOS 27.3 beta 2 起修补 worse_query"
        case .missingAppGroup:
            return "当前签名未包含可打开的 App Group"
        case .missingFileProviderCarrier:
            return "iOS 18 / 27 下 hotd0g 需要 FileProvider 目录载体（开启 iCloud Drive 或在排障页手选一次本地目录）"
        case .providerNotRegistered(let route):
            return "尚未注册本机 \(route.displayName) 跨容器访问提供者"
        }
    }
}

/// 路由策略判定结果（严格 Fail-Closed）。
public enum WallpaperRouteDecision: Equatable, Sendable {
    case use(
        primary: WallpaperAccessRoute,
        fallback: WallpaperAccessRoute?,
        note: String
    )
    case unavailable(reason: WallpaperRouteUnavailableReason)
}

/// Fail-Closed 版本与通道门禁（`worse_query` + `hotd0g` + `direct`，不含内核链）。
public enum WallpaperRoutePolicy: Sendable {
    /// 已知 iOS 27.3 beta 1 构建号（此前支持 worse_query 的 27.3 构建；24C5000..<24C5049 均属于修补前 beta 1 序列）。
    public static let knownWorseQuery273Beta1Builds: Set<String> = ["24C5036e", "24C5037i"]
    /// Apple 修补 worse_query 的起始构建号（iOS 27.3 beta 2）。
    public static let worseQueryPatchedBuild273Beta2 = "24C5049d"

    /// 解析形如 `24C5037i` / `24C69` 的构建号并返回是否为 27.3 修补前 beta 1 构建。
    public static func isPrePatch273Beta1Build(_ build: String) -> Bool {
        if knownWorseQuery273Beta1Builds.contains(build) { return true }
        if build.caseInsensitiveCompare(worseQueryPatchedBuild273Beta2) == .orderedSame {
            return false
        }
        let chars = Array(build.utf8)
        var idx = 0
        var majorTrain = 0
        var digits = 0
        while idx < chars.count, chars[idx] >= 0x30, chars[idx] <= 0x39 {
            majorTrain = majorTrain * 10 + Int(chars[idx] - 0x30)
            idx += 1
            digits += 1
        }
        guard digits > 0, majorTrain == 24, idx < chars.count else { return false }
        let trainLetter = chars[idx]
        guard trainLetter == 0x43 /* 'C' */ else { return false }
        idx += 1
        var buildNumber = 0
        digits = 0
        while idx < chars.count, chars[idx] >= 0x30, chars[idx] <= 0x39, digits < 6 {
            buildNumber = buildNumber * 10 + Int(chars[idx] - 0x30)
            idx += 1
            digits += 1
        }
        guard digits > 0 else { return false }
        return buildNumber >= 5000 && buildNumber < 5049
    }

    /// 在不支持 `worse_query` 的系统上将持久化的 `worseQueryOnly` 归一化为 `automatic`，避免界面因旧偏好锁死。
    public static func normalizedUIPreference(
        _ preference: WallpaperRoutePreference,
        for os: OSBuildVersion
    ) -> WallpaperRoutePreference {
        if preference == .worseQueryOnly && !supportsWorseQueryOS(os) {
            return .automatic
        }
        return preference
    }

    /// 判断给定 iOS 版本是否支持 `worse_query`（不考虑 App Group 与注册状态）。
    public static func supportsWorseQueryOS(_ os: OSBuildVersion) -> Bool {
        switch os.major {
        case 26:
            // iOS 26.0–26.6.x 正式/实验；26.7–26.7.3 要求构建号末位为数字（排除未验证 beta 后缀）
            if os.minor < 7 { return true }
            if os.minor == 7 && os.patch <= 3 {
                return os.build == nil || os.hasNumericBuildSuffix
            }
            return false
        case 27:
            if os.minor < 2 { return true }
            if os.minor == 2 {
                if os.patch == 0 { return true }
                if os.patch == 1 { return os.build == nil || os.hasNumericBuildSuffix }
                return false
            }
            if os.minor == 3 && os.patch == 0 {
                guard let build = os.build else { return false }
                return isPrePatch273Beta1Build(build)
            }
            return false
        default:
            return false
        }
    }

    /// 判断给定 iOS 版本是否支持 `hotd0g`（iOS 16.0 及以上均放行，以运行期实探为准）。
    public static func supportsHotd0gOS(_ os: OSBuildVersion) -> Bool {
        os.major >= 16
    }

    /// 判断当前系统下 `hotd0g` 是否需要 FileProvider 载体（iOS 18 及 iOS 27 需要；16/17 无需）。
    public static func hotd0gRequiresCarrier(_ os: OSBuildVersion) -> Bool {
        os.major == 18 || os.major >= 27
    }

    /// 按运行环境与用户偏好给出最终通道决策。
    public static func decide(
        environment: WallpaperRouteEnvironment,
        preference: WallpaperRoutePreference = .automatic
    ) -> WallpaperRouteDecision {
        // 0. 已具备直接访问权限（测试夹具 / 模拟器 / 无沙盒环境）：最快且无副作用
        if environment.hasDirectAccess {
            return .use(primary: .direct, fallback: nil, note: "当前进程可直接访问目标目录")
        }

        let os = environment.osVersion
        guard os.major >= 16 else {
            return .unavailable(reason: .unsupportedOS(os.versionString))
        }

        let wqOSOK = supportsWorseQueryOS(os)
        let wqReady = wqOSOK && environment.hasAppGroup && environment.hasRegisteredWorseQueryProvider

        let hdNeedsCarrier = hotd0gRequiresCarrier(os)
        let hdCarrierOK = !hdNeedsCarrier || environment.hasFileProviderCarrier
        let hdReady = supportsHotd0gOS(os) && hdCarrierOK && environment.hasRegisteredHotd0gProvider

        switch preference {
        case .worseQueryOnly:
            if !wqOSOK {
                if os.major == 27 && os.minor >= 3 {
                    return .unavailable(reason: .worseQueryPatched)
                }
                return .unavailable(reason: .unsupportedOS(os.versionString))
            }
            if !environment.hasAppGroup {
                return .unavailable(reason: .missingAppGroup)
            }
            if !environment.hasRegisteredWorseQueryProvider {
                return .unavailable(reason: .providerNotRegistered(.worseQuery))
            }
            return .use(primary: .worseQuery, fallback: nil, note: "已锁定仅使用 worse_query")

        case .preferHotd0g:
            if hdReady {
                return .use(
                    primary: .hotd0g,
                    fallback: wqReady ? .worseQuery : nil,
                    note: wqReady ? "优先 hotd0g，失败可回退 worse_query" : "使用 hotd0g 通道"
                )
            }
            if wqReady {
                return .use(primary: .worseQuery, fallback: nil, note: "hotd0g 未就绪，改用 worse_query")
            }
            return failureReason(
                os: os,
                wqOSOK: wqOSOK,
                hdNeedsCarrier: hdNeedsCarrier,
                hdCarrierOK: hdCarrierOK,
                environment: environment,
                preferredHotd0g: true
            )

        case .automatic:
            if wqReady {
                return .use(
                    primary: .worseQuery,
                    fallback: hdReady ? .hotd0g : nil,
                    note: hdReady ? "自动选择 worse_query，支持自动回退 hotd0g" : "自动选择 worse_query"
                )
            }
            if hdReady {
                let note: String
                if os.major == 27 && os.minor >= 3 {
                    note = "iOS 27.3b2+ 已跳过 worse_query，自动使用 hotd0g"
                } else if wqOSOK && !environment.hasAppGroup {
                    note = "签名未带 App Group，自动降级至 hotd0g"
                } else {
                    note = "自动选择 hotd0g"
                }
                return .use(primary: .hotd0g, fallback: nil, note: note)
            }
            return failureReason(
                os: os,
                wqOSOK: wqOSOK,
                hdNeedsCarrier: hdNeedsCarrier,
                hdCarrierOK: hdCarrierOK,
                environment: environment,
                preferredHotd0g: !wqOSOK
            )
        }
    }

    private static func failureReason(
        os: OSBuildVersion,
        wqOSOK: Bool,
        hdNeedsCarrier: Bool,
        hdCarrierOK: Bool,
        environment: WallpaperRouteEnvironment,
        preferredHotd0g: Bool
    ) -> WallpaperRouteDecision {
        if preferredHotd0g || !wqOSOK {
            if !environment.hasRegisteredHotd0gProvider {
                return .unavailable(reason: .providerNotRegistered(.hotd0g))
            }
            if hdNeedsCarrier && !hdCarrierOK {
                return .unavailable(reason: .missingFileProviderCarrier)
            }
            return .unavailable(reason: .unsupportedOS(os.versionString))
        }
        if !environment.hasAppGroup {
            if !environment.hasRegisteredHotd0gProvider {
                return .unavailable(reason: .providerNotRegistered(.hotd0g))
            }
            if hdNeedsCarrier && !hdCarrierOK {
                return .unavailable(reason: .missingFileProviderCarrier)
            }
            return .unavailable(reason: .missingAppGroup)
        }
        if !environment.hasRegisteredWorseQueryProvider {
            return .unavailable(reason: .providerNotRegistered(.worseQuery))
        }
        return .unavailable(reason: .unsupportedOS(os.versionString))
    }
}

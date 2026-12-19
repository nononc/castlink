import Foundation

/// 面向新手的单一主操作：界面任一时刻只突出「下一步点这里」。
public enum WallpaperGuidanceAction: Equatable, Sendable {
    /// 正在检测，暂无操作。
    case none
    /// 已有可改的壁纸，去选图换壁纸。
    case pickPhoto
    /// 已暂存修改，去写入应用。
    case applyStaged
    /// 容器可达但尚无缓存：先连车机、在 CarPlay 设置里点选壁纸生成缓存。
    case generateCacheInCar
    /// hotd0g 需要一次本地文件夹授权（高级）。
    case setUpCarrier
    /// 探测失败，重新检测。
    case retryDetect
    /// 当前系统/签名不支持等，打开帮助说明。
    case openHelp
}

/// 去术语的处境分类（界面据此渲染人话文案，测试据此固定行为）。
public enum WallpaperGuidanceStage: Equatable, Sendable {
    case detecting
    /// 有可改的壁纸；`isComplete` 表示是否已凑满 6 槽 × 亮/暗 12 张。
    case changeable(count: Int, isComplete: Bool)
    /// 容器通但还没有任何壁纸缓存。
    case needsCacheInCar
    /// hotd0g 需要配置本地文件夹载体。
    case needsCarrierSetup
    /// 系统版本或签名不支持。
    case unsupported(WallpaperRouteUnavailableReason)
    /// 跨容器探测失败。
    case probeFailed(detail: String)
}

/// 把底层探测结果翻译成「新手该做什么」的纯函数结论：界面只需渲染，不再自己判断。
public struct WallpaperGuidance: Equatable, Sendable {
    public let stage: WallpaperGuidanceStage
    public let primaryAction: WallpaperGuidanceAction
    /// 用户此刻大概率卡住、应把「怎么做？」帮助入口显著摆出来。
    public let showsHelp: Bool
    public let hasStagedChanges: Bool
    public let canRestore: Bool

    public init(
        stage: WallpaperGuidanceStage,
        primaryAction: WallpaperGuidanceAction,
        showsHelp: Bool,
        hasStagedChanges: Bool,
        canRestore: Bool
    ) {
        self.stage = stage
        self.primaryAction = primaryAction
        self.showsHelp = showsHelp
        self.hasStagedChanges = hasStagedChanges
        self.canRestore = canRestore
    }

    public static func evaluate(
        status: WallpaperProbeStatus?,
        isProbing: Bool = false,
        stagedCount: Int = 0,
        backupCount: Int = 0
    ) -> WallpaperGuidance {
        let stage = resolveStage(status: status, isProbing: isProbing)
        let hasStaged = stagedCount > 0

        let action: WallpaperGuidanceAction
        if hasStaged, case .changeable = stage {
            action = .applyStaged
        } else {
            switch stage {
            case .detecting: action = .none
            case .changeable: action = .pickPhoto
            case .needsCacheInCar: action = .generateCacheInCar
            case .needsCarrierSetup: action = .setUpCarrier
            case .unsupported: action = .openHelp
            case .probeFailed: action = .retryDetect
            }
        }

        let showsHelp: Bool
        switch stage {
        case .detecting, .changeable:
            showsHelp = false
        case .needsCacheInCar, .needsCarrierSetup, .unsupported, .probeFailed:
            showsHelp = true
        }

        return WallpaperGuidance(
            stage: stage,
            primaryAction: action,
            showsHelp: showsHelp,
            hasStagedChanges: hasStaged,
            canRestore: backupCount > 0
        )
    }

    private static func resolveStage(
        status: WallpaperProbeStatus?, isProbing: Bool
    ) -> WallpaperGuidanceStage {
        guard let status, !isProbing else { return .detecting }
        switch status {
        case .probePass(_, _, let entries):
            return .changeable(count: entries.count, isComplete: entries.count >= 12)
        case .partialSet(_, _, let entries):
            return .changeable(count: entries.count, isComplete: false)
        case .emptyCache:
            return .needsCacheInCar
        case .unavailable(let reason):
            if reason == .missingFileProviderCarrier {
                return .needsCarrierSetup
            }
            return .unsupported(reason)
        case .accessFailed(_, let detail):
            return .probeFailed(detail: detail)
        }
    }
}

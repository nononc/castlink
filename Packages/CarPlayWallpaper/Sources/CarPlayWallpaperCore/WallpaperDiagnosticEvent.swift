import Foundation

/// 壁纸子包结构化诊断阶段，供宿主（如 CastLink 的 `DiagnosticsNotebook`）按事件接收。
public enum WallpaperDiagnosticStage: String, Codable, Sendable, Hashable {
    case probe
    case grant
    case backup
    case stage
    case write
    case verify
    case rollback
    case restore
    case lock
    case hostGuard = "guard"
}

public enum WallpaperDiagnosticLevel: String, Codable, Sendable, Hashable {
    case info
    case warning
    case error
}

/// 宿主无关的结构化诊断事件（绝不包含用户照片像素、设备 UDID 或私钥）。
public struct WallpaperDiagnosticEvent: Equatable, Sendable, Codable {
    public let timestamp: Date
    public let stage: WallpaperDiagnosticStage
    public let level: WallpaperDiagnosticLevel
    public let message: String
    public let fields: [String: String]

    public init(
        timestamp: Date = Date(),
        stage: WallpaperDiagnosticStage,
        level: WallpaperDiagnosticLevel = .info,
        message: String,
        fields: [String: String] = [:]
    ) {
        self.timestamp = timestamp
        self.stage = stage
        self.level = level
        self.message = message
        self.fields = fields
    }
}

/// 宿主向独立子包提供的轻量回调（完全不耦合任何 CastLink 类型）。
public struct WallpaperHostHooks: Sendable {
    /// 宿主当前是否忙碌（例如正在投屏）；为 true 时阻止写入、恢复和注销。
    public let isHostBusy: @MainActor @Sendable () -> Bool
    /// 宿主忙碌时的用户提示文案。
    public let hostBusyMessage: String
    /// 结构化诊断日志回调。
    public let onDiagnostic: (@Sendable (WallpaperDiagnosticEvent) -> Void)?

    public init(
        isHostBusy: @escaping @MainActor @Sendable () -> Bool = { false },
        hostBusyMessage: String = "当前任务正在进行，请先停止后再应用壁纸修改。",
        onDiagnostic: (@Sendable (WallpaperDiagnosticEvent) -> Void)? = nil
    ) {
        self.isHostBusy = isHostBusy
        self.hostBusyMessage = hostBusyMessage
        self.onDiagnostic = onDiagnostic
    }

    public static let standalone = WallpaperHostHooks()
}

import Foundation

/// 「快捷指令」里的「开始投屏」运行一次之后的答复（`CastController.castForShortcut()`）。回给「快捷指令」的
/// 那一句在 `CastCopy`；原始值是记进诊断记录的那个词（`shortcut.run outcome=`），定了就不改。
public enum ShortcutCastAnswer: String, Sendable, Equatable, CaseIterable {
    /// 已经在投了：没动它。
    case casting
    /// 已经有一次投屏正在连接：没动它。
    case connecting
    /// 没有上次用过的车机可投。
    case noCar = "no_car"
    /// 配件证书这一刻读不出来（手机重启之后还没解锁过）：没办。
    case locked
    /// 没有配件证书：没办。
    case noCertificate = "no_certificate"
    /// 开始了：一次投屏已经起来（直接投、带着热点去连），不等出画面。
    case started
    /// 车机不在网络上：正经蓝牙找它、向它要热点，要到了自己开投；这时还没有投屏。
    case searching
    /// 车机此刻不在网络上：记着它，出现就投。
    case waiting
    /// 没能开始。
    case notStarted = "not_started"
}

/// 「快捷指令」里的「后台保活试验」运行一次之后的答复（`CastController.probeKeepAliveForShortcut()`）。
/// 原始值是没办的那一笔记录里的原因（`shortcut.probe state=not_taken reason=`）。
public enum ShortcutProbeAnswer: String, Sendable, Equatable, CaseIterable {
    /// 这个组合里没接保活：试不了。
    case unavailable = "unwired"
    /// 有一次投屏、正等车机出现，或者上一遍试验还没完：不另起一遍。
    case busy
    /// 开始了：之后的两分钟里每 10 秒记一笔。
    case started
}

extension ShortcutCastAnswer {
    /// 这一种答复是不是「没办成」。「快捷指令」只在没办成时把原因显示出来：自动化在跑的时候，办成了（开了投、
    /// 正在找车机、正等它出现、本来就在投）不打扰。
    public var isFailure: Bool {
        switch self {
        case .noCar, .locked, .noCertificate, .notStarted: return true
        case .casting, .connecting, .started, .searching, .waiting: return false
        }
    }
}

extension ShortcutProbeAnswer {
    /// 没起成（没接保活、有别的在办）都算没办成。
    public var isFailure: Bool { self != .started }
}

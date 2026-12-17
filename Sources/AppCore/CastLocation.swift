import CastLinkPorts
import Foundation

/// 「通话期间保持运行」选着「使用定位」（`CastSettings.CallKeepAlive.location`）的那一遍投屏：这一刻开不开得了定位。
///
/// 真去开定位的那一头在 App 里（只在苹果平台上编），开之前照这里问一句；没开成的原因记进诊断
/// （`app.keepalive.location state=skipped reason=…`）。
public enum CastLocationStart: Equatable, Sendable {
    /// 开。
    case start
    /// 不开。`reason`：`no_background_mode`——`Info.plist` 的后台模式里没声明「定位」；`auth`——没有定位权限
    /// （不许用、还没问过）；`background`——只有「使用 App 期间」而 App 在后台。
    case skip(reason: String)

    /// - Parameters:
    ///   - access: 这个 App 的定位权限此刻是哪一种。
    ///   - appInBackground: App 此刻在不在后台。
    ///   - declaresBackgroundMode: `Info.plist` 的后台模式里有没有「定位」。没有的话一律不开：打开后台定位的
    ///     那一句会让 App 当场被系统结束，所以先看它。
    ///
    /// 只有「使用 App 期间」而 App 在后台的不开：系统只许这种权限的 App 在被使用时新开定位，在后台开的那一下
    /// 不作数。等 App 回到前台再开（在前台开起来的，退到后台接着用）。「始终」的在后台也开。
    public static func decide(
        access: LocationAccess, appInBackground: Bool, declaresBackgroundMode: Bool
    ) -> CastLocationStart {
        guard declaresBackgroundMode else { return .skip(reason: "no_background_mode") }
        switch access {
        case .denied, .undetermined:
            return .skip(reason: "auth")
        case .whenInUse:
            return appInBackground ? .skip(reason: "background") : .start
        case .always:
            return .start
        }
    }
}

/// 「通话期间保持运行」里「使用定位」那一档的定位权限几时去问（系统的弹窗）。真去问的那一头在 App 里（只在苹果平台上编），问之前
/// 照这里问一句。
///
/// 规矩：
/// - 只有权限还是「没问过」才问；已经有答案的（给了、拒了）什么都不做。
/// - App 在后台时不问——系统在后台不弹窗——留到 App 回到前台的那一下。
/// - 在后台开的那一遍投屏想问而没问成，App 回到前台之前它已经投完了：那一问作废。不然用户之后打开 App，没有
///   投屏在等定位，却凭空弹出定位权限的询问。用户自己点出来的那一问不跟着作废。
/// - 问过了、系统还没给答案（询问弹着）：投屏起头的那一问不再叠一遍。答案来了就不算「问过」——选了「仅此
///   一次」的，到期之后权限变回「没问过」，下一遍投屏照样要问。
/// - 用户点出来的那一问不被「问过了还没答」挡住：询问弹着的时候人点不到我们的按钮，点得到就说明没弹出来。
public struct CastLocationAsking: Equatable, Sendable {
    /// 谁要问。
    public enum Asker: Hashable, Sendable {
        /// 用户在设置里点出来的（选了「使用定位」、点「允许使用定位」）。
        case user
        /// 选着「使用定位」的一遍投屏开始了。
        case cast
    }

    /// 问过了、系统还没给答案。
    private var outstanding = false
    /// 在后台想问而没问成、留到回前台的：是谁要问的。
    private var waiting: Set<Asker> = []

    public init() {}

    /// 有人要问权限。返回这一刻该不该去问。
    public mutating func wanted(by asker: Asker, access: LocationAccess, appInBackground: Bool) -> Bool {
        guard access == .undetermined else {
            answered()
            return false
        }
        if asker == .cast, outstanding { return false }
        if appInBackground {
            waiting.insert(asker)
            return false
        }
        waiting = []
        outstanding = true
        return true
    }

    /// 那一遍投屏完了：它留着没问成的那一问作废。
    public mutating func castEnded() {
        waiting.remove(.cast)
    }

    /// 权限变了：有了答案，之前问的那一回就算过去了。
    public mutating func accessChanged(to access: LocationAccess) {
        if access != .undetermined { answered() }
    }

    /// App 回到前台。返回这一刻该不该去问：有留着没问成的才问。
    public mutating func becameActive(access: LocationAccess) -> Bool {
        guard !waiting.isEmpty else { return false }
        let user = waiting.contains(.user)
        waiting = []
        guard access == .undetermined else {
            answered()
            return false
        }
        if !user, outstanding { return false }
        outstanding = true
        return true
    }

    private mutating func answered() {
        outstanding = false
        waiting = []
    }
}

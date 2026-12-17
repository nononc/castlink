import Foundation

/// 这个 App 的定位权限此刻是哪一种。只分界面要分得开的四种，不带任何位置。
///
/// 用到它的只有设置里「通话期间保持运行」的「使用定位」那一档：选着它的那一遍投屏从开投到收场一直开着定位，
/// 系统不把后台的 App 挂起。开投时 App 在前台，「使用 App 期间」就够；没权限的这一档不生效——界面要当场说
/// 出来，不然用户选了，以为管用，通话一长照样被挂起。开不开得了的那一句在 `CastLocationStart`（AppCore）。
public enum LocationAccess: String, Sendable, Equatable, CaseIterable {
    /// 「始终」：在前台、在后台都开得了。
    case always
    /// 「使用 App 期间」（「仅此一次」也算）：App 在前台时开得了，开起来之后退到后台接着用；在后台新开不了。
    case whenInUse
    /// 不许用：用户拒了、设备受管不让改，或者整机的定位服务关着。
    case denied
    /// 还没问过。
    case undetermined
}

/// 定位权限这一头，苹果平台上的实现去问系统；这里只说界面要它会什么。
public protocol LocationAccessing: Sendable {
    /// 订上：先给一次现在的，之后每变一次给一次，都在主线程上叫（头一次可以晚一拍，不保证在这一句返回之前）。
    /// 再订一次换掉上一个。
    func observe(_ onChange: @escaping @Sendable (LocationAccess) -> Void)
    /// 去问权限（系统的弹窗）：没问过的问「使用 App 期间」。不等结果——答了之后从 `observe` 那里来。已经有
    /// 答案的、系统不再弹的，什么都不发生。
    func request()
}

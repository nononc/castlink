import Foundation

/// 这个 App 的定位权限此刻是哪一种。只分界面要分得开的四种，不带任何位置。
///
/// 用到它的只有实验功能「通话期间的处理」的「通话时使用定位」：电话多半是 App 退到后台之后来的，系统只许有
/// 「始终」权限的 App 在后台新开定位，别的三种这一档都不生效——界面要当场说出来，不然用户选了、给了「使用
/// 期间」，以为管用，通话时照样被冻住。
public enum LocationAccess: String, Sendable, Equatable, CaseIterable {
    /// 「始终」：这一档管用。
    case always
    /// 「使用 App 期间」（「仅此一次」也算）：在后台开不了。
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
    /// 去问权限（系统的弹窗）：没问过的先问「使用 App 期间」，答应了接着问「始终」。不等结果——答了之后从
    /// `observe` 那里来。已经有答案的、系统不再弹的，什么都不发生。
    func request()
}

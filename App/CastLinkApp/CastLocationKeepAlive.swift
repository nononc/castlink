import CastLinkAppCore
import CastLinkPorts
import Foundation

#if canImport(UIKit)
import CoreLocation
import UIKit

/// 设置里的「通话期间保持运行」选着「使用定位」（`CastSettings.CallKeepAlive.location`）的那一遍投屏：从开投到
/// 收场一直开着定位，系统不把后台的 App 挂起。这一遍开不开由控制器说（实际开投时带着那一刻设置里的值，经
/// `LiveKeepAlive.castKeepsRunningDuringCalls` 到这里的 `castBegan` / `castEnded`）；快捷指令在后台等车的
/// 那一段没有投屏，不会来叫。
///
/// 为什么是定位：通话把保活的静音打断，系统给后台的那几十秒用完 App 就被冻住，画面跟着停。声明了「定位」后台
/// 模式的 App 只要定位开着就不会被冻。苹果的文档里是这么写的（`developer.apple.com/documentation/corelocation/`
/// 下）：
/// - `handling-location-updates-in-the-background`：后台的 App 会被挂起；可以请系统在定位服务开着的时候
///   不挂起它。
/// - `clauthorizationstatus/authorizedwheninuse`：「使用期间」只能在 App 正被使用时开，要在后台接着用得趁那时候
///   开好；`…/authorizedalways`：「始终」= 随时可以开定位服务。
/// - `cllocationmanager/allowsbackgroundlocationupdates`：后台模式里没声明 `location` 而把它设成 true，App 当场
///   被结束。
/// - `clbackgroundactivitysession`（iOS 17 起）：拿着它的 App 在后台算「使用中」，「使用期间」权限的 App 靠它
///   接着收位置。
///
/// **在前台开、一直开到投完**，不等电话来了才开。原先的做法（实验功能「通话期间的处理」的「通话时使用定位」）是
/// 静音被通话打断之后才开，那时 App 多半在后台。真机上接收端是浏览器的四通电话，定位都在静音被打断后 3.1～3.2 秒
/// 开起来、权限是「始终」、位置照来：一通 79 秒从头到尾没被冻，另三通照样在后台时间到点（约 36 秒）之后被冻。
/// 系统是在静音被打断后约 4.4 秒开始倒数那 30 秒的，定位每一通都比它早，所以不是开得晚——在后台新开的定位
/// 保不保得住，系统说了算，文档也没许过。在前台开起来、退到后台接着用，才是文档写明的用法。
/// 车上试过一遍（亿连，定位随开投在前台开起来）：两通电话，静音被打断之后 50 秒、75 秒，都没被冻，后台时间
/// 一直是不限。看的都是通话期间还有没有 `process.frozen`。
///
/// **在后台开的投（快捷指令）保不住，除非这一遍里 App 到过前台。** 那种投屏定位也是在后台开的（权限「始终」
/// 才开得了）。真机上两遍：一遍开投之后、来电之前用户打开过 App 又退出去，之后 121 秒、45 秒两通都没被冻；
/// 另一遍从头到尾没到过前台，位置照来（每秒一次），可通话把静音打断 30 秒后后台任务到点、App 照样被冻了
/// 107 秒。和上面是一回事：系统认的是「在前台用着、退到后台接着用」，在后台新开的不算数。这里没有办法替
/// 用户把 App 带到前台；那种投屏要保得住，得在开投之后打开一次 App。
///
/// **光开着定位不够，还要照下面三条配**（苹果工程师在开发者论坛 `developer.apple.com/forums/thread/726945` 的
/// 答复：iOS 16.4 起，配得不够的 App 在后台照样可能被挂起）：精度要百米或更高（按数值是 1000 米以内）、不设
/// 距离过滤、或者亮出后台定位的指示（状态栏上那一块）。真机上的头一版用的是最粗的精度（三公里）：一通 64 秒的
/// 电话，定位开着、权限是「始终」、来了 35 次位置，App 照样被冻了 27.9 秒，和不开定位一样。所以三条都照做。
///
/// 守的几条：
/// - **位置本身一个字都不读、不记**：回调里只数来了几次。
/// - **只在开着这一项的那一遍投屏里开**，投完就关。
/// - **开之前照 `CastLocationStart` 问一句**：后台模式里没有「定位」的不开（打开后台定位的那一句会让 App 当场
///   崩）；没权限的不开；只有「使用期间」而 App 在后台的（快捷指令、蓝牙在后台开的投）不开，等 App 回到前台
///   再开。
/// - **只要「使用 App 期间」**：定位是在前台开的，这一种权限就够，不去要「始终」。这一项默认开着，所以多半是
///   头一次开投那一刻问的；用户在设置里把它重新打开的那一下也问（`request`）。App 在后台时不问——系统在后台
///   不弹窗——留到 App
///   下一次回到前台时问；那一遍投屏在这之前已经投完了的，那一问作废（不然用户之后打开 App，没有投屏在等
///   定位，却凭空弹出询问）。几时问、几时作废照 `CastLocationAsking`（AppCore，有用例看着）。
///
/// 同一个东西也是界面问定位权限的那一头（`LocationAccessing`）：设置里这一项开着而没有权限时，那一组要当场说
/// 这一项不生效；用户打开它的那一下、点「允许使用定位」的那一下，从这里去问。界面订上的那一下就要知道现在的
/// 权限，所以定位管理器在那时建——建它不弹窗、不开定位。
///
/// 记的是 `app.keepalive.location`：`state=asked for=whenInUse`（问了权限）、
/// `state=began auth=… app=… session=… precise=…`（开了；`app` 是那一刻 App 在前台还是后台，`session` 是有没有
/// 拿着后台活动会话，`precise` 是系统设置里这个 App 的「精确位置」开没开）、`state=skipped reason=auth|background|no_background_mode auth=…`（这一刻没开成；同一个原因连着
/// 只记一笔）、`state=failed code=…`（系统报的错，只记那个数；一遍里只留前 3 笔）、
/// `state=ended updates=… failures=…`（关了；这一遍来了几次位置、报了几次错）。`auth` 是 `always`、`whenInUse`、
/// `denied`、`restricted`、`undetermined` 之一。这一项关着的那一遍什么都不记。
final class CastLocationKeepAlive: LocationAccessing {
    static let topic = "app.keepalive.location"

    private let worker: Worker

    init(notes: (any DiagnosticNotes)?) {
        worker = Worker(notes: notes)
    }

    func observe(_ onChange: @escaping @Sendable (LocationAccess) -> Void) {
        DispatchQueue.main.async { [worker] in
            MainActor.assumeIsolated { worker.observe(onChange) }
        }
    }

    func request() {
        DispatchQueue.main.async { [worker] in
            MainActor.assumeIsolated { worker.requestByUser() }
        }
    }

    /// 开投的那一刻叫（设置里选着「使用定位」才叫）：开定位，一直开到 `castEnded`。这一刻开不成的（没权限、在后台）
    /// 记着要开，权限给了、App 回到前台时再开。
    func castBegan() {
        DispatchQueue.main.async { [worker] in
            MainActor.assumeIsolated { worker.castBegan() }
        }
    }

    /// 投完了：关定位。没开着的什么都不做。
    func castEnded() {
        DispatchQueue.main.async { [worker] in
            MainActor.assumeIsolated { worker.castEnded() }
        }
    }

    /// 真去碰定位的那一头。定位管理器要在主线程上建、在主线程上用（回调也回到那里），所以整个钉在主线程。
    @MainActor
    private final class Worker: NSObject, CLLocationManagerDelegate {
        private let notes: (any DiagnosticNotes)?
        /// 界面订着的那一个：权限每变一次叫一次。
        private var onChange: (@Sendable (LocationAccess) -> Void)?
        private var manager: CLLocationManager?
        /// 这一遍投屏要开着定位（从 `castBegan` 到 `castEnded`）。
        private var wanted = false
        /// 定位真开着。
        private var updating = false
        /// 后台活动会话（`CLBackgroundActivitySession`，iOS 17 起才有，所以按 `Any` 拿着）。
        private var session: Any?
        /// 这一遍来了几次位置（只数，不读）、系统报了几次错。
        private var updates = 0
        private var failures = 0
        /// 上一笔「没开成」记的是哪个原因：同一个原因连着的不再记。
        private var skipped: String?
        /// 权限几时去问、在后台没问成的留到几时（`CastLocationAsking`，AppCore 里，有用例看着）。
        private var asking = CastLocationAsking()
        private var activeObserver: (any NSObjectProtocol)?

        nonisolated init(notes: (any DiagnosticNotes)?) {
            self.notes = notes
            super.init()
        }

        private func locationManager() -> CLLocationManager {
            if let manager { return manager }
            let created = CLLocationManager()
            created.delegate = self
            // 这三样是系统保着 App 不被挂起的条件（见类型说明），不是为了定得准：改粗、加距离过滤都会保不住。
            created.desiredAccuracy = kCLLocationAccuracyHundredMeters
            created.distanceFilter = kCLDistanceFilterNone
            created.showsBackgroundLocationIndicator = true
            created.pausesLocationUpdatesAutomatically = false
            manager = created
            return created
        }

        private static func word(_ status: CLAuthorizationStatus) -> String {
            switch status {
            case .authorizedAlways: return "always"
            case .authorizedWhenInUse: return "whenInUse"
            case .denied: return "denied"
            case .restricted: return "restricted"
            case .notDetermined: return "undetermined"
            @unknown default: return "unknown"
            }
        }

        private static func access(_ status: CLAuthorizationStatus) -> LocationAccess {
            switch status {
            case .authorizedAlways: return .always
            case .authorizedWhenInUse: return .whenInUse
            case .notDetermined: return .undetermined
            // 「不许用」里包着整机的定位服务关着的那一种（系统这时报的就是它）。
            case .denied, .restricted: return .denied
            @unknown default: return .denied
            }
        }

        func observe(_ onChange: @escaping @Sendable (LocationAccess) -> Void) {
            self.onChange = onChange
            onChange(Self.access(locationManager().authorizationStatus))
        }

        func requestByUser() {
            ask(for: .user)
        }

        /// 还没问过的问「使用 App 期间」；已经有答案的什么都不做。问不问、几时问照 `CastLocationAsking`：App 在
        /// 后台时不问（系统在后台不弹窗），留到 App 回到前台的那一下（`becameActive`）。
        private func ask(for asker: CastLocationAsking.Asker) {
            let manager = locationManager()
            let inBackground = UIApplication.shared.applicationState == .background
            let access = Self.access(manager.authorizationStatus)
            if asking.wanted(by: asker, access: access, appInBackground: inBackground) {
                requestAccess(manager)
            } else if inBackground {
                watchForBecomingActive()
            }
        }

        private func requestAccess(_ manager: CLLocationManager) {
            notes?.note(CastLocationKeepAlive.topic, ["state": "asked", "for": "whenInUse"])
            manager.requestWhenInUseAuthorization()
        }

        private func watchForBecomingActive() {
            guard activeObserver == nil else { return }
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameActive() }
            }
        }

        /// App 回到前台：在后台没问成的权限这时候问；这一遍要开而还没开着的（在后台开的投、只有「使用期间」）
        /// 这时候开。
        private func becameActive() {
            guard let manager else { return }
            if asking.becameActive(access: Self.access(manager.authorizationStatus)) {
                requestAccess(manager)
            }
            startIfAllowed()
        }

        func castBegan() {
            wanted = true
            skipped = nil
            watchForBecomingActive()
            ask(for: .cast)
            startIfAllowed()
        }

        private func startIfAllowed() {
            guard wanted, !updating else { return }
            let manager = locationManager()
            let auth = Self.word(manager.authorizationStatus)
            let declared = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes")
            let backgroundModes = declared as? [String] ?? []
            let inBackground = UIApplication.shared.applicationState == .background
            let decision = CastLocationStart.decide(
                access: Self.access(manager.authorizationStatus), appInBackground: inBackground,
                declaresBackgroundMode: backgroundModes.contains("location"))
            if case .skip(let reason) = decision {
                if skipped != reason {
                    skipped = reason
                    notes?.note(
                        CastLocationKeepAlive.topic, ["state": "skipped", "reason": reason, "auth": auth])
                }
                return
            }
            updating = true
            skipped = nil
            updates = 0
            failures = 0
            manager.allowsBackgroundLocationUpdates = true
            manager.startUpdatingLocation()
            if #available(iOS 17.0, *) { session = CLBackgroundActivitySession() }
            // 「精确位置」关着的（系统只给几公里的粗位置）记下来：系统保着 App 不被挂起的条件里有一条是精度，
            // 这种时候保不保得住只能靠后台定位指示那一条，读记录的人要知道是哪一种。
            notes?.note(
                CastLocationKeepAlive.topic,
                [
                    "state": "began", "auth": auth, "app": inBackground ? "background" : "foreground",
                    "session": session == nil ? "0" : "1",
                    "precise": manager.accuracyAuthorization == .fullAccuracy ? "1" : "0",
                ])
        }

        func castEnded() {
            wanted = false
            skipped = nil
            asking.castEnded()
            stop()
        }

        private func stop() {
            guard updating, let manager else { return }
            updating = false
            manager.stopUpdatingLocation()
            manager.allowsBackgroundLocationUpdates = false
            if #available(iOS 17.0, *), let held = session as? CLBackgroundActivitySession {
                held.invalidate()
            }
            session = nil
            notes?.note(
                CastLocationKeepAlive.topic,
                ["state": "ended", "updates": "\(updates)", "failures": "\(failures)"])
        }

        private func authorizationChanged() {
            guard let manager else { return }
            let status = manager.authorizationStatus
            onChange?(Self.access(status))
            asking.accessChanged(to: Self.access(status))
            switch status {
            case .authorizedAlways, .authorizedWhenInUse:
                // 这一遍正等着开而之前没权限的，这时候开。
                startIfAllowed()
            default:
                // 开着的时候权限没了（用户收走了；「仅此一次」到期又变回没问过）：系统已经不给位置了，这里跟着
                // 关掉、记一笔——不然手上还记着「开着」，权限再给的时候上面那一条不会重新开。
                stop()
            }
        }

        nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            MainActor.assumeIsolated { authorizationChanged() }
        }

        nonisolated func locationManager(
            _ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]
        ) {
            let count = locations.count
            MainActor.assumeIsolated { updates += count }
        }

        nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
            let code = (error as NSError).code
            MainActor.assumeIsolated { failed(code: code) }
        }

        /// 「一时定不出位置」这种错会一连来好多次：一遍里只记前 3 笔，总数在 `ended` 那一笔里。
        private func failed(code: Int) {
            guard updating else { return }
            failures += 1
            if failures <= 3 {
                notes?.note(CastLocationKeepAlive.topic, ["state": "failed", "code": "\(code)"])
            }
        }
    }
}
#endif

#if !canImport(UIKit)
/// 没有 UIKit 的平台上占个位：什么都不做，权限也不报（界面那一组照平常画）。
final class CastLocationKeepAlive: LocationAccessing {
    init(notes: (any DiagnosticNotes)?) {}
    func castBegan() {}
    func castEnded() {}
    func observe(_ onChange: @escaping @Sendable (LocationAccess) -> Void) {}
    func request() {}
}
#endif

import CastLinkAppCore
import CastLinkPorts
import Foundation

#if canImport(UIKit)
import CoreLocation
import UIKit

/// 静音让着通话的那一段拿定位顶着，系统不把 App 挂起（`KeepAliveStandIn`）。实验功能「通话期间的处理」选了
/// 「通话时使用定位」才会被叫到——什么时候顶上、什么时候走是规则定的（`BackgroundKeepAlive`）。
///
/// 为什么是定位：通话把保活的静音打断，系统给后台的那几十秒用完 App 就被冻住。声明了「定位」后台模式的 App
/// 只要定位开着就不会被冻（导航 App 通话时照常跑，靠的就是它）。**这一条真机上还没验过**：验的时候看通话
/// 期间还有没有 `process.frozen`。
///
/// 守的几条：
/// - **位置本身一个字都不读、不记**：回调里只数来了几次。
/// - **只在规则叫的那一段开**，电话挂了、静音播起来就关：定位费电。精度要最粗的一档（三公里，用不着卫星）。
/// - **打开后台定位之前先看 `Info.plist` 的后台模式里有没有「定位」**：没有的话系统在那一句上让 App 当场崩。
/// - **要「始终」权限**才能在后台开起来：电话多半是 App 在后台时来的，只有「使用期间」的话系统不让在后台新开
///   定位。权限在开投那一刻备（`prepare`）：没问过的先问「使用期间」，答应了接着问「始终」。在后台开的投
///   （快捷指令、蓝牙）当时问不了——系统在后台不弹窗——留到 App 下一次回到前台时问；一次都没问过的 App 在
///   系统设置里没有「位置」那一栏，用户自己也给不了。问之前先看这一档还选着没有。
///
/// 记的是 `app.keepalive.location`：`state=asked for=whenInUse|always`（问了权限）、`state=began auth=… app=…`
/// （开了；`app` 是那一刻 App 在前台还是后台）、`state=skipped reason=auth|no_background_mode auth=…`（没开成）、
/// `state=failed code=…`（系统报的错，只记那个数；一段里只留前 3 笔）、`state=ended updates=… failures=…`（关了；
/// 这一段来了几次位置、报了几次错）。`auth` 是 `always`、`whenInUse`、`denied`、`restricted`、`undetermined` 之一。
final class LocationStandIn: KeepAliveStandIn {
    static let topic = "app.keepalive.location"

    private let worker: Worker

    /// - Parameter isWanted: 实验功能里这一档这会儿选着没有。问权限之前现问：没选着的不弹窗。
    init(notes: (any DiagnosticNotes)?, isWanted: @escaping @Sendable () -> Bool) {
        worker = Worker(notes: notes, isWanted: isWanted)
    }

    /// 开投的那一刻叫：把权限备好。已经有答案（给了、拒了）的什么都不做。
    func prepare() async {
        await worker.prepare()
    }

    func begin() {
        DispatchQueue.main.async { [worker] in
            MainActor.assumeIsolated { worker.begin() }
        }
    }

    func end() {
        DispatchQueue.main.async { [worker] in
            MainActor.assumeIsolated { worker.end() }
        }
    }

    /// 真去碰定位的那一头。定位管理器要在主线程上建、在主线程上用（回调也回到那里），所以整个钉在主线程。
    @MainActor
    private final class Worker: NSObject, CLLocationManagerDelegate {
        private let notes: (any DiagnosticNotes)?
        private let isWanted: @Sendable () -> Bool
        private var manager: CLLocationManager?
        /// 规则叫了顶上、还没叫走。
        private var wanted = false
        /// 定位真开着。
        private var updating = false
        /// 这一段来了几次位置（只数，不读）、系统报了几次错。
        private var updates = 0
        private var failures = 0
        /// 这一次运行里问过了（各一回）：系统对同一句只弹一回，不反复去问、不反复记。
        private var askedForWhenInUse = false
        private var askedForAlways = false
        /// 在后台时想问而没问成：App 一回到前台就问。
        private var asksWhenActive = false
        private var activeObserver: (any NSObjectProtocol)?

        nonisolated init(notes: (any DiagnosticNotes)?, isWanted: @escaping @Sendable () -> Bool) {
            self.notes = notes
            self.isWanted = isWanted
            super.init()
        }

        private func locationManager() -> CLLocationManager {
            if let manager { return manager }
            let created = CLLocationManager()
            created.delegate = self
            created.desiredAccuracy = kCLLocationAccuracyThreeKilometers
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

        func prepare() {
            ask(locationManager())
        }

        /// 照现在的权限问下一步：没问过的问「使用期间」；只有「使用期间」的问「始终」。各一回——定位管理器一建好
        /// 系统就会报一次现在的权限（走到 `authorizationChanged`），和开投那一下撞在一起会问两遍。
        ///
        /// App 在后台时不问：系统在后台不弹窗，这时候问了等于把这一次运行里的那一回用掉，回到前台也不再弹。
        /// 留到 App 回到前台的那一下再问（`becameActive`）。
        private func ask(_ manager: CLLocationManager) {
            guard isWanted() else { return }
            guard UIApplication.shared.applicationState != .background else {
                askWhenActive()
                return
            }
            switch manager.authorizationStatus {
            case .notDetermined:
                guard !askedForWhenInUse else { return }
                askedForWhenInUse = true
                notes?.note(LocationStandIn.topic, ["state": "asked", "for": "whenInUse"])
                manager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse:
                guard !askedForAlways else { return }
                askedForAlways = true
                notes?.note(LocationStandIn.topic, ["state": "asked", "for": "always"])
                manager.requestAlwaysAuthorization()
            default:
                break
            }
        }

        private func askWhenActive() {
            asksWhenActive = true
            guard activeObserver == nil else { return }
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameActive() }
            }
        }

        private func becameActive() {
            guard asksWhenActive, let manager else { return }
            asksWhenActive = false
            ask(manager)
        }

        func begin() {
            wanted = true
            startIfAllowed()
        }

        private func startIfAllowed() {
            guard wanted, !updating else { return }
            let manager = locationManager()
            let auth = Self.word(manager.authorizationStatus)
            let declared = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes")
            let backgroundModes = declared as? [String] ?? []
            guard backgroundModes.contains("location") else {
                notes?.note(
                    LocationStandIn.topic, ["state": "skipped", "reason": "no_background_mode", "auth": auth])
                return
            }
            switch manager.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse:
                break
            default:
                notes?.note(LocationStandIn.topic, ["state": "skipped", "reason": "auth", "auth": auth])
                return
            }
            updating = true
            updates = 0
            failures = 0
            manager.allowsBackgroundLocationUpdates = true
            manager.startUpdatingLocation()
            let inBackground = UIApplication.shared.applicationState == .background
            notes?.note(
                LocationStandIn.topic,
                ["state": "began", "auth": auth, "app": inBackground ? "background" : "foreground"])
        }

        func end() {
            wanted = false
            guard updating, let manager else { return }
            updating = false
            manager.stopUpdatingLocation()
            manager.allowsBackgroundLocationUpdates = false
            notes?.note(
                LocationStandIn.topic, ["state": "ended", "updates": "\(updates)", "failures": "\(failures)"])
        }

        private func authorizationChanged() {
            guard let manager else { return }
            // 刚答应了「使用期间」：接着问「始终」。规则正等着顶上而之前没权限的，这时候开——还是没权限的不再
            // 走一遍（定位管理器一建好系统就报一次现在的权限，那一遍只会把「没开成」再记一笔）。
            ask(manager)
            switch manager.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse: startIfAllowed()
            default: break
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

        /// 「一时定不出位置」这种错会一连来好多次：一段里只记前 3 笔，总数在 `ended` 那一笔里。
        private func failed(code: Int) {
            guard updating else { return }
            failures += 1
            if failures <= 3 {
                notes?.note(LocationStandIn.topic, ["state": "failed", "code": "\(code)"])
            }
        }
    }
}
#endif

import CastLinkPorts
import Foundation

/// 一通车载会话开着的时候看着：我们的进程是不是被冻过、冻了多久
/// （`CarPlaySameDeviceConfig.watchesForFreeze`、`recallsPhoneAfterFreeze`）。
///
/// 每秒一只闹钟。进程被冻住再醒来，过期的那一只晚到——晚了多久就是冻了多久（比真的最多少一秒；认法和
/// `FreezeWatch` 一样，用的是 `Overslept`）。晚了 `threshold` 以上叫一声 `onWake`，然后照常接着看：一次投屏里
/// 冻几回认几回。
///
/// 整机深睡认不出（那只钟是停的，闹钟不会晚），也不用认：那时候手机那一头同样没在发。
///
/// `process.frozen` 还是只有 `FreezeWatch` 记；这里只管叫那一声，叫了之后做什么、记什么是用它的人的事。
final class FreezeLookout: @unchecked Sendable {
    /// 隔多久看一次。
    static let every = TimeSpan.seconds(1)

    private let clock: any TimeSource
    private let threshold: TimeSpan
    private let onWake: @Sendable (_ frozen: TimeSpan) -> Void
    private let lock = NSLock()
    private var state = State.fresh
    private var timer: (any CancelToken)?

    private enum State {
        case fresh
        case looking
        case stopped
    }

    /// - Parameters:
    ///   - threshold: 冻了这么久以上才叫。
    ///   - onWake: 在闹钟的那个线程上叫，要很快返回；`frozen` 是晚了多久。
    init(clock: any TimeSource, threshold: TimeSpan, onWake: @escaping @Sendable (_ frozen: TimeSpan) -> Void)
    {
        self.clock = clock
        self.threshold = threshold
        self.onWake = onWake
    }

    deinit { timer?.cancel() }

    /// 开始看。已经在看、已经停过的，什么都不做（一个只用一次）。
    func start() {
        let began = lock.withLock { () -> Bool in
            guard state == .fresh else { return false }
            state = .looking
            return true
        }
        if began { arm() }
    }

    /// 不看了。之后不再叫 `onWake`。
    func stop() {
        let pending = lock.withLock { () -> (any CancelToken)? in
            state = .stopped
            defer { timer = nil }
            return timer
        }
        pending?.cancel()
    }

    private func arm() {
        let due = clock.now().adding(Self.every)
        let token = clock.schedule(after: Self.every) { [weak self] in self?.looked(due: due) }
        let stale = lock.withLock { () -> Bool in
            guard state == .looking else { return true }
            timer = token
            return false
        }
        if stale { token.cancel() }
    }

    private func looked(due: Instant) {
        guard lock.withLock({ state == .looking }) else { return }
        if let late = Overslept.lateness(due: due, now: clock.now()), late.nanos >= threshold.nanos {
            onWake(late)
        }
        arm()
    }
}

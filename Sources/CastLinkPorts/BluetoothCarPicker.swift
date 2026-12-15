import Foundation

/// 听到好几台「像车机」的设备时，先连哪一台。
///
/// 规矩：
/// - **先连广播里直接带着那个服务的。** 只是名字像车机的（车上另有一台同名的普通蓝牙、车机的免提那一路）
///   要等 `nameOnlyGrace` 过了才轮到——先让带着服务的那一台有机会被听到。
/// - **「记没记过这一台」和「要不要去连」是两回事。** 同一台的广播会来很多次，名字、服务标识、能不能连都可能
///   在后来的包里才定：头一包说不可连、后面可连了，照样能连上；每一台各样都记最新的一次。
/// - 这一轮里连过的不再连；连上发现没有那个服务的，这个进程里之后几轮也不再连（`Memory`）；连不上的最多再试
///   `connectFailuresAllowed` 次。
/// - **认得的那一台不因为没连上就不再连。** 对上了点名那一台记号的（记着的车机：以前连上过、要到过热点）不是
///   「不对的设备」，没连上过几回之后几轮照旧去连；上面那一条防的是同名的别的设备。
///
/// 里面认设备用的 `key` 是扫描的人给的标识，只在内存里，不落盘、不进记录。
public struct BluetoothCarPicker: Sendable {
    /// 只凭名字像车机的，从开始听起要先让这么久。
    public static let nameOnlyGrace = TimeSpan.seconds(2)
    /// 同一台接连连不上，这个进程里最多连这么多次（中间连上过一回的从头数）。
    public static let connectFailuresAllowed = 2

    /// 这个进程里连过之后「不用再连」的那几台，跨几轮探测留着：预约没用掉（一个字节都没写）会再听一轮，
    /// 不记着的话每一轮都会先去连同一台不对的设备。
    public final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var lacking: Set<String> = []
        private var failures: [String: Int] = [:]

        public init() {}

        /// 连上了，下面没有那个服务。
        public func lacksService(_ key: String) {
            lock.withLock { _ = lacking.insert(key) }
        }

        /// 没连上（连接失败、超时）。
        public func connectFailed(_ key: String) {
            lock.withLock { failures[key, default: 0] += 1 }
        }

        /// 连上了：之前没连上的那几回不算了。
        public func connected(_ key: String) {
            lock.withLock { failures[key] = nil }
        }

        /// - Parameter known: 这一台对上了点名那一台的记号：没连上过几回不算数，只看有没有那个服务。
        public func skips(_ key: String, known: Bool = false) -> Bool {
            lock.withLock {
                lacking.contains(key)
                    || !known && failures[key, default: 0] >= BluetoothCarPicker.connectFailuresAllowed
            }
        }
    }

    private struct Seen {
        var order: Int
        var lastHeard: Instant
        var looksLikeCar = false
        var advertisesService = false
        var availability: (connectable: Bool, at: Instant)?
        var known = false
    }

    private let memory: Memory
    private var seen: [String: Seen] = [:]
    private var tried: Set<String> = []
    private var listeningSince: Instant
    private var repeatsAdvertisements = true

    public init(memory: Memory = Memory(), listeningSince: Instant) {
        self.memory = memory
        self.listeningSince = listeningSince
    }

    /// 连过一台之后回头接着听：让先的那一段重新起算。后台扫描不能指望系统重报同一台。
    public mutating func resumed(at now: Instant, repeatsAdvertisements: Bool = true) {
        listeningSince = now
        self.repeatsAdvertisements = repeatsAdvertisements
    }

    /// 只凭名字像车机的什么时候可以连。
    public var graceEnds: Instant { listeningSince.adding(Self.nameOnlyGrace) }

    /// 又听到这一台的一包。「像车机」「带着那个服务」见过一次就算；「能不能连」记最新说了的那一次
    /// （这一包没说就留着上一次的）。
    ///
    /// - Parameter known: 这一台对上了点名那一台的记号（见过一次就算）：之前没连上过几回也照连
    ///   （`Memory.skips(_:known:)`）。
    /// - Parameter at: 广播实际到达的时刻，不是补全资料的时刻。没带时刻的按当前这段刚开始听时算。
    public mutating func saw(
        key: String, looksLikeCar: Bool, advertisesService: Bool, connectable: Bool?, known: Bool = false,
        at heardAt: Instant? = nil
    ) {
        let heard = heardAt ?? listeningSince
        var entry = seen[key] ?? Seen(order: seen.count, lastHeard: heard)
        entry.lastHeard = max(entry.lastHeard, heard)
        entry.looksLikeCar = entry.looksLikeCar || looksLikeCar || advertisesService
        entry.advertisesService = entry.advertisesService || advertisesService
        if let connectable, entry.availability.map({ $0.at <= heard }) ?? true {
            entry.availability = (connectable, heard)
        }
        entry.known = entry.known || known
        seen[key] = entry
    }

    private func eligible(_ key: String, _ entry: Seen) -> Bool {
        guard entry.looksLikeCar, entry.availability?.connectable != false, !tried.contains(key),
            !memory.skips(key, known: entry.known)
        else { return false }
        // 恢复前整段让先期都没听过的陌生弱候选，前台要再听到一次。保留名字等资料，
        // 不要求新包重新带齐。只和本段的起点比：正常扫描里等让先期本身不能把候选等过期。
        return entry.advertisesService || entry.known || !repeatsAdvertisements
            || entry.lastHeard.adding(Self.nameOnlyGrace) > listeningSince
    }

    /// 现在该连哪一台；没有就是 nil。点了的那一台这一轮不会再点。
    public mutating func pick(at now: Instant) -> String? {
        let open = seen.filter { eligible($0.key, $0.value) }
        let first: ((String, Seen), (String, Seen)) -> Bool = { $0.1.order < $1.1.order }
        let chosen =
            open.filter { $0.value.advertisesService }.min(by: first)
            ?? (now >= graceEnds ? open.min(by: first) : nil)
        guard let key = chosen?.key else { return nil }
        tried.insert(key)
        return key
    }

    /// 有没有只凭名字像车机、还在让着的（要等 `graceEnds` 再问一次 `pick`）。
    public func hasNameOnlyWaiting(at now: Instant) -> Bool {
        guard now < graceEnds else { return false }
        return seen.contains { !$0.value.advertisesService && eligible($0.key, $0.value) }
    }
}

import CastLinkPorts
import Foundation

/// 通话、音频路由变化时给诊断读一眼。只数音乐，不计提示音、麦克风和我们自己垫的静音。
/// 每次接上业务口换一本账，旧写任务晚到只会碰到它自己那本；断开时不靠这里留住播放器或媒体。
public final class EasyConnMusicProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    private weak var current: Link?

    public init() {}

    func opened() -> Link {
        lock.withLock {
            number += 1
            let link = Link(number: number, owner: self)
            current = link
            return link
        }
    }

    /// `ecLink` 不同的两笔不能相减。`musicOut` 是发送成功，不代表车机真的拿到了声音焦点。
    public func fields(at now: Instant) -> [DiagnosticNote.Field] {
        let link = lock.withLock { current }
        return link?.fields(at: now.nanos) ?? [.init("ecLink", "-")]
    }

    final class Link: @unchecked Sendable {
        struct Packets {
            var total = 0
            var signal = 0
            var lastSignal: Int64?

            mutating func add(signal: Bool, at now: Int64) {
                total += 1
                if signal {
                    self.signal += 1
                    lastSignal = now
                }
            }
        }

        struct Counts {
            var received = Packets()
            var written = Packets()
            var starts = 0
            var writeFailed = false
            var writeCancelled = false
            var focus: Int?
            var focusChanges = 0
            var focusAt: Int64?
            var hold = "none"
        }

        private let number: Int
        private let owner: EasyConnMusicProbe
        private let lock = NSLock()
        private var counts = Counts()

        init(number: Int, owner: EasyConnMusicProbe) {
            self.number = number
            self.owner = owner
        }

        /// 最后一笔在途写仍持有这份计数，但不能再让实时取样读到已经拆下的连接。
        func detach() {
            owner.lock.withLock {
                if owner.current === self { owner.current = nil }
            }
        }

        func update(_ change: (inout Counts) -> Void) {
            lock.withLock { change(&counts) }
        }

        func fields(at now: Int64) -> [DiagnosticNote.Field] {
            let value = lock.withLock { counts }
            func age(_ time: Int64?) -> String {
                time.map { "\(max(0, now - $0) / 1_000_000)" } ?? "-"
            }
            return [
                .init("ecLink", "\(number)"), .init("ecFocus", value.focus.map(String.init) ?? "-"),
                .init("ecFocusN", "\(value.focusChanges)"), .init("ecFocusAgeMs", age(value.focusAt)),
                .init("ecHold", value.hold),
                .init("ecWriteFailed", value.writeFailed ? "1" : "0"),
                .init("ecWriteCancelled", value.writeCancelled ? "1" : "0"),
                .init("musicStarts", "\(value.starts)"),
                .init("musicIn", "\(value.received.total)"),
                .init("musicInSignal", "\(value.received.signal)"),
                .init("musicInSignalAgeMs", age(value.received.lastSignal)),
                .init("musicOut", "\(value.written.total)"),
                .init("musicOutSignal", "\(value.written.signal)"),
                .init("musicOutSignalAgeMs", age(value.written.lastSignal)),
            ]
        }
    }
}

import CastLinkPorts
import Foundation

/// 一条接收端会话的本机计时。只跟随真正放行的触摸，不保存触点、轨迹或报告内容。
/// 两层队列都能合并移动：合并后最早排队的时刻和实际送出的那个样本的时刻是两回事。
package final class TouchTiming: @unchecked Sendable {
    package struct Sample: Sendable {
        package let owner: TouchTiming
        fileprivate let generation: Int
        fileprivate let received: Int64
        fileprivate var oldest: Int64
        fileprivate var injected: Int64?
        fileprivate var localVideoTime = false
        fileprivate var inputMerged = 0
        fileprivate var hidMerged = 0

        package enum Queue { case input, hid }

        package mutating func replaces(_ previous: Sample?, in queue: Queue) {
            guard let previous, previous.owner === owner, previous.generation == generation else { return }
            oldest = min(oldest, previous.oldest)
            inputMerged += previous.inputMerged + (queue == .input ? 1 : 0)
            hidMerged += previous.hidMerged + (queue == .hid ? 1 : 0)
        }

        mutating func leavingInputQueue(localVideoTime: Bool) {
            injected = owner.clock.now().nanos
            self.localVideoTime = localVideoTime
        }

        /// 发送返回立刻读钟，不把等待写任务重新进 actor 的时间算进本次发送。
        package var now: Instant { owner.clock.now() }

        package func written(at end: Instant) { owner.written(self, at: end.nanos) }
    }

    /// 只有随后第一幅合格的画面才带着这张条子；清队、写失败都不会记为写成。
    package struct Picture: Sendable {
        fileprivate let generation: Int
        fileprivate let arrived: Int64
    }

    /// 稀疏直方图，不攒每次操作。前 256 ms 精确到毫秒，再长保留高 8 位（分位数取桶下界，误差 < 1%）。
    /// 最大值始终精确到毫秒；只在会话收尾时排序。
    private struct Delays {
        var count = 0
        private var largest = 0
        private var bins: [Int: Int] = [:]

        mutating func add(_ nanos: Int64) {
            let ms = Int(nanos / 1_000_000)
            let shift = max(0, Int.bitWidth - ms.leadingZeroBitCount - 8)
            bins[(ms >> shift) << shift, default: 0] += 1
            count += 1
            largest = max(largest, ms)
        }

        func fields(_ name: String) -> [DiagnosticNote.Field] {
            guard count > 0 else { return [] }
            let sorted = bins.keys.sorted()
            func percentile(_ percent: Int) -> Int {
                var left = (count * percent + 99) / 100
                for bucket in sorted {
                    left -= bins[bucket] ?? 0
                    if left <= 0 { return bucket }
                }
                return largest
            }
            return [
                .init(name + "P50Ms", "\(percentile(50))"), .init(name + "P95Ms", "\(percentile(95))"),
                .init(name + "MaxMs", "\(largest)"),
            ]
        }
    }

    private struct Totals {
        var input = Delays()
        var hid = Delays()
        var sample = Delays()
        var oldest = Delays()
        var inputMerged = 0
        var hidMerged = 0
        var nextPicture = Delays()
        var pictureWrite = Delays()
        var nextPull = Delays()
    }

    private let clock: any TimeSource
    private let lock = NSLock()
    private var totals = Totals()
    private var generation = 0
    private var closed = false
    private var waitingForPictureSince: Int64?
    private var waitingForPullSince: Int64?

    package init(clock: any TimeSource) { self.clock = clock }

    package func received() -> Sample {
        let now = clock.now().nanos
        return lock.withLock { Sample(owner: self, generation: generation, received: now, oldest: now) }
    }

    /// 换连接、离屏或取消时，不让在途的写、画面或拉帧计到下一轮。已经结清的样本仍属于这次会话。
    package func interrupt() {
        lock.withLock {
            generation &+= 1
            waitingForPictureSince = nil
            waitingForPullSince = nil
        }
    }

    private func written(_ sample: Sample, at end: Int64) {
        guard let injected = sample.injected, sample.received <= injected, injected <= end else { return }
        lock.withLock {
            guard !closed, sample.generation == generation else { return }
            totals.input.add(injected - sample.received)
            totals.hid.add(end - injected)
            totals.sample.add(end - sample.received)
            totals.oldest.add(end - sample.oldest)
            totals.inputMerged += sample.inputMerged
            totals.hidMerged += sample.hidMerged
            // 多份报告后只有一幅画面：从最早那份写成起算一次。时间相邻不表示画面是操作结果。
            if sample.localVideoTime, waitingForPictureSince == nil { waitingForPictureSince = end }
        }
    }

    /// 只对声明 videoStampedOnArrival 的源使用 PTS；积压的旧帧不能算成随后到的首幅。
    package func picture(arrivedAt stamp: Int64) -> Picture? {
        lock.withLock {
            guard !closed, let hid = waitingForPictureSince, stamp >= hid else { return nil }
            waitingForPictureSince = nil
            totals.nextPicture.add(stamp - hid)
            return Picture(generation: generation, arrived: stamp)
        }
    }

    package func wrote(_ picture: Picture, at now: Int64) {
        lock.withLock {
            guard !closed, generation == picture.generation, now >= picture.arrived else { return }
            totals.pictureWrite.add(now - picture.arrived)
            if waitingForPullSince == nil { waitingForPullSince = now }
        }
    }

    package func pulled(at now: Int64) {
        lock.withLock {
            guard !closed, let sent = waitingForPullSince, now >= sent else { return }
            waitingForPullSince = nil
            totals.nextPull.add(now - sent)
        }
    }

    package func finish(to notes: any DiagnosticNotes, topic: String) {
        let snapshot = lock.withLock { () -> Totals? in
            guard !closed else { return nil }
            closed = true
            return totals
        }
        guard let t = snapshot, t.sample.count > 0 else { return }
        var fields: [DiagnosticNote.Field] = [
            .init("samples", "\(t.sample.count)"), .init("inputMerged", "\(t.inputMerged)"),
            .init("hidMerged", "\(t.hidMerged)"),
        ]
        fields += t.input.fields("input") + t.hid.fields("hid")
        fields += t.sample.fields("sample") + t.oldest.fields("oldest")
        notes.record(DiagnosticNote(topic: topic + ".timing", fields: fields))
        guard t.nextPicture.count > 0 else { return }
        var follow: [DiagnosticNote.Field] = [
            .init("pictures", "\(t.nextPicture.count)"), .init("writes", "\(t.pictureWrite.count)"),
            .init("pulls", "\(t.nextPull.count)"),
        ]
        follow += t.nextPicture.fields("nextPicture")
        follow += t.pictureWrite.fields("pictureWrite")
        follow += t.nextPull.fields("nextPull")
        notes.record(DiagnosticNote(topic: topic + ".follow", fields: follow))
    }
}

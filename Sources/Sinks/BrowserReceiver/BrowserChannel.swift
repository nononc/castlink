import Foundation

/// 面向消息的双向通道端口（WebSocket 的抽象：文本帧 / 二进制帧）。
/// 真实实现是 `BrowserHTTPListener` 里的 WebSocket 连接；仿真用内存通道。会话逻辑只依赖此端口。
public enum BrowserMessage: Sendable, Equatable {
    case text(Data)
    case binary(Data)

    /// 负载字节数（发送队列按它统计积压）。
    public var byteCount: Int {
        switch self {
        case .text(let data), .binary(let data): return data.count
        }
    }
}

public protocol BrowserChannel: Sendable {
    /// 发一条消息。可能因为对端收得慢而长时间不返回——调用方不能让别的观众等它。
    func send(_ message: BrowserMessage) async throws
    var incoming: AsyncStream<BrowserMessage> { get }
    /// 立即断开这个观众（不保证走完关闭握手），`incoming` 随之结束。用于清掉长期收不动数据的连接。
    func close() async
    /// 这条连接是不是因为对端太久没有任何动静、被通道自己关掉的（`BrowserViewerSilence`）。`incoming` 结束之后读。
    var wentSilent: Bool { get }
}

extension BrowserChannel {
    public func close() async {}
    public var wentSilent: Bool { false }
}

/// 每个观众一条的发送队列：会话逻辑只管**入队**（不等网络），由一个单独的任务按序取出发送。
///
/// 为什么需要：`BrowserChannel.send` 在对端收得慢、或连接已经半死（Wi-Fi 断了但没收到 FIN）时会很久
/// 不返回。若广播时逐个 `await` 每个观众的发送，一个这样的观众就会把所有观众的画面一起冻住
/// （实测：一个不读数据的观众让另一个观众断流 10 秒）。有了这层，慢的只影响它自己。
///
/// 消息严格按入队顺序发出（format → init 段 → 片段的先后不能乱）。只有一个发送任务调用 `next()`。
final class BrowserOutbox: @unchecked Sendable {
    private struct Item {
        let message: BrowserMessage
        let droppable: Bool
        /// 这一条是一幅画面（给人看的实时数里按幅数的就是它；声音、控制消息、初始化段不算）。
        let picture: Bool
        /// 它是第几条放进来的（见 `lastEnqueued`）。
        let number: Int
    }

    /// 给人看的实时数里这位观众名下的三样（`SinkLiveStats`）：
    /// - `picturesSent`：写成了的画面幅数——发送任务把它交给网络、那一下返回了才算（回来取下一条的时候记）。
    ///   还排着的、正写着的不算；写失败的不算（原来是取走的那一刻就算，往坏了的连接上写的那一幅也成了
    ///   「已发送」）。
    /// - `picturesDropped`：没给到它的画面幅数——它收不动时没放进队列的、放进了队列又清掉的，它缓过来之后等
    ///   关键帧的那一段里没给的（为了不连累别的观众，这一段可以有好几秒），和写失败的那一幅；
    /// - `clears`：因为它收不动，把排着的整队清掉过几次。
    /// 它没说准备好之前、刚连上等头一个关键帧时跳过去的增量帧、它播不了的编码，都不在里面：那不是「丢」。
    struct Flow: Sendable, Equatable {
        var picturesSent = 0
        var picturesDropped = 0
        var clears = 0

        mutating func add(_ other: Flow) {
            picturesSent += other.picturesSent
            picturesDropped += other.picturesDropped
            clears += other.clears
        }
    }

    private let lock = NSLock()
    private var items: [Item] = []
    private var head = 0
    private var queuedBytes = 0
    private var queuedControl = 0
    /// 已被发送任务取走、还在等网络写完的那一条。
    private var inFlightBytes = 0
    private var inFlight = false
    /// 正在发的那一条是不是一幅画面：写成了记「已发送」，写失败记「没给到」。
    private var inFlightPicture = false
    private var inFlightNumber = 0
    private var completed = 0
    /// 到现在放进来过几条：每一条照放进来的先后占一个号，从 1 起。关了之后再放的也占号——它们永远写不成。
    private var enqueued = 0
    /// 写成了的那些里号最大的一条。
    private var writtenThrough = 0
    private var waiter: CheckedContinuation<Void, Never>?
    /// 在等「队列发空」的那一个（收场时的告别消息用），见 `idle()`。
    private var idleWaiter: CheckedContinuation<Void, Never>?
    private var closed = false
    private var tally = Flow()

    /// 还没真正发出去的字节数（排队中的 + 正在发的那一条）。
    var pendingBytes: Int { lock.withLock { queuedBytes + inFlightBytes } }

    /// 这位观众到现在的三样累计（见 `Flow`）。关闭之后照样读得出。
    var flow: Flow { lock.withLock { tally } }

    /// 它收不动，这一幅画面没放进队列。
    func notePictureHeldBack() { lock.withLock { tally.picturesDropped += 1 } }

    /// 因为它收不动，把排着的整队清掉了一次（清掉的幅数由 `dropPendingMedia` 记）。
    func noteCleared() { lock.withLock { tally.clears += 1 } }

    /// 排队中的**不可丢**消息字节数。正常只有几百字节；它涨得很大说明对端只发请求、不收回应。
    var queuedControlBytes: Int { lock.withLock { queuedControl } }

    /// 已经发完的消息条数。它在涨，说明对端确实在收。
    var completedSends: Int { lock.withLock { completed } }

    /// 最后放进来的那一条的号（一条都没放过是 0）。刚放完一条来问，问到的就是它的号。
    var lastEnqueued: Int { lock.withLock { enqueued } }

    /// 第 `number` 条写成了没有：发送任务把它交给网络、那一下返回了才算——还排着的、正写着的、写失败的都不算。
    /// 会话拿它判「这位观众等着的那幅关键帧到没到它那里」（`BrowserReceiverSession.viewerHasAFreshPicture`）。
    ///
    /// 消息照号的先后发，所以看的是「写成了的里面号最大的那一条到没到这个号」。被清掉的那一条（`dropPendingMedia`）
    /// 自己永远写不成，它后面的写成了这里也答「是」：清队的那一处会让会话重新等关键帧，不再拿旧号来问。
    func hasWritten(_ number: Int) -> Bool { lock.withLock { writtenThrough >= number } }

    /// 入队，立即返回。`droppable` 为真的（画面/声音）在拥塞时可被 `dropPendingMedia` 清掉；
    /// 控制消息与 fMP4 init 段不可丢。`picture` 为真的是一幅画面，计进实时数。
    func enqueue(_ message: BrowserMessage, droppable: Bool, picture: Bool = false) {
        let parked = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            enqueued += 1
            guard !closed else { return nil }
            items.append(Item(message: message, droppable: droppable, picture: picture, number: enqueued))
            queuedBytes += message.byteCount
            if !droppable { queuedControl += message.byteCount }
            let parked = waiter
            waiter = nil
            return parked
        }
        parked?.resume()
    }

    /// 清掉还没开始发的可丢弃消息（积压的旧画面发出去也没意义）。返回清掉的字节数。
    /// - Parameter counted: 清掉的画面算不算进「我们没给它的」。收场时清的不算：这一次投屏结束了，不是丢。
    @discardableResult
    func dropPendingMedia(counted: Bool = true) -> Int {
        lock.withLock {
            var dropped = 0
            var kept: [Item] = []
            for item in items[head...] {
                if item.droppable {
                    dropped += item.message.byteCount
                    if counted, item.picture { tally.picturesDropped += 1 }
                } else {
                    kept.append(item)
                }
            }
            items = kept
            head = 0
            queuedBytes -= dropped
            return dropped
        }
    }

    /// 取下一条要发的消息。队列空则挂起等待；关闭后返回 nil。
    /// 调用它也表示「上一条已经发完」。
    func next() async -> BrowserMessage? {
        while true {
            let step = lock.withLock {
                () -> (message: BrowserMessage?, done: Bool, idle: CheckedContinuation<Void, Never>?) in
                if inFlight {
                    inFlight = false
                    inFlightBytes = 0
                    completed += 1
                    writtenThrough = inFlightNumber
                    if inFlightPicture { tally.picturesSent += 1 }
                    inFlightPicture = false
                }
                if closed { return (nil, true, nil) }
                guard head < items.count else {
                    // 发空了：有人在等这一刻的话叫醒它（锁外叫）。
                    let parked = idleWaiter
                    idleWaiter = nil
                    return (nil, false, parked)
                }
                let item = items[head]
                head += 1
                if head > 64, head * 2 > items.count {
                    items.removeFirst(head)
                    head = 0
                }
                queuedBytes -= item.message.byteCount
                if !item.droppable { queuedControl -= item.message.byteCount }
                inFlightPicture = item.picture
                inFlightNumber = item.number
                inFlightBytes = item.message.byteCount
                inFlight = true
                return (item.message, true, nil)
            }
            step.idle?.resume()
            if step.done { return step.message }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    // 挂起前再看一眼：检查与挂起在同一把锁里做，入队的唤醒不会丢。
                    if closed || head < items.count { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }

    /// 等到队列发空（排队的、正在发的都没有了）或者被关闭；`stopWaitingForIdle()` 也叫得醒。
    ///
    /// 给收场时的告别消息用：发得出去就等它发完，发不动的由调用方限时放弃。同一时刻只有一处在等；
    /// 不看调用它的任务有没有被取消（收尾总是在已取消的任务里做的）。
    func idle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if closed || (head >= items.count && !inFlight) || idleWaiter != nil { return true }
                idleWaiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// 不等了：叫醒在 `idle()` 里等着的那一处。
    func stopWaitingForIdle() {
        let parked = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let parked = idleWaiter
            idleWaiter = nil
            return parked
        }
        parked?.resume()
    }

    /// 发送任务取走的那一条没写成（连接坏了）：是一幅画面的话记进「没给到它的」，不算已发送。
    func sendFailed() {
        lock.withLock {
            guard inFlight else { return }
            if inFlightPicture { tally.picturesDropped += 1 }
            inFlight = false
            inFlightPicture = false
            inFlightBytes = 0
        }
    }

    /// 关闭：丢弃全部积压，唤醒发送任务让它结束。此后入队无效、积压恒为 0。
    func close() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = true
            items = []
            head = 0
            queuedBytes = 0
            queuedControl = 0
            inFlightBytes = 0
            // 正写着的那一条写没写成说不准（这一次投屏收场了、这位观众走了）：两边都不算。
            inFlight = false
            inFlightPicture = false
            let parked = [waiter, idleWaiter].compactMap { $0 }
            waiter = nil
            idleWaiter = nil
            return parked
        }
        parked.forEach { $0.resume() }
    }
}

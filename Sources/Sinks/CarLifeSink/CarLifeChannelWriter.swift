import CastLinkPorts
import Foundation

/// 单条通道的串行发送器：同一条 TCP 通道上任一时刻只有一个 `send` 在途。
///
/// `CarLifeSinkSession` 有几个并发写同一通道的来源——媒体 `send(_:)`（视频走通道 2）、各通道读循环产出的
/// 状态机回包（协商也可能走通道 2）、定时的心跳。`await transport.send` 是非隔离 async，两次并发的 send
/// 各自跳到线程池上执行、谁先上线不定，增量帧乱序即车机花屏。这里把每条通道的写入
/// 排成 FIFO，`pumping` 标志保证不重入；写失败立即上报，让会话标记掉线、触发重连。
actor CarLifeChannelWriter {
    private let transport: any Transport
    private let onFailure: @Sendable () -> Void
    /// 一帧画面落了地叫一次：写成了（true）还是没写成（false）。会话拿它记自己的数。
    private let onPicture: (@Sendable (_ written: Bool) -> Void)?
    private var queue: [(data: Data, picture: Bool)] = []
    private var pumping = false
    private var broken = false
    /// 已入队、还没写完的字节数（含正在写的那一条）。视频通道上它超过界限时，会话跳到下一个关键帧。
    private(set) var pendingBytes = 0

    /// 这条通道上画面的账：交来了几帧、写成了几帧、没写成几帧。会话数的「发了几帧」是它决定发的那一下数的
    /// （`CarLifeSinkSession.Stats.framesSent`），在入队之前——通道坏了之后交来的、排着被清掉的也在那个数里。
    /// 心跳、协商的回包不算画面。
    struct Pictures: Equatable, Sendable {
        /// 交给这条通道的（通道已经坏了才交来的也算）。
        var handed = 0
        /// 写成了的：那一下 `send` 返回了、这里也记上了。只说明这一头的网络收下了，不是车机显示了。
        var written = 0
        /// 没写成的：写失败的那一帧、它后面排着被清掉的、通道坏了之后才交来的。
        var notWritten = 0
        /// 还排着、正写着的。
        var inFlight: Int { handed - written - notWritten }
    }
    private(set) var pictures = Pictures()

    init(
        transport: any Transport, onFailure: @escaping @Sendable () -> Void,
        onPicture: (@Sendable (_ written: Bool) -> Void)? = nil
    ) {
        self.transport = transport
        self.onFailure = onFailure
        self.onPicture = onPicture
    }

    /// 入队一条线级消息并按序发出。已有一轮在发时入队即返回，由在发的那一轮接着发。
    /// - Parameter picture: 这一条是一帧画面（记进 `pictures`）。
    func enqueue(_ data: Data, picture: Bool = false) async {
        if picture { pictures.handed += 1 }
        guard !broken else {
            if picture { landed(written: false) }
            return
        }
        queue.append((data, picture))
        pendingBytes += data.count
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        while !queue.isEmpty {
            let next = queue.removeFirst()
            do {
                try await transport.send(next.data)
                pendingBytes -= next.data.count
                if next.picture { landed(written: true) }
            } catch {
                broken = true
                if next.picture { landed(written: false) }
                dropQueued()
                onFailure()
                return
            }
        }
    }

    private func landed(written: Bool) {
        if written { pictures.written += 1 } else { pictures.notWritten += 1 }
        onPicture?(written)
    }

    /// 排着的都不写了：是画面的算没写成。
    private func dropQueued() {
        for waiting in queue where waiting.picture { landed(written: false) }
        queue.removeAll()
        pendingBytes = 0
    }
}

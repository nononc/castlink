import Foundation

/// 蓝牙适配器的串行队列里最多一笔待写：等回执，或等本外设可写。用对象身份而非服务号，
/// 另一台车上也有同名特征。外设、特征由当前连接持有；这里不保留对象，不向外暴露标识。
struct BluetoothLinkWrites {
    typealias Completion = @Sendable (Bool) -> Void
    private struct Pending {
        let peripheral: ObjectIdentifier
        let channel: ObjectIdentifier
        let held: Data?
        let done: Completion

        func matches(_ source: AnyObject, _ characteristic: AnyObject) -> Bool {
            peripheral == ObjectIdentifier(source) && channel == ObjectIdentifier(characteristic)
        }
    }
    private var pending: Pending?
    var busy: Bool { pending != nil }

    mutating func wait(
        for peripheral: AnyObject, on channel: AnyObject, held: Data? = nil, done: @escaping Completion
    ) {
        precondition(!busy)
        pending = Pending(
            peripheral: ObjectIdentifier(peripheral), channel: ObjectIdentifier(channel), held: held,
            done: done)
    }

    /// 要先辨别是不是当前这一笔，才能处理回执里的错误；留给正常完成或收场调用 clear。
    func expectsReply(from source: AnyObject, on channel: AnyObject) -> Bool {
        guard let pending else { return false }
        return pending.held == nil && pending.matches(source, channel)
    }

    mutating func takeReady(from source: AnyObject, on channel: AnyObject) -> (chunk: Data, done: Completion)?
    {
        guard let pending, let chunk = pending.held, pending.matches(source, channel) else { return nil }
        self.pending = nil
        return (chunk, pending.done)
    }

    mutating func clear() -> Completion? {
        defer { pending = nil }
        return pending?.done
    }
}

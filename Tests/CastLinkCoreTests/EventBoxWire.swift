import BinaryPlist
import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import Simulation

@testable import CarPlayLoopback

/// 记下每次发送的连接；可以叫它卡住（开场那一帧之后的发送停在半路，直到放行）。
final class EventLink: Transport, @unchecked Sendable {
    let incoming = AsyncStream<Data> { _ in }
    private let lock = NSLock()
    private var frames: [Data] = []
    private var gate: OneShotSignal?
    private var closedFlag = false

    /// - Parameter stallsAfterOpening: 开场那一帧（昼夜）照发，之后的发送卡住，直到 `release()` 或连接被关。
    init(stallsAfterOpening: Bool = false) {
        gate = stallsAfterOpening ? OneShotSignal() : nil
    }

    func send(_ data: Data) async throws {
        let held = lock.withLock { () -> OneShotSignal? in frames.isEmpty ? nil : gate }
        if let held {
            _ = await held.wait()
            if lock.withLock({ closedFlag }) { throw TransportError.closed }
        }
        lock.withLock { frames.append(data) }
    }

    /// 从这一下起发送又卡住，直到 `release()`。
    func stall() { lock.withLock { gate = OneShotSignal() } }

    func release() {
        let held = lock.withLock { () -> OneShotSignal? in
            defer { gate = nil }
            return gate
        }
        held?.fire()
    }

    func close() async {
        lock.withLock { closedFlag = true }
        release()
    }

    /// 发出去的帧，开场那一帧在最前。
    var sent: [Data] { lock.withLock { frames } }
}

/// 每一次发送都卡住的连接（开场那一帧也卡），直到 `release()`；放行之后的照发。被关掉时卡着的那一下报错。
final class HeldLink: Transport, @unchecked Sendable {
    let incoming = AsyncStream<Data> { _ in }
    private let lock = NSLock()
    private var frames: [Data] = []
    private var gate: OneShotSignal? = OneShotSignal()
    private var closedFlag = false
    private var entered = 0

    func send(_ data: Data) async throws {
        let held = lock.withLock { () -> OneShotSignal? in
            entered += 1
            return gate
        }
        if let held {
            _ = await held.wait()
            if lock.withLock({ closedFlag }) { throw TransportError.closed }
        }
        lock.withLock { frames.append(data) }
    }

    func release() {
        let held = lock.withLock { () -> OneShotSignal? in
            defer { gate = nil }
            return gate
        }
        held?.fire()
    }

    func close() async {
        lock.withLock { closedFlag = true }
        release()
    }

    /// 开始过几次发送（卡着的也算）。
    var sendsBegun: Int { lock.withLock { entered } }
    /// 发出去的帧，开场那一帧在最前。
    var sent: [Data] { lock.withLock { frames } }
}

/// 事件通道的用例共用的几样：固定的密钥、送一下触摸、把一条连接上发出去的东西读成词。
enum EventBoxWire {
    static let key = Data((0..<32).map { UInt8($0) })
    static var cipher: HAPSecureSession { HAPSecureSession(sendKey: key, recvKey: key) }

    /// 送一下触摸：画面 200×100，竖着都在中间。横坐标 0.25 报给手机是 50。
    static func touch(_ phase: TouchEvent.Phase, _ finger: Int, x: Double, via box: EventBox) async {
        await box.sendTouch(
            TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: 0.5), pointerID: finger),
            uuid: CarPlayHID.touchUUID, width: 200, height: 100)
    }

    /// 这条连接上开场（昼夜）之后的每一条明文。
    static func messages(on link: EventLink) throws -> [Data] { try messages(in: link.sent) }

    /// 同上，给的是发出去的帧（开场那一帧在最前）。
    static func messages(in frames: [Data]) throws -> [Data] {
        let receiver = cipher
        return try frames.flatMap { try receiver.pushInbound($0) }.dropFirst().map { $0 }
    }

    /// 一条 `POST /command` 的正文；不是命令（一条写好的应答）为 nil。
    static func command(in message: Data) -> [String: BinaryPlist.Value]? {
        guard message.starts(with: Data("POST /command".utf8)),
            let (request, _) = try? RTSPMessage.parseRequest(message),
            case .dict(let fields)? = try? BinaryPlist.parse(request.body)
        else { return nil }
        return fields
    }

    /// 这条连接上开场之后的每一条，写成一个词：触控报告是 12 个字节里两根手指各自按没按着和横坐标
    /// （「0↓50 1↑」），别的命令是它的类型，写好的应答是「reply」。
    static func words(on link: EventLink) throws -> [String] { try words(in: link.sent) }

    /// 同上，给的是发出去的帧。
    static func words(in frames: [Data]) throws -> [String] {
        try messages(in: frames).map { message in
            guard let fields = command(in: message) else { return "reply" }
            guard case .data(let report)? = fields["hidReport"] else {
                if case .string(let type)? = fields["type"] { return type }
                return "other"
            }
            let bytes = [UInt8](report)
            return stride(from: 0, to: bytes.count, by: 6).map { offset -> String in
                let x = Int(bytes[offset + 2]) | Int(bytes[offset + 3]) << 8
                return bytes[offset + 1] == 1 ? "\(bytes[offset])↓\(x)" : "\(bytes[offset])↑"
            }.joined(separator: " ")
        }
    }
}

import BinaryPlist
import CarPlayCrypto
import CarPlayReceiverControl
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import Simulation
import XCTest

@testable import CarPlayLoopback

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 事件通道照固定的种子随便走：三根手指按下、拖、抬起，夹着别的命令；通道卡住、放行、断掉、被顶掉、没了再来
/// 一条，钟往前拨（排着的会过期），喊停再开。有的步子等写任务写完再走，有的不等（和写任务抢着来）。
///
/// 拿一部「一通之内手指跟着手机走」的手机来对——每条连接上真发出去的报告按连接的先后看下来，上一条连接上
/// 按着的手指到了下一条还算按着（换了一通、喊停再开，才从头算）。不管怎么走：
///
/// - **没有凭空按在半路上的一指**：手机那头一个槽从没按着变成按着，位置一定是某一次按下的位置（按下的横坐标
///   和拖动的横坐标取自两组不相交的数，看个位就分得出）。半截的手势——头在上一条通道上、或者作废了的——不补。
/// - **不留按着的手指**：车机那头的手指都抬起、通道缓过来、都写完之后，手机那头没有还按着的槽。
/// - **别的命令不重发、不乱序**：编了号的命令到手机的那一串，号一路往上（丢得掉——通道没了、过期了——但
///   不会到两回，也不会后发的先到）。
/// - **之后照常用**：再点一下，这一下原样到手机。
final class EventBoxRandomWalkTests: XCTestCase {
    /// 固定种子的随机数（SplitMix64）。
    private struct Dice {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    /// 叫它卡住就卡住（连开场那一帧）、放行就接着发的连接；关掉之后每一次发送都报错（卡着的那一下也是）。
    private final class WalkLink: Transport, @unchecked Sendable {
        let incoming = AsyncStream<Data> { _ in }
        private let lock = NSLock()
        private var frames: [Data] = []
        private var gate: OneShotSignal?
        private var dead = false

        func send(_ data: Data) async throws {
            let held = lock.withLock { dead ? nil : gate }
            if let held { _ = await held.wait() }
            try lock.withLock {
                if dead { throw TransportError.closed }
                frames.append(data)
            }
        }

        func stall() { lock.withLock { if gate == nil { gate = OneShotSignal() } } }

        func release() {
            let held = lock.withLock { () -> OneShotSignal? in
                defer { gate = nil }
                return gate
            }
            held?.fire()
        }

        func close() async {
            lock.withLock { dead = true }
            release()
        }

        var sent: [Data] { lock.withLock { frames } }
    }

    /// 挂过的一条连接；`newSession` 是它前面换了一通、或者喊停过（手机那头从头算）。
    private struct Hop {
        let link: WalkLink
        let newSession: Bool
    }

    /// 手机那头各槽按没按着（两个槽）。
    private struct Phone {
        var down = [false, false]

        /// 照一条连接上发出去的触控报告往下走；一个槽从没按着变成按着、位置却不是按下的位置的，记一笔。
        mutating func take(_ words: [String], _ context: String) {
            for word in words where word.contains("↓") || word.contains("↑") {
                for (slot, part) in word.split(separator: " ").enumerated() where slot < down.count {
                    guard let arrow = part.firstIndex(of: "↓") else {
                        down[slot] = false
                        continue
                    }
                    let x = Int(part[part.index(after: arrow)...]) ?? -1
                    if !down[slot] {
                        XCTAssertEqual(
                            x % 20, 10, "\(context)：槽 \(slot) 凭空按在 \(x)（不是哪一次按下的位置）；这条连接上：\(words)")
                    }
                    down[slot] = true
                }
            }
        }
    }

    private func settled(_ box: EventBox, _ context: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !(await box.touchWritesAreSettled) {
            if Date() >= deadline { return XCTFail("\(context)：等待超时：排着的都写完") }
            try await Task.sleep(nanoseconds: 500_000)
        }
    }

    /// 手机看到的：各条连接按先后，喊停过的地方从头算。
    private func phone(after hops: [Hop], _ context: String) throws -> Phone {
        var phone = Phone()
        for hop in hops {
            if hop.newSession { phone = Phone() }
            phone.take(try EventBoxWire.words(in: hop.link.sent), context)
        }
        return phone
    }

    func testHoweverTheChannelsComeAndGoThePhoneNeverSeesAHalfGestureOrAStuckFinger() async throws {
        for seed in 1...150 {
            try await walk(seed: seedBase &+ UInt64(seed), steps: 60)
        }
    }

    private func walk(seed: UInt64, steps: Int) async throws {
        var dice = Dice(state: seed)
        let context = "种子 \(seed)"
        let box = EventBox()
        let clock = VirtualClock()
        await box.setClock(clock)

        var hops: [Hop] = []
        var link: WalkLink?
        var generation = 0
        var call = 1
        var stalled = false
        var broken = false
        var restarted = false
        var carDown: Set<Int> = []
        var marks = 0

        func attach(stalledFromTheStart: Bool = false) async {
            let next = WalkLink()
            if stalledFromTheStart { next.stall() }
            // 每条连接一副新的密钥状态（帧的计数从头数）。
            let attached = await box.attach(transport: next, cipher: EventBoxWire.cipher, call: call)
            generation = attached ?? generation
            hops.append(Hop(link: next, newSession: restarted))
            (link, stalled, broken, restarted) = (next, stalledFromTheStart, false, false)
        }

        // 按下的横坐标是 0.05、0.15……（报给手机是 10、30……），拖动的是 0.1、0.2……（20、40……）。
        func pressX() -> Double { 0.05 + 0.1 * Double(dice.below(9)) }
        func dragX() -> Double { 0.1 * Double(1 + dice.below(8)) }

        await attach()
        for _ in 0..<steps {
            switch dice.below(20) {
            case 0...4:
                let finger = dice.below(3)
                if !carDown.contains(finger) {
                    carDown.insert(finger)
                    await EventBoxWire.touch(.began, finger, x: pressX(), via: box)
                } else {
                    await EventBoxWire.touch(.moved, finger, x: dragX(), via: box)
                }
            case 5...8:
                guard let finger = carDown.sorted().dropFirst(dice.below(max(carDown.count, 1))).first else {
                    continue
                }
                await EventBoxWire.touch(.moved, finger, x: dragX(), via: box)
            case 9...11:
                guard let finger = carDown.sorted().dropFirst(dice.below(max(carDown.count, 1))).first else {
                    continue
                }
                carDown.remove(finger)
                await EventBoxWire.touch(.ended, finger, x: dragX(), via: box)
            case 12:
                marks += 1
                await box.sendCommand(.dict(["type": .string("mark-\(marks)")]))
            case 13:
                // 卡住 / 放行。
                guard let link, !broken else { continue }
                if stalled { link.release() } else { link.stall() }
                stalled.toggle()
            case 14:
                clock.advance(by: dice.below(2) == 0 ? .seconds(1) : .seconds(4))
            case 15:
                // 旧的还挂着，新的一条顶上来。
                await attach(stalledFromTheStart: dice.below(4) == 0)
            case 16:
                // 这一通结束了 / 新的一通顶上来（先摘旧的）；或者这一通还在、手机关了事件连接。下一条随后才来。
                // 通道已经没了的时候也来：事件连接先到头、这一通随后才结束的那种先后。
                switch dice.below(3) {
                case 0:
                    await box.callEnded(call)
                    (call, restarted) = (call + 1, true)
                case 1:
                    call += 1
                    await box.callTookOver(call)
                    restarted = true
                default:
                    guard link != nil else { continue }
                    await box.channelEnded(generation: generation)
                }
                link = nil
            case 17:
                // 连接断了：卡着的、往后的发送都报错（写任务发现了才摘）。
                guard let link, !broken else { continue }
                await link.close()
                (broken, stalled) = (true, false)
            case 18:
                // 没有通道的时候来一条。
                if link == nil { await attach(stalledFromTheStart: dice.below(4) == 0) }
            default:
                // 喊停再开：只在车机那头没有手指按着的时候（下一场的手指是另一位接收端的）。
                guard carDown.isEmpty, dice.below(3) == 0 else { continue }
                await box.close()
                await box.open()
                (link, restarted) = (nil, true)
            }
            // 一半的步子等写完再走，另一半和写任务抢着来。
            if link != nil, !stalled, !broken, dice.below(2) == 0 { try await settled(box, context) }
        }

        // 收尾：车机那头的手指都抬起，通道缓过来（没有、断了的换一条好的）。
        for finger in carDown.sorted() { await EventBoxWire.touch(.ended, finger, x: dragX(), via: box) }
        if let link, stalled { link.release() }
        if link == nil || broken { await attach() }
        try await settled(box, context)
        let seen = try phone(after: hops, context)
        XCTAssertEqual(seen.down, [false, false], "\(context)：都抬起、都写完了，手机那头还有按着的槽")
        let arrived = try hops.flatMap { try EventBoxWire.words(in: $0.link.sent) }
            .compactMap { $0.hasPrefix("mark-") ? Int($0.dropFirst(5)) : nil }
        XCTAssertEqual(arrived, Array(Set(arrived)).sorted(), "\(context)：编了号的命令到了两回、或者后发的先到")

        await EventBoxWire.touch(.began, 0, x: 0.95, via: box)
        await EventBoxWire.touch(.ended, 0, x: 0.95, via: box)
        try await settled(box, context)
        let last = try EventBoxWire.words(in: try XCTUnwrap(hops.last).link.sent)
            .filter { $0.contains("↓") || $0.contains("↑") }
        XCTAssertEqual(Array(last.suffix(2)), ["0↓190 1↑", "0↑ 1↑"], "\(context)：之后点的一下原样到手机")
        await box.close()
    }
}

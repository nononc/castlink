import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 回注队列（`InputBacklog`）照固定的种子随便排：几根手指按下、移动、抬起、取消，夹着按键和要关键帧，一边排
/// 一边取（取得快、取得慢、一直不取各来几遍）。不管怎么排，送出去的那一串和排进来的那一串之间这几条都得成立：
///
/// - 边界（按下、抬起、取消、不是触摸的事件）一条不少、一条不多、先后不变；
/// - 送出去的移动都是排进来过的，同一根手指的移动先后不变，不越过它自己的按下、抬起、取消；
/// - 一次按下里手指离开过原地的，送出去的那一段里也看得出它离开过（不把「拖出去又回来」并成点一下）；
/// - 取完之后还按着的手指，最后送出去的那一下移动就是它最后排进来的那一下（内容源最后拿到的是最新位置）；
/// - 一直不取的时候，两个边界之间每根手指排着的移动不超过两条。
final class InputBacklogRandomTests: XCTestCase {
    /// 固定种子的随机数（SplitMix64）：同一个种子每一遍给同一串。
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

    private struct Tagged: Equatable {
        let serial: Int
        let event: InputEvent
    }

    private static func isMove(_ event: InputEvent) -> Bool {
        if case .touch(let touch) = event { return touch.phase == .moved }
        return false
    }

    private static func finger(_ event: InputEvent) -> Int? {
        if case .touch(let touch) = event { return touch.pointerID }
        return nil
    }

    func testWhateverTheOrderNothingIsLostReorderedOrTurnedIntoATap() {
        for seed in 1...400 {
            // 取的快慢：0 是一直不取（排完了再取），越大取得越勤。
            walk(seed: seedBase &+ UInt64(seed), steps: 120, drainEvery: [0, 0, 2, 5, 11][seed % 5])
        }
    }

    /// 同上，知道画面多大（照像素量「离没离开过原地」）。画面宽 2000：格子 0.004 是 8 个像素——离原地一格算
    /// 没离开，两格（16 个像素，还不到归一化坐标的 1%）就算离开了，和不知道画面多大时分得不一样。
    func testWithAKnownPictureSizeNothingIsLostReorderedOrTurnedIntoATap() {
        for seed in 1...200 {
            walk(
                seed: seedBase &+ UInt64(seed), steps: 120, drainEvery: [0, 0, 2, 5, 11][seed % 5],
                picture: (width: 2000, height: 1000))
        }
    }

    private func walk(
        seed: UInt64, steps: Int, drainEvery: Int, picture: (width: Int, height: Int)? = nil
    ) {
        var dice = Dice(state: seed)
        var backlog = InputBacklog()
        backlog.picture = picture
        var added: [InputEvent] = []
        var delivered: [InputEvent] = []
        var down: [Int: NormalizedPoint] = [:]
        var position: [Int: NormalizedPoint] = [:]
        // 坐标落在 0.004 的格子上：离原地 0.008 算没离开、0.012 算离开了（`homeSlack` 是 0.01）。
        func point(near origin: NormalizedPoint?) -> NormalizedPoint {
            guard let origin, dice.below(3) > 0 else {
                return NormalizedPoint(x: Double(dice.below(200)) * 0.004 + 0.1, y: 0.5)
            }
            let step = Double(dice.below(9) - 4) * 0.004
            return NormalizedPoint(x: origin.x + step, y: 0.5)
        }
        func add(_ event: InputEvent) {
            added.append(event)
            backlog.add(event)
        }
        for step in 0..<steps {
            let finger = dice.below(3)
            switch dice.below(20) {
            case 0:
                add(.keyframeRequest)
            case 1:
                add(.nightMode(step % 2 == 0))
            default:
                if let origin = down[finger] {
                    if dice.below(8) == 0 {
                        let phase: TouchEvent.Phase = dice.below(3) == 0 ? .cancelled : .ended
                        add(
                            .touch(
                                TouchEvent(phase: phase, point: position[finger] ?? origin, pointerID: finger)
                            ))
                        down[finger] = nil
                    } else {
                        // 一半的时候在原地附近抖，一半的时候拖远。
                        let next = point(near: dice.below(2) == 0 ? origin : position[finger])
                        position[finger] = next
                        add(.touch(TouchEvent(phase: .moved, point: next, pointerID: finger)))
                    }
                } else {
                    let origin = point(near: nil)
                    down[finger] = origin
                    position[finger] = origin
                    add(.touch(TouchEvent(phase: .began, point: origin, pointerID: finger)))
                }
            }
            if drainEvery > 0, step % drainEvery == 0, let event = backlog.next() { delivered.append(event) }
            if drainEvery == 0 { checkQueueIsBounded(backlog, added, seed: seed) }
        }
        while let event = backlog.next() { delivered.append(event) }
        XCTAssertTrue(backlog.isEmpty)
        check(
            added: added, delivered: delivered, stillDown: Set(down.keys), seed: seed, drainEvery: drainEvery,
            picture: picture)
    }

    /// 一直不取的时候：排着的条数不超过「边界的条数 + 每两个边界之间每根手指两条」。
    private func checkQueueIsBounded(_ backlog: InputBacklog, _ added: [InputEvent], seed: UInt64) {
        let boundaries = added.filter { !Self.isMove($0) }.count
        XCTAssertLessThanOrEqual(
            backlog.count, boundaries + (boundaries + 1) * 3 * 2, "种子 \(seed)：排着的比说好的多")
    }

    private func check(
        added: [InputEvent], delivered: [InputEvent], stillDown: Set<Int>, seed: UInt64, drainEvery: Int,
        picture: (width: Int, height: Int)? = nil
    ) {
        let context = "种子 \(seed)，每 \(drainEvery) 步取一条" + (picture == nil ? "" : "，照像素量")
        /// 离按下的地方算不算离开过（这里只在横向上动）：知道画面多大照像素，超过 8 个算；不知道照 1%。
        func isAway(_ x: Double, from origin: Double) -> Bool {
            guard let picture else { return abs(x - origin) > InputBacklog.homeSlack }
            let width = Double(picture.width)
            let pixels = abs((x * width).rounded() - (origin * width).rounded())
            return pixels > Double(InputBacklog.homeSlackPixels)
        }
        // 边界：一条不少、先后不变。
        XCTAssertEqual(
            delivered.filter { !Self.isMove($0) }, added.filter { !Self.isMove($0) }, "\(context)：边界变了")
        for finger in 0..<3 {
            // 这根手指自己的事件（按下、移动、抬起、取消），排进来的和送出去的。
            let mineAdded = added.filter { Self.finger($0) == finger }
            let mineDelivered = delivered.filter { Self.finger($0) == finger }
            // 照它自己的边界切成一段一段，逐段比。
            let addedSegments = Self.segments(mineAdded)
            let deliveredSegments = Self.segments(mineDelivered)
            XCTAssertEqual(
                addedSegments.count, deliveredSegments.count, "\(context)：手指 \(finger) 的移动越过了它自己的边界")
            guard addedSegments.count == deliveredSegments.count else { continue }
            for (index, (original, kept)) in zip(addedSegments, deliveredSegments).enumerated() {
                XCTAssertTrue(
                    Self.isSubsequence(kept.moves, of: original.moves),
                    "\(context)：手指 \(finger) 第 \(index) 段送出去的移动不是排进来的那一串里依次挑的")
                XCTAssertLessThanOrEqual(
                    kept.moves.count, original.moves.count, "\(context)：手指 \(finger) 第 \(index) 段多出了移动")
                guard let origin = original.origin else { continue }
                let left = { (events: [InputEvent]) -> Bool in
                    events.contains { event in
                        guard case .touch(let touch) = event else { return false }
                        return isAway(touch.point.x, from: origin.x)
                    }
                }
                if left(original.moves) {
                    XCTAssertTrue(
                        left(kept.moves),
                        "\(context)：手指 \(finger) 第 \(index) 段离开过原地，送出去的看不出来（成了点一下）")
                }
                // 还按着的那一段：最后送出去的移动是最后排进来的那一下。
                if index == addedSegments.count - 1, stillDown.contains(finger),
                    let last = original.moves.last
                {
                    XCTAssertEqual(kept.moves.last, last, "\(context)：手指 \(finger) 最后送出去的不是最新位置")
                }
            }
        }
    }

    /// 一根手指自己的事件照它的边界切开：每一段是「边界之后、下一个边界之前」的那几条移动，连同起这一段的
    /// 那一下按下的位置（起这一段的不是按下为 nil）。
    private static func segments(_ events: [InputEvent]) -> [(origin: NormalizedPoint?, moves: [InputEvent])]
    {
        var result: [(origin: NormalizedPoint?, moves: [InputEvent])] = [(nil, [])]
        for event in events {
            if isMove(event) {
                result[result.count - 1].moves.append(event)
            } else if case .touch(let touch) = event {
                result.append((touch.phase == .began ? touch.point : nil, []))
            }
        }
        return result
    }

    private static func isSubsequence(_ kept: [InputEvent], of original: [InputEvent]) -> Bool {
        var remaining = original[...]
        for event in kept {
            guard let index = remaining.firstIndex(of: event) else { return false }
            remaining = remaining[(index + 1)...]
        }
        return true
    }
}

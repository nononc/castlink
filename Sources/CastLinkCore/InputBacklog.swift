import Foundation

/// 排着等送进内容源的输入事件，和「排着的移动怎么并」（纯值类型；锁在用它的 `InputInjector` 那里）。
///
/// 内容源收得上的时候这里是空的：来一条、取走一条，一条都不并。内容源的回注口慢了、卡了，排着的才攒起来，
/// 攒的几乎全是移动（一秒几十上百下）。一条不落地排着的话，后面的抬起、取消要等它们一条一条送完——手指早
/// 离开了，画面还在照着过期的轨迹走。所以排着的移动按手指并：
///
/// - **边界不并、不越过**：按下、抬起、取消，和不是触摸的事件（按键、要关键帧、昼夜）都是边界，一条不丢、
///   先后不变。移动只在两个边界之间并，所以上一次按下的移动并不到下一次按下里。
/// - **两个边界之间每根手指只留一条**（最新的那一下），位置照这根手指头一次出现的先后。
/// - **并不改意思**：一根手指按下之后拖出去又回到原地，只留最新的话送进去的是「原地按下、原地抬起」——
///   点了一下。所以内容源还不知道它离开过原地的时候，留的是这一段里**离按下的地方最远**的那一下；之后的最新
///   位置排在它后面另算一条（「补位置」的）。离得最远的那一条送走了、或者被边界封在了前面，这根手指从此
///   只留最新。
/// - **抬起、取消前面最多一条移动一根手指**：边界来的时候，那几条「补位置」的不排在它前面——是抬起、取消的
///   这根手指自己的，不要了（抬起自己带着最后的位置）；别的手指的，挪到边界后面（它们还按着，位置晚一步到
///   不改意思）。
///
/// **「离开过原地」照画面的像素量**（`picture` 给了的时候）：离按下的地方横竖各自量，超过 `homeSlackPixels`
/// 才算。和内容源自己那一头一个口径——车载界面那条通道的手指账（`TouchContactTable.homeSlack`）量的也是这
/// 8 个像素。两头不一个口径的话，同一个手势排过队和没排过队意思不一样：原来这里照归一化坐标的 1% 量，画面
/// 宽 1280 以上时拖出去 12 个像素不到 1%，被这里并没了（成了点一下）；画面小的时候抖 8 个像素反倒算离开过。
struct InputBacklog {
    /// 不知道画面多大时：离按下的地方（归一化坐标，横竖各自量）不超过这么多算没离开过。手指按着不动，
    /// 触控屏报的坐标也会抖。
    static let homeSlack = 0.01
    /// 知道画面多大时：不超过这么多个像素算没离开过（和 `TouchContactTable.homeSlack` 是同一个数）。
    static let homeSlackPixels = 8

    /// 内容源此刻照多大的画面出（它拿这个尺寸把归一化坐标换成像素）。不知道为 nil：照 `homeSlack` 量。
    var picture: (width: Int, height: Int)?

    private struct Queued {
        var event: InputEvent
        /// 是一下移动的话：哪根手指的、它第几次按下的。
        var move: (finger: Int, press: Int)?
        /// 「补位置」的那一条：排在同一根手指那条离得最远的移动后面，只为把最新的位置送到。
        var followsUp = false
    }

    private struct Press {
        let serial: Int
        let origin: NormalizedPoint
        /// 它离开过原地这件事内容源知道了（要知道了）：带着它的那条移动送走了，或者被边界封在了前面。
        var shown = false
    }

    private var queue: [Queued] = []
    /// `queue` 从这个下标起是最后一个边界之后的那一段：只有这一段里的移动还并得动。
    private var open = 0
    /// 各根手指最近一次排进来的按下（抬起、取消排进来就没了）。
    private var presses: [Int: Press] = [:]
    private var pressesSeen = 0

    var isEmpty: Bool { queue.isEmpty }
    var count: Int { queue.count }

    /// 排进来一条。
    mutating func add(_ event: InputEvent) {
        guard case .touch(let touch) = event, touch.phase == .moved else { return addBoundary(event) }
        let finger = touch.pointerID
        let press = presses[finger]
        let mine = queue.indices[open...].filter { queue[$0].move?.finger == finger }
        guard let kept = mine.first, let latest = mine.last else {
            queue.append(Queued(event: event, move: (finger, press?.serial ?? 0)))
            return
        }
        // 没见过它按下（按下发生在这条队列之前），或者它离开过原地内容源已经知道：只留最新。
        guard let press, !press.shown else {
            queue[latest].event = event
            return
        }
        let held = distance(of: queue[kept].event, from: press.origin)
        if distance(touch.point, press.origin) >= held {
            // 最新的这一下也是最远的：一条就够。
            queue[kept].event = event
            if latest != kept { queue.remove(at: latest) }
        } else if held <= slack {
            queue[kept].event = event
        } else if latest != kept {
            queue[latest].event = event
        } else {
            queue.append(Queued(event: event, move: (finger, press.serial), followsUp: true))
        }
    }

    /// 取走最前面的一条去送。
    mutating func next() -> InputEvent? {
        guard !queue.isEmpty else { return nil }
        let item = queue.removeFirst()
        open = max(0, open - 1)
        show(item)
        return item.event
    }

    private mutating func addBoundary(_ event: InputEvent) {
        // 同一个槽又按下（漏报了上一次的抬起）也结束上一轮。旧位置不能补到新按下后面。
        var boundaryFinger: Int?
        if case .touch(let touch) = event { boundaryFinger = touch.pointerID }
        var later: [Queued] = []
        for index in queue.indices[open...].reversed() where queue[index].followsUp {
            var item = queue.remove(at: index)
            item.followsUp = false
            if item.move?.finger != boundaryFinger { later.insert(item, at: 0) }
        }
        // 这一段里留下的移动从此改不掉：带着哪根手指离开过原地的，算内容源要知道了。
        for item in queue[open...] { show(item) }
        if case .touch(let touch) = event {
            if touch.phase == .began {
                pressesSeen += 1
                presses[touch.pointerID] = Press(serial: pressesSeen, origin: touch.point)
            } else {
                presses[touch.pointerID] = nil
            }
        }
        queue.append(Queued(event: event))
        open = queue.count
        queue.append(contentsOf: later)
    }

    /// 这一条移动改不掉了（送走了、被边界封住了）：它带着的那根手指离开了原地的话，记下。
    private mutating func show(_ item: Queued) {
        guard let move = item.move, let press = presses[move.finger], press.serial == move.press,
            distance(of: item.event, from: press.origin) > slack
        else { return }
        presses[move.finger]?.shown = true
    }

    /// 离按下的地方不超过这么多算没离开过，单位同 `distance(_:_:)`。
    private var slack: Double { picture == nil ? Self.homeSlack : Double(Self.homeSlackPixels) }

    private func distance(of event: InputEvent, from origin: NormalizedPoint) -> Double {
        guard case .touch(let touch) = event else { return 0 }
        return distance(touch.point, origin)
    }

    /// 两点离多远（横竖各自量，取大的）。知道画面多大：多少个像素——两点各自换成像素（取最近的整数，内容源
    /// 那一头也是这样换的）再相减。不知道：归一化坐标的差。
    private func distance(_ point: NormalizedPoint, _ origin: NormalizedPoint) -> Double {
        guard let picture else { return max(abs(point.x - origin.x), abs(point.y - origin.y)) }
        func pixels(_ a: Double, _ b: Double, _ extent: Int) -> Double {
            abs((a * Double(extent)).rounded() - (b * Double(extent)).rounded())
        }
        return max(
            pixels(point.x, origin.x, picture.width), pixels(point.y, origin.y, picture.height))
    }
}

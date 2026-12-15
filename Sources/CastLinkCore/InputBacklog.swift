import Foundation

/// 排着等送进内容源的输入事件，和「排着的移动怎么并」（纯值类型；锁在用它的 `InputInjector` 那里）。
///
/// 内容源收得上的时候这里是空的：来一条、取走一条，一条都不并。内容源的回注口慢了、卡了，排着的才攒起来，
/// 攒的几乎全是移动（一秒几十上百下）。一条不落地排着的话，后面的抬起、取消要等它们一条一条送完——手指早
/// 离开了，画面还在照着过期的轨迹走。所以排着的移动按手指并：
///
/// - **边界不并、不越过**：按下、抬起、取消，和不是触摸的事件（按键、要关键帧、昼夜）都是边界，一条不丢、
///   先后不变。移动只在两个边界之间并，所以上一次按下的移动并不到下一次按下里。
/// - 两个边界之间每根手指通常只留一条（最新的那一下），位置照这根手指头一次出现的先后。
/// - **并不改意思**：一根手指按下之后拖出去又回到原地，只留最新的话送进去的是「原地按下、原地抬起」——
///   点了一下。所以内容源还不知道它离开过原地的时候，留的是这一段里**离按下的地方最远**的那一下；之后的最新
///   位置排在它后面另算一条（「补位置」的）。离得最远的那一条送走了、或者被边界封在了前面，这根手指从此
///   只留最新。
/// - 正常抬起时，明显折返的这一根最多多留一个实际收到的回程末点。只读最后一次按住位置的接收端
///   也能落到手指离开的地方。取消、换布局、同槽重新按下不补；另一根仍按着的手指的补位让抬手先走。
///   按键等非触摸边界不挪动前面的移动。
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
    var picture: (width: Int, height: Int)? {
        didSet {
            guard oldValue?.width != picture?.width || oldValue?.height != picture?.height else { return }
            layout &+= 1
            // 抬手可能已经排进去了，不能只在排抬手时核对布局。只取消尚未送出的补位，不改边界。
            queue.removeAll { $0.returningFrom != nil }
            open = queue.lastIndex { $0.move == nil }.map { $0 + 1 } ?? 0
        }
    }
    private var layout = 0

    private struct Queued {
        var event: InputEvent
        /// 是一下移动的话：哪根手指的、它第几次按下的。
        var move: (finger: Int, press: Int)?
        /// 「补位置」的那一条从哪里折返。抬手入队时，最远那一下可能已被取走。
        var returningFrom: NormalizedPoint?

        /// 实际排队的是新采样。它替换掉的一条或两条的等待时间只用于诊断。
        mutating func replaceMove(with touch: TouchEvent, alsoReplacing other: InputEvent? = nil) {
            var next = touch
            if case .touch(let old) = event { next.timing?.replaces(old.timing, in: .input) }
            if case .touch(let extra)? = other { next.timing?.replaces(extra.timing, in: .input) }
            event = .touch(next)
        }
    }

    private struct Press {
        let serial: Int
        let origin: NormalizedPoint
        let layout: Int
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
            queue[latest].replaceMove(with: touch)
            return
        }
        let held = distance(of: queue[kept].event, from: press.origin)
        if distance(touch.point, press.origin) >= held {
            // 最新的这一下也是最远的：一条就够。
            let other = latest != kept ? queue.remove(at: latest).event : nil
            queue[kept].replaceMove(with: touch, alsoReplacing: other)
        } else if held <= slack {
            queue[kept].replaceMove(with: touch)
        } else if latest != kept {
            queue[latest].replaceMove(with: touch)
        } else if case .touch(let peak) = queue[kept].event {
            queue.append(Queued(event: event, move: (finger, press.serial), returningFrom: peak.point))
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

    /// 不从 UP 造移动。只保留同一轮实际报过、离最远点超过去抖范围、且与抬手位置吻合的末点。
    private func endsAtReturn(_ item: Queued, before lift: TouchEvent) -> Bool {
        guard lift.phase == .ended, let move = item.move, move.finger == lift.pointerID,
            let press = presses[move.finger], press.serial == move.press, press.layout == layout,
            let peak = item.returningFrom
        else { return false }
        return distance(of: item.event, from: peak) > slack
            && distance(of: item.event, from: lift.point) <= slack
    }

    private mutating func addBoundary(_ event: InputEvent) {
        var later: [Queued] = []
        if case .touch(let boundary) = event {
            for index in queue.indices[open...].reversed() where queue[index].returningFrom != nil {
                if endsAtReturn(queue[index], before: boundary) { continue }
                // 别的手指还按着：它的补位让到后面，但仍是补位。断线接连取消两指时，
                // 第二根的补位也要丢，不能作为普通移动夹在两个取消之间。
                let item = queue.remove(at: index)
                if item.move?.finger != boundary.pointerID { later.insert(item, at: 0) }
            }
        }
        // 这一段里留下的移动从此改不掉：带着哪根手指离开过原地的，算内容源要知道了。
        for item in queue[open...] { show(item) }
        if case .touch(let touch) = event {
            if touch.phase == .began {
                pressesSeen += 1
                presses[touch.pointerID] = Press(serial: pressesSeen, origin: touch.point, layout: layout)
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

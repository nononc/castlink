import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkCore

/// 回注口可以卡住、可以每一下都慢的内容源：记下送进来的每一个输入事件和它到的时刻。
private final class SlowInputSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("slow-input")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private let gate: OneShotSignal?
    private let costNanos: UInt64
    private var received: [(event: InputEvent, at: Date)] = []
    private var entered = 0

    /// - Parameters:
    ///   - blocked: 头一次回注卡住（手机那头不收），直到 `release()`。
    ///   - costMillis: 每一次回注花这么久（慢的手机）。
    init(blocked: Bool = false, costMillis: Int = 0) {
        gate = blocked ? OneShotSignal() : nil
        costNanos = UInt64(costMillis) * 1_000_000
    }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { _ in }
    }

    func stop() async {}

    func inject(_ event: InputEvent) async {
        lock.withLock { entered += 1 }
        // 放行之前到的卡在这里；放行之后的直接过。
        if let gate { _ = await gate.wait() }
        if costNanos > 0 { try? await Task.sleep(nanoseconds: costNanos) }
        lock.withLock { received.append((event, Date())) }
    }

    func release() { gate?.fire() }

    /// 进了回注口的有几次（卡着的也算）。
    var injectionsBegun: Int { lock.withLock { entered } }
    var events: [InputEvent] { lock.withLock { received.map(\.event) } }
    /// 这个事件是哪一刻回注完的；没到过为 nil。
    func arrival(of event: InputEvent) -> Date? { lock.withLock { received.first { $0.event == event }?.at } }
}

/// 回注队列里积压的移动。内容源的回注口卡着、慢的时候（手机那头不收、收得慢），排着的移动越攒越多；原来
/// 是一条不落地排着，后面的抬起、取消要等它们一条一条送完才到——用例里卡住之后送 240 次移动再断开，放行
/// 之后「取消」排在第 240 次移动后面。现在排着的移动按手指并：两个边界（按下、抬起、取消）之间每根手指
/// 只留一条，取消之前最多再送「按着的手指数」条。
///
/// 并不能改意思：拖出去又回到原地的那一下，不能并成「原地按下、原地抬起」（那是点了一下）——至少留着一条
/// 离开过原地的移动。链路正常（没有积压）时一条都不并。
final class InputBacklogTests: XCTestCase {
    private func touch(_ phase: TouchEvent.Phase, _ x: Double, finger: Int = 0) -> InputEvent {
        .touch(TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: 0.5), pointerID: finger))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// 事件写成「相位 手指@横坐标」，好整串比。
    private func words(_ events: [InputEvent]) -> [String] {
        events.map { event in
            guard case .touch(let touch) = event else { return "\(event)" }
            return "\(touch.phase) \(touch.pointerID)@\(String(format: "%.2f", touch.point.x))"
        }
    }

    /// 回注口卡着的时候送 240 次移动、再取消：放行之后取消之前最多再送一条移动（按着的就一根手指），是最新的
    /// 那一条。
    func testACancelIsNotQueuedBehindHundredsOfStaleMoves() async throws {
        let source = SlowInputSource(blocked: true)
        let injector = InputInjector(source)
        injector.send(touch(.began, 0.25))
        try await waitUntil("按下的那一下进了回注口、卡住了") { source.injectionsBegun == 1 }
        for step in 1...240 { injector.send(touch(.moved, 0.25 + Double(step) / 1000)) }
        injector.send(touch(.cancelled, 0.49))
        source.release()
        try await waitUntil("取消到了") { source.events.contains(self.touch(.cancelled, 0.49)) }
        XCTAssertEqual(
            words(source.events), ["began 0@0.25", "moved 0@0.49", "cancelled 0@0.49"],
            "排着的 240 次移动只留最新的一条，取消紧跟着到")
        injector.finish()
    }

    /// 手机收得慢（每一下 2 毫秒）、移动来得快：量取消晚到多久。原来 240 条移动一条不落，取消要等近半秒。
    func testOnASlowConsumerTheCancelArrivesWithinAFewInjections() async throws {
        let source = SlowInputSource(costMillis: 2)
        let injector = InputInjector(source)
        injector.send(touch(.began, 0.25))
        for step in 1...240 { injector.send(touch(.moved, 0.25 + Double(step) / 1000)) }
        let cancel = touch(.cancelled, 0.49)
        let sentAt = Date()
        injector.send(cancel)
        try await waitUntil("取消到了") { source.arrival(of: cancel) != nil }
        let waited = try XCTUnwrap(source.arrival(of: cancel)).timeIntervalSince(sentAt)
        let moves = source.events.filter { self.words([$0])[0].hasPrefix("moved") }.count
        print("慢的内容源（每次回注 2 毫秒）：取消之前送了 \(moves) 条移动，取消晚到 \(Int(waited * 1000)) 毫秒")
        XCTAssertLessThanOrEqual(moves, 2, "正送着的那一条，加排着的一条")
        XCTAssertLessThan(waited, 0.2)
        injector.finish()
    }

    /// 没有积压（内容源收得上）：每一次移动都送，一条不并。
    func testWithoutABacklogEveryMoveIsDelivered() async throws {
        let source = SlowInputSource()
        let injector = InputInjector(source)
        injector.send(touch(.began, 0.25))
        for step in 1...50 {
            injector.send(touch(.moved, 0.25 + Double(step) / 100))
            try await waitUntil("第 \(step) 次移动到了") { source.events.count == step + 1 }
        }
        injector.send(touch(.ended, 0.75))
        try await waitUntil("抬起到了") { source.events.count == 52 }
        XCTAssertEqual(source.events.count, 52, "一按、五十次移动、一抬")
        injector.finish()
    }

    /// 两根手指：按下、抬起是边界，移动不跨着它们并，也不把两根手指的并到一起。两个边界之间每根手指留最新
    /// 的一条，先后照各自头一次出现的先后。
    func testMovesAreMergedPerFingerAndNeverAcrossAPressOrALift() async throws {
        let source = SlowInputSource(blocked: true)
        let injector = InputInjector(source)
        injector.send(touch(.began, 0.2, finger: 0))
        try await waitUntil("头一根按下的那一下卡住了") { source.injectionsBegun == 1 }
        for step in 1...10 { injector.send(touch(.moved, 0.2 + Double(step) / 100, finger: 0)) }
        injector.send(touch(.began, 0.8, finger: 1))
        for step in 1...10 {
            injector.send(touch(.moved, 0.3 + Double(step) / 100, finger: 0))
            injector.send(touch(.moved, 0.8 - Double(step) / 100, finger: 1))
        }
        injector.send(touch(.ended, 0.7, finger: 1))
        for step in 1...10 { injector.send(touch(.moved, 0.4 + Double(step) / 100, finger: 0)) }
        injector.send(touch(.ended, 0.5, finger: 0))
        source.release()
        try await waitUntil("最后一下抬起到了") { source.events.last == self.touch(.ended, 0.5, finger: 0) }
        XCTAssertEqual(
            words(source.events),
            [
                "began 0@0.20", "moved 0@0.30",
                "began 1@0.80", "moved 0@0.40", "moved 1@0.70",
                "ended 1@0.70", "moved 0@0.50",
                "ended 0@0.50",
            ])
        injector.finish()
    }

    /// 拖出去又回到原地、然后抬起，都发生在回注口卡着的时候：不并成「原地按下、原地抬起」。抬起之前留的那
    /// 一条是离开过原地的。
    func testADragOutAndBackIsNotMergedIntoATap() async throws {
        let source = SlowInputSource(blocked: true)
        let injector = InputInjector(source)
        injector.send(touch(.began, 0.25))
        try await waitUntil("按下的那一下卡住了") { source.injectionsBegun == 1 }
        for step in 1...50 { injector.send(touch(.moved, 0.25 + Double(step) / 100)) }
        for step in (0..<50).reversed() { injector.send(touch(.moved, 0.25 + Double(step) / 100)) }
        injector.send(touch(.ended, 0.25))
        source.release()
        try await waitUntil("抬起到了") { source.events.last == self.touch(.ended, 0.25) }
        XCTAssertEqual(
            words(source.events), ["began 0@0.25", "moved 0@0.75", "ended 0@0.25"],
            "留着的那一条是拖得最远的那一下；抬起自己带着最后的位置")
        injector.finish()
    }

    /// 把一串事件都排进去（没有人在取），再照先后取出来。
    private func queued(_ events: [InputEvent]) -> [String] {
        var backlog = InputBacklog()
        events.forEach { backlog.add($0) }
        var left: [InputEvent] = []
        while let event = backlog.next() { left.append(event) }
        return words(left)
    }

    /// 上一次按下的移动并不到下一次按下里：同一根手指先后两次拖，各留各的。
    func testMovesOfOnePressAreNotMergedIntoTheNext() {
        var events = [touch(.began, 0.2)]
        events += (1...5).map { touch(.moved, 0.2 + Double($0) / 50) }
        events += [touch(.ended, 0.3), touch(.began, 0.6)]
        events += (1...5).map { touch(.moved, 0.6 + Double($0) / 50) }
        events.append(touch(.cancelled, 0.7))
        XCTAssertEqual(
            queued(events),
            [
                "began 0@0.20", "moved 0@0.30", "ended 0@0.30", "began 0@0.60", "moved 0@0.70",
                "cancelled 0@0.70",
            ])
    }

    /// 触控屏漏报了抬起，同一槽位直接重新按下。上一轮回到原地的补位不能跑到这次按下之后。
    func testARepeatedDownCannotInheritThePreviousPressReturnMove() {
        let events = [
            touch(.began, 0.1), touch(.moved, 0.6), touch(.moved, 0.1),
            touch(.began, 0.9), touch(.ended, 0.9),
        ]
        XCTAssertEqual(
            queued(events), ["began 0@0.10", "moved 0@0.60", "began 0@0.90", "ended 0@0.90"])
    }

    /// 不是触摸的事件（按键、要关键帧）也是边界：它前后的移动不并到一起，它排在原来的位置。
    func testAKeyPressBetweenMovesKeepsItsPlace() {
        let events: [InputEvent] = [
            touch(.began, 0.2), touch(.moved, 0.25), touch(.moved, 0.3), .keyframeRequest,
            touch(.moved, 0.4), touch(.moved, 0.5),
        ]
        XCTAssertEqual(
            queued(events), ["began 0@0.20", "moved 0@0.30", "keyframeRequest", "moved 0@0.50"])
    }

    /// 两根手指按着，一根拖出去又回来（留两条：最远的、最新的），这时另一根抬起：抬起前面每根手指只一条
    /// 移动，回来的那一根的最新位置排到抬起后面。
    func testALiftIsNotQueuedBehindAnotherFingersLatestPosition() {
        var events = [touch(.began, 0.2, finger: 0), touch(.began, 0.8, finger: 1)]
        events += (1...30).map { touch(.moved, 0.8 - Double($0) / 100, finger: 1) }
        events += (0..<30).reversed().map { touch(.moved, 0.8 - Double($0) / 100, finger: 1) }
        events += [touch(.moved, 0.3, finger: 0), touch(.ended, 0.3, finger: 0)]
        XCTAssertEqual(
            queued(events),
            [
                "began 0@0.20", "began 1@0.80", "moved 1@0.50", "moved 0@0.30", "ended 0@0.30",
                "moved 1@0.80",
            ])
    }

    /// 没见过按下的手指（按下排在这条队列之前）：没有「原地」可量，排着的移动只留最新。
    func testMovesOfAFingerWhosePressWasNotSeenKeepOnlyTheLatest() {
        let events = (1...20).map { touch(.moved, Double($0) / 40) } + [touch(.ended, 0.5)]
        XCTAssertEqual(queued(events), ["moved 0@0.50", "ended 0@0.50"])
    }

    /// 按着不动、坐标抖了一点点又回来：不算离开过原地，只留最新的一条。
    func testJitterAroundThePressPointKeepsOnlyTheLatest() {
        let events =
            [touch(.began, 0.5)] + [0.502, 0.506, 0.503, 0.5].map { touch(.moved, $0) } + [touch(.ended, 0.5)]
        XCTAssertEqual(queued(events), ["began 0@0.50", "moved 0@0.50", "ended 0@0.50"])
    }

    /// 知道画面多大的时候「离没离开过原地」照像素量：超过 8 个像素才算，画面多宽都是这个数。画面宽 2000：
    /// 0.004 是 8 个像素（抖动，留最新的），0.0045 是 9 个（离开过，留最远的）；宽 400 时 2% 才 8 个像素。
    /// 不知道画面多大时照归一化坐标的 1% 量。
    func testWithAKnownPictureSizeLeavingIsMeasuredInPixels() {
        /// 按下、拖出去 `far`、回到原地、抬起都排着：抬起前面留着的那一条移动在哪儿。
        func keptMove(_ far: Double, picture: (width: Int, height: Int)?) -> Double? {
            var backlog = InputBacklog()
            backlog.picture = picture
            let events = [
                touch(.began, 0.5), touch(.moved, 0.5 + far), touch(.moved, 0.5), touch(.ended, 0.5),
            ]
            events.forEach { backlog.add($0) }
            var moves: [Double] = []
            while let event = backlog.next() {
                if case .touch(let touch) = event, touch.phase == .moved { moves.append(touch.point.x) }
            }
            XCTAssertEqual(moves.count, 1, "抬起前面只留一条移动")
            return moves.first
        }
        XCTAssertEqual(keptMove(0.004, picture: (2000, 1000)), 0.5, "8 个像素：抖动，留最新的")
        XCTAssertEqual(keptMove(0.0045, picture: (2000, 1000)), 0.5 + 0.0045, "9 个像素：离开过，留最远的")
        XCTAssertEqual(keptMove(0.02, picture: (400, 1000)), 0.5, "宽 400 时 2% 才 8 个像素：还是抖动")
        XCTAssertEqual(keptMove(0.0225, picture: (400, 1000)), 0.5 + 0.0225, "9 个像素：离开过")
        XCTAssertEqual(keptMove(0.009, picture: nil), 0.5, "不知道画面多大：照 1% 量")
        XCTAssertEqual(keptMove(0.011, picture: nil), 0.5 + 0.011)
    }

    /// 正好 8 个像素的那一下已经送走了（改不掉了）：它不算离开过原地。之后拖出去 12 个像素又回来、抬起：
    /// 离开过的那一条还得留着——照「内容源已经看到它离开过」办的话，剩下的移动只留最新的，内容源看到的是
    /// 没离开过原地的一下（点一下）。
    func testAMoveOfExactlyTheSlackThatWasAlreadySentDoesNotCountAsHavingLeft() {
        var backlog = InputBacklog()
        backlog.picture = (width: 2000, height: 1000)
        backlog.add(touch(.began, 0.5))
        backlog.add(touch(.moved, 0.504))  // 8 个像素
        while backlog.next() != nil {}  // 都送走了
        backlog.add(touch(.moved, 0.506))  // 12 个像素：离开了
        backlog.add(touch(.moved, 0.5))  // 回到原地
        backlog.add(touch(.ended, 0.5))
        var moves: [Double] = []
        while let event = backlog.next() {
            if case .touch(let touch) = event, touch.phase == .moved { moves.append(touch.point.x) }
        }
        XCTAssertEqual(moves, [0.506], "离开过原地的那一条留着")
    }

    /// 这一次投屏的回注队列建好之后，内容源才说（或者改了）画面多大——平常就是这个先后，接收端中途换格式
    /// 也是：队列跟着照新的尺寸量。只在建队列的那一下告诉它的话，之后说的它不知道，照归一化坐标的 1% 量。
    func testThePictureSizeToldAfterTheCastBeganReachesTheQueue() async throws {
        let source = SlowInputSource(blocked: true)
        let injector = InputInjector(source)
        let router = InputRouter()
        router.castBegan(injector, notes: nil)
        router.pictureIs((width: 2000, height: 1000))
        injector.send(touch(.began, 0.25))
        try await waitUntil("按下的那一下卡住了") { source.injectionsBegun == 1 }
        injector.send(touch(.moved, 0.2545))  // 9 个像素（不到 1%）
        injector.send(touch(.moved, 0.25))
        injector.send(touch(.ended, 0.25))
        source.release()
        try await waitUntil("都到了") { source.events.count == 3 }
        let moves = source.events.compactMap { event -> Double? in
            guard case .touch(let touch) = event, touch.phase == .moved else { return nil }
            return touch.point.x
        }
        XCTAssertEqual(moves, [0.2545], "照像素量：9 个像素算离开过，留的是拖出去的那一条")
        injector.finish()
    }

    /// 拖出去又回到原地、手指还按着：内容源收上来之后，先是离开过原地的那一条，再是最新的位置——不让它以为
    /// 手指还停在外面。
    func testAfterADragOutAndBackTheLatestPositionFollowsOnceTheSourceCatchesUp() async throws {
        let source = SlowInputSource(blocked: true)
        let injector = InputInjector(source)
        injector.send(touch(.began, 0.25))
        try await waitUntil("按下的那一下卡住了") { source.injectionsBegun == 1 }
        for step in 1...50 { injector.send(touch(.moved, 0.25 + Double(step) / 100)) }
        for step in (0..<50).reversed() { injector.send(touch(.moved, 0.25 + Double(step) / 100)) }
        source.release()
        try await waitUntil("两条移动都到了") { source.events.count == 3 }
        XCTAssertEqual(words(source.events), ["began 0@0.25", "moved 0@0.75", "moved 0@0.25"])
        injector.finish()
    }
}

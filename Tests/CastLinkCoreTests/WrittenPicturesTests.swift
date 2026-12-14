import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import EasyConnSink

/// 发送可以卡在半路、可以失败的连接。
///
/// 卡着的那一下，调用方的任务被取消了也不放手——真的连接就是这样：在途的那一下撤不回来，留着工夫让它写完，
/// 写成写不成都有可能（`NWTransport.send` 的取消处理）。成了还是没成由用例说（`finish(failing:)`）。
private final class ScriptedWrites: Transport, @unchecked Sendable {
    let incoming = AsyncStream<Data> { _ in }
    private let lock = NSLock()
    private var holding: Bool
    private var failing: Bool
    private var begun = 0

    /// - Parameters:
    ///   - stalls: 发送卡在半路，到 `finish(failing:)` 才返回。
    ///   - failing: 每一次发送都以「连接没了」失败。
    init(stalls: Bool = false, failing: Bool = false) {
        holding = stalls
        self.failing = failing
    }

    /// 开始过几次发送。
    var sendsBegun: Int { lock.withLock { begun } }

    /// 卡着的那几次发送返回：照常返回，或者以「连接没了」失败。此后的发送不再卡。
    func finish(failing: Bool) {
        lock.withLock {
            self.failing = failing
            holding = false
        }
    }

    func send(_ data: Data) async throws {
        lock.withLock { begun += 1 }
        while lock.withLock({ holding }) {
            // 被取消之后 sleep 当场返回：让出去再看，不空转着占住线程。
            if (try? await Task.sleep(nanoseconds: 1_000_000)) == nil { await Task.yield() }
        }
        if lock.withLock({ failing }) { throw TransportError.closed }
    }

    func close() async {}
}

private extension MediaChannel {
    /// 和 close 在同一 actor 上排队。放行旧写的任务要等 close 挂起（或错误地直接返回）才能开始。
    func readingAtClose(_ counters: PullCounters, releasing old: ScriptedWrites, failing: Bool) async
        -> PullCounters.Live
    {
        let release = Task {
            _ = self.depth
            old.finish(failing: failing)
        }
        await close()
        let reading = counters.live(at: 0)
        await release.value
        return reading
    }
}

/// 给人看的「已发送」数的是**写成了**的画面，不是从队里取出来要写的。
///
/// 原来在取出来的那一刻就记「已发送」：写没写成不管。往一条已经坏了的连接上写的那一幅——写失败了——照样
/// 记成已发送 1、未送达 0，首页上的数和车机实际收到的对不上。现在写成了才算已发送，写失败的算未送达；
/// 正写着的那一幅两边都还不算。
final class WrittenPicturesTests: XCTestCase {
    private let key = Data([0x65])
    private let delta = Data([0x41])

    private func channel(_ counters: PullCounters) -> MediaChannel {
        MediaChannel(
            maxDepth: 64, maximumFrameAge: nil, prefetch: 0, holdNanos: 0, now: { 0 }, counters: counters)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= deadline { return XCTFail("等待超时：\(what)") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// 写失败的那一幅：已发送 0、未送达 1。
    func testAPictureWhoseWriteFailedIsNotSentButUndelivered() async throws {
        let counters = PullCounters()
        let channel = channel(counters)
        let broken = ScriptedWrites(failing: true)
        await channel.attach(broken, keyframeSink: {}, stamp: { 0 })
        await channel.grantCreditAndWrite()
        await channel.enqueueAndWrite(key, keyframe: true)
        XCTAssertEqual(broken.sendsBegun, 1, "前提：那一幅往线上写过，写失败了")
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live(picturesSent: 0, notDelivered: 1))
        await channel.close()
    }

    /// 正写着（卡在半路）的那一幅两边都还不算；写成了才算已发送。
    func testAPictureIsCountedAsSentOnlyOnceItsWriteReturned() async throws {
        let counters = PullCounters()
        let channel = channel(counters)
        let slow = ScriptedWrites(stalls: true)
        await channel.attach(slow, keyframeSink: {}, stamp: { 0 })
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true, formatEpoch: 0)
        try await eventually("那一幅卡在发送里") { slow.sendsBegun == 1 }
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live(), "正写着的：还不算已发送，也不算未送达")

        slow.finish(failing: false)
        await channel.written()
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live(picturesSent: 1))
        await channel.close()
    }

    /// 卡了半天最后失败的那一幅：未送达。之后换了一条好的连接，写成的照算——两个数加起来是取出来写过的幅数。
    func testAStuckWriteThatFailsInTheEndIsUndeliveredAndTheNextConnectionCountsAgain() async throws {
        let counters = PullCounters()
        let channel = channel(counters)
        let dying = ScriptedWrites(stalls: true)
        await channel.attach(dying, keyframeSink: {}, stamp: { 0 })
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true, formatEpoch: 0)
        try await eventually("那一幅卡在发送里") { dying.sendsBegun == 1 }

        let fresh = ScriptedWrites()
        await channel.attach(fresh, keyframeSink: {}, stamp: { 0 })
        dying.finish(failing: true)
        try await eventually("旧连接上卡着的那一幅记成未送达") { counters.live(at: 0).notDelivered == 1 }
        XCTAssertEqual(counters.live(at: 0).picturesSent, 0)

        await channel.grantCreditAndWrite()
        await channel.enqueueAndWrite(key, keyframe: true)
        try await eventually("新连接上那一幅写成了") { counters.live(at: 0).picturesSent == 1 }
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live(picturesSent: 1, notDelivered: 1))
        await channel.close()
    }

    /// 换连接时旧连接上正写着的那一幅后来写成了：它是写出去了的，算已发送。
    func testAWriteThatFinishesOnAReplacedConnectionStillCountsAsSent() async throws {
        let counters = PullCounters()
        let channel = channel(counters)
        let old = ScriptedWrites(stalls: true)
        await channel.attach(old, keyframeSink: {}, stamp: { 0 })
        await channel.grantCredit()
        await channel.enqueue(key, keyframe: true, formatEpoch: 0)
        try await eventually("那一幅卡在发送里") { old.sendsBegun == 1 }

        await channel.attach(ScriptedWrites(), keyframeSink: {}, stamp: { 0 })
        old.finish(failing: false)
        try await eventually("旧连接上那一幅写成了") { counters.live(at: 0).picturesSent == 1 }
        XCTAssertEqual(counters.live(at: 0).notDelivered, 0)
        await channel.close()
    }

    func testClosingWaitsForTheDetachedWritersLastPictureBeforeSettling() async throws {
        for failing in [false, true] {
            let counters = PullCounters()
            let channel = channel(counters)
            let old = ScriptedWrites(stalls: true)
            await channel.attach(old, link: 1, keyframeSink: {})
            await channel.grantCredit()
            await channel.enqueue(key, keyframe: true)
            try await eventually("旧连接有一幅还在写") { old.sendsBegun == 1 }
            await channel.detach(link: 1)
            let final = await channel.readingAtClose(counters, releasing: old, failing: failing)
            XCTAssertEqual(final.picturesSent, failing ? 0 : 1)
            XCTAssertEqual(final.notDelivered, failing ? 1 : 0)
        }
    }

    /// 空帧（车机来要、这边一直没有新画面时回的那一下）写成了也不算一幅画面。
    func testEmptyFramesAreNotPictures() async throws {
        let counters = PullCounters()
        let channel = MediaChannel(
            maxDepth: 64, maximumFrameAge: nil, prefetch: 0, holdNanos: 5_000_000, now: { 0 },
            counters: counters)
        let line = ScriptedWrites()
        await channel.attach(line, keyframeSink: {}, stamp: { 0 })
        await channel.grantCredit()
        try await eventually("等了 5 毫秒没有画面：回了一个空帧") { line.sendsBegun == 1 }
        await channel.written()
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live(), "空帧不算画面")

        await channel.enqueue(key, keyframe: true, formatEpoch: 0)
        await channel.grantCreditAndWrite()
        try await eventually("画面写出去了") { counters.live(at: 0).picturesSent == 1 }
        XCTAssertEqual(counters.live(at: 0), PullCounters.Live(picturesSent: 1))
        await channel.close()
    }
}

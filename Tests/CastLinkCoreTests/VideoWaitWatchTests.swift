import CastLinkPorts
import XCTest

@testable import CastLinkCore

/// 画面帧从内容源收到、到交给接收端之间等了多久（`VideoWaitWatch`）：只量、只在等过的时候记。
final class VideoWaitWatchTests: XCTestCase {
    private let ms: Int64 = 1_000_000

    private func fields(_ note: DiagnosticNote?) -> [String] {
        guard let note else { return [] }
        return [note.topic] + note.fields.map { "\($0.name)=\($0.value)" }
    }

    /// 平常：帧到手就交出去，等的不到限。一笔都不记，收场也不记。
    func testFramesTakenOnTimeAreNeverNoted() {
        var watch = VideoWaitWatch()
        for index in 0..<600 {
            let now = Int64(index) * 16 * ms
            XCTAssertNil(watch.taking(stamped: now - 3 * ms, bytes: 9_000, now: now))
        }
        XCTAssertNil(watch.taking(stamped: 0, bytes: 1, now: 249 * ms), "差一毫秒到限")
        XCTAssertNil(watch.ended(now: 10_000 * ms))
    }

    /// 发送卡了两秒、放开：排着的一帧一帧交出去，头一帧等得最久。等过限的那一段过去（取到一帧没等过限的）
    /// 记一笔：最久等了多久、几帧、多少字节、从头一帧迟的到缓过来用了多久。
    func testASpellOfLateFramesIsNotedOnceItIsOver() {
        var watch = VideoWaitWatch()
        XCTAssertNil(watch.taking(stamped: 0, bytes: 100, now: 1 * ms))
        // 卡到 2000 毫秒：这当中到的帧在 16、32、48…… 毫秒；放开之后每 2 毫秒交一帧。
        XCTAssertNil(watch.taking(stamped: 16 * ms, bytes: 1_000, now: 2_000 * ms))
        XCTAssertNil(watch.taking(stamped: 32 * ms, bytes: 2_000, now: 2_002 * ms))
        XCTAssertNil(watch.taking(stamped: 1_700 * ms, bytes: 3_000, now: 2_004 * ms))
        XCTAssertNil(watch.taking(stamped: 1_754 * ms, bytes: 4_000, now: 2_004 * ms), "正好到限的算")
        let note = watch.taking(stamped: 2_000 * ms, bytes: 5_000, now: 2_010 * ms)
        XCTAssertEqual(
            fields(note),
            ["session.video.waited", "spell=1", "maxMs=1984", "frames=4", "bytes=10000", "forMs=10"])

        XCTAssertNil(watch.taking(stamped: 2_016 * ms, bytes: 100, now: 2_017 * ms))
        XCTAssertNil(watch.ended(now: 3_000 * ms), "记过的收场不再记")
    }

    /// 第二段照样记，编号接着往下。
    func testEachSpellIsNotedWithItsOwnNumbers() {
        var watch = VideoWaitWatch()
        XCTAssertNil(watch.taking(stamped: 0, bytes: 10, now: 400 * ms))
        XCTAssertEqual(
            fields(watch.taking(stamped: 400 * ms, bytes: 10, now: 401 * ms)),
            ["session.video.waited", "spell=1", "maxMs=400", "frames=1", "bytes=10", "forMs=1"])
        XCTAssertNil(watch.taking(stamped: 1_000 * ms, bytes: 20, now: 1_900 * ms))
        XCTAssertNil(watch.taking(stamped: 1_016 * ms, bytes: 30, now: 1_901 * ms))
        XCTAssertEqual(
            fields(watch.taking(stamped: 1_900 * ms, bytes: 10, now: 1_905 * ms)),
            ["session.video.waited", "spell=2", "maxMs=900", "frames=2", "bytes=50", "forMs=5"])
    }

    /// 等着的那一段还没过去会话就没了：收场时记，标上「没缓过来」。
    func testASpellStillOpenWhenTheSessionEndsIsNotedThen() {
        var watch = VideoWaitWatch()
        XCTAssertNil(watch.taking(stamped: 0, bytes: 700, now: 3_000 * ms))
        XCTAssertNil(watch.taking(stamped: 16 * ms, bytes: 300, now: 3_500 * ms))
        XCTAssertEqual(
            fields(watch.ended(now: 4_000 * ms)),
            [
                "session.video.waited", "spell=1", "maxMs=3484", "frames=2", "bytes=1000", "forMs=1000",
                "open=1",
            ])
        XCTAssertNil(watch.ended(now: 4_001 * ms), "收场只记一次")
    }

    /// 一条会话上逐段记的有个数：再多的不一段一笔，收场时并成一笔（几段、最久的、一共几帧多少字节）。
    func testOnlyTheFirstSpellsAreNotedOneByOneTheRestAreSummedAtTheEnd() {
        var watch = VideoWaitWatch()
        var now: Int64 = 0
        var noted = 0
        let spells = VideoWaitWatch.notedSpells + 3
        for spell in 1...spells {
            now += 1_000 * ms
            // 第 spell 段：一帧等了 900 − spell 毫秒——越往后越短，并起来的那一笔里最久的是并进去的头一段。
            XCTAssertNil(watch.taking(stamped: now - Int64(900 - spell) * ms, bytes: 100, now: now))
            now += 1 * ms
            if watch.taking(stamped: now, bytes: 100, now: now) != nil { noted += 1 }
        }
        XCTAssertEqual(noted, VideoWaitWatch.notedSpells)
        XCTAssertEqual(
            fields(watch.ended(now: now)),
            [
                "session.video.waited", "spells=3", "maxMs=\(900 - VideoWaitWatch.notedSpells - 1)",
                "frames=3", "bytes=300",
            ])
    }

    /// 逐段记满了之后还开着的那一段，收场时算进并起来的那一笔。
    func testASpellOpenPastTheLimitIsCountedInTheSum() {
        var watch = VideoWaitWatch()
        var now: Int64 = 0
        for _ in 1...VideoWaitWatch.notedSpells {
            now += 1_000 * ms
            XCTAssertNil(watch.taking(stamped: now - 300 * ms, bytes: 100, now: now))
            XCTAssertNotNil(watch.taking(stamped: now, bytes: 100, now: now))
        }
        now += 1_000 * ms
        XCTAssertNil(watch.taking(stamped: now - 5_000 * ms, bytes: 64, now: now))
        XCTAssertEqual(
            fields(watch.ended(now: now + 10 * ms)),
            ["session.video.waited", "spells=1", "maxMs=5000", "frames=1", "bytes=64", "open=1"])
    }

    /// 时间戳比钟还靠后一点（内容源保证时间戳递增，可能比此刻多出几纳秒）：没等过。
    func testAStampAheadOfTheClockCountsAsOnTime() {
        var watch = VideoWaitWatch()
        XCTAssertNil(watch.taking(stamped: 1_000 * ms + 5, bytes: 1, now: 1_000 * ms))
        XCTAssertNil(watch.ended(now: 2_000 * ms))
    }
}

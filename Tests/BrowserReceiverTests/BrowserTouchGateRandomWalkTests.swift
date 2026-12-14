import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 照种子随便排一位浏览器观众的一段：它说「准备好了」（换解码器、换解码路径）、手机出关键帧和增量帧（两种
/// 编码）、连接堵住和放开、一口气涌来把它堵到清队、钟往前走、它按下 / 拖动 / 抬起——不管怎么夹着来，转给内容源
/// 的触摸和照规矩写出来的是同一串。
///
/// 规矩不照会话里的记号写，照**从外面看得见的**写：
/// - 「屏上有新画面」= 最近一次「画面作废」之后给它的关键帧里，有一幅**真的到了它那一头**（在通道送达的消息里
///   找得到那一幅的记号）。放进了发送队列、正卡在发送里的不算。
/// - 「画面作废」= 它说了一次「准备好了」；它收不动、排着的被清掉了；来了一帧它播不了的编码；码流换了编码
///   （要它重建解码器，新编码的头一个关键帧算作废之后的）。
/// - 有新画面、这一下又不是「不算数的一下」时按下 / 拖动才转；没有新画面时按下的那一下到全抬起来为止都不算数。
/// - 作废的那一刻还按着的手指当场取消（不是抬起），这一下到全抬起来为止不算数。
/// - 连接没了的时候还按着的手指抬起。
final class BrowserTouchGateRandomWalkTests: XCTestCase {
    private struct Dice {
        private var generator: SeededGenerator
        /// 种子直接当起点：相邻的种子出来的是两串不相干的数（拿种子去乘步长的话，相邻的种子只是同一串数错开一格）。
        init(seed: UInt64) { generator = SeededGenerator(seed: seed &+ 0xD1B5_4A32_D192_ED03) }
        mutating func below(_ bound: Int) -> Int { Int(generator.next() % UInt64(bound)) }
    }

    /// 记号：夹在关键帧画面里的六个字节，中间两个是这一幅的编号。没有 0x00–0x03，不会被当成起始码。
    private static func marker(_ number: Int) -> Data {
        Data([0xC7, 0xD3, UInt8(0x10 + number / 128), UInt8(0x10 + number % 128), 0xD3, 0xC7])
    }

    private static func annexB(_ units: [Data]) -> Data {
        units.reduce(Data()) { $0 + Data([0, 0, 0, 1]) + $1 }
    }

    private static func frame(codec: VideoCodec, key number: Int?, size: Int) -> MediaFrame {
        let body = (number.map(marker) ?? Data()) + Data(repeating: 0x55, count: size)
        let annexB: Data
        switch (codec, number != nil) {
        case (.h264, true):
            annexB = Self.annexB([H264Fixtures.sps64x48, H264Fixtures.pps64x48, Data([0x65, 0x88]) + body])
        case (.h264, false):
            annexB = Self.annexB([Data([0x41, 0x9A]) + body])
        case (_, true):
            annexB = Self.annexB([Data([0x26, 0x01]) + body])
        case (_, false):
            annexB = Self.annexB([Data([0x02, 0x01]) + body])
        }
        return .video(VideoFrame(codec: codec, annexB: annexB, ptsNanos: 0, keyframe: number != nil))
    }

    /// 照规矩写的那一份（见类型说明）。
    private struct Model {
        var ready = false
        var webcodecs = true
        var decodesH265 = false
        /// 告诉过页面的编码（WebCodecs 这条路才有；空的是还没告诉过、或者刚来过一帧它播不了的）。
        var announced = ""
        /// 最近一次作废之后给它的关键帧的编号。
        var candidates: [Int] = []
        var down = false
        var ignoring = false
        var lastX = ""
        var expected: [String] = []

        var cancelled = 0

        mutating func invalidate() {
            candidates = []
            guard down else { return }
            expected.append("cancelled:0@\(lastX)")
            down = false
            ignoring = true
            cancelled += 1
        }
    }

    /// 这一趟里各种要紧的情形各撞到了几回：一回都撞不到的话这条用例就是瞎的，照样算失败。
    private struct Seen {
        var passedOn = 0
        /// 关键帧给了它、还没到它那一头的当口按下去（不该转）。
        var heldWhileTheKeyframeWasInFlight = 0
        var heldWithNoKeyframeAtAll = 0
        var cancelledWhenThePictureWentAway = 0
        var clears = 0
        var quietSpellsAfterAClear = 0
    }

    private func walk(seed: UInt64, steps: Int, seen: inout Seen) async throws {
        var dice = Dice(seed: seed)
        let fixture = ViewerFixture()
        var model = Model()
        var journal: [String] = []
        var blocked = false
        var keys = 0
        var deliveredKeys: Set<Int> = []
        var scanned = 0
        var clearedOnce = false
        let places = ["0.125", "0.25", "0.375", "0.5", "0.625", "0.75", "0.875"]

        func note(_ text: String) { journal.append("\(journal.count) \(text)") }
        func story() -> String { "种子 \(seed)：\n" + journal.suffix(30).joined(separator: "\n") }

        /// 会话把到此刻为止它收到的消息都办完了。
        func handled() async throws {
            let before = await fixture.session.pongsSent
            fixture.channel.push(#"{"type":"ping","t0":0}"#)
            try await eventually("前面的消息办完了。\(story())", seconds: 10) {
                await fixture.session.pongsSent > before
            }
        }

        /// 发送那一头停稳：没堵着就等发空；堵着就等发送任务卡在那一条上（或者本来就没有东西要发）。
        func settled() async throws {
            try await eventually("发送停稳。\(story())", seconds: 10) {
                fixture.session.pendingOutboundBytes == 0 || (blocked && fixture.channel.parkedSends == 1)
            }
        }

        /// 到了它那一头的关键帧有哪些（从通道送达的消息里认记号）。
        func refreshDelivered() {
            let delivered = fixture.channel.delivered
            for message in delivered[scanned...] {
                guard case .binary(let data) = message, let found = data.range(of: Data([0xC7, 0xD3])) else {
                    continue
                }
                let high = Int(data[found.upperBound]) - 0x10
                let low = Int(data[found.upperBound + 1]) - 0x10
                deliveredKeys.insert(high * 128 + low)
            }
            scanned = delivered.count
        }

        func fresh() -> Bool {
            refreshDelivered()
            return model.ready && model.candidates.contains { deliveredKeys.contains($0) }
        }

        /// 手机出一帧，照规矩把那一份也走一步。
        func send(codec: VideoCodec, key: Bool, size: Int) async {
            let number = key ? keys : nil
            if key { keys += 1 }
            let heldBefore = await fixture.session.account.mediaHeldBack
            let clearsBefore = fixture.session.flow.clears
            await fixture.send(Self.frame(codec: codec, key: number, size: size))
            let held = await fixture.session.account.mediaHeldBack > heldBefore
            let cleared = fixture.session.flow.clears > clearsBefore
            note("出一帧 \(codec) \(key ? "关键帧 #\(number ?? -1)" : "增量帧") \(size) 字节\(cleared ? "（清队）" : "")")
            guard model.ready else { return }
            if cleared {
                model.invalidate()
                seen.clears += 1
                clearedOnce = true
            }
            // 它收不动的那一段里这一帧没给它，后面的规矩轮不到。
            if cleared || (key && held) { return }
            if codec == .h265, !model.decodesH265 {
                // 增量帧在它收不动、没给它的时候也走不到这一步；那时候本来就作废着，多作废一次没有分别。
                model.invalidate()
                model.announced = ""
                return
            }
            guard key, let number else { return }
            if model.webcodecs {
                let name = codec == .h265 ? "hvc1" : "h264"
                if name != model.announced {
                    model.announced = name
                    model.invalidate()
                }
            }
            model.candidates.append(number)
        }

        func check(_ what: String) async throws {
            let expected = model.expected
            try await eventually("\(what)：触摸该是 \(expected.suffix(6))。\(story())", seconds: 10) {
                fixture.inputs.touches.count >= expected.count
            }
            // 多出来的晚一步才到：办完的消息之后再让一让。
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(fixture.inputs.touches, expected, "\(what)。\(story())")
            let kicked = await fixture.session.account.kicked
            XCTAssertFalse(kicked, "这一段里没有该断开它的事。\(story())")
        }

        for _ in 0..<steps {
            switch dice.below(100) {
            case 0..<8:
                model.webcodecs = dice.below(10) < 7
                model.decodesH265 = model.webcodecs && dice.below(2) == 0
                let page = TestPageNumbers.shared.next()
                let decoder = model.webcodecs ? "webcodecs" : "mse"
                fixture.channel.push(
                    #"{"type":"ready","decoder":"\#(decoder)","viewer":"\#(page)","h265":\#(model.decodesH265)}"#
                )
                note("准备好了 \(decoder) h265=\(model.decodesH265)")
                try await handled()
                model.ready = true
                model.announced = model.webcodecs ? "h264" : ""
                model.invalidate()
            case 8..<24:
                await send(codec: .h264, key: true, size: 40 + dice.below(200))
            case 24..<40:
                await send(codec: .h264, key: false, size: 40 + dice.below(200))
            case 40..<46:
                await send(codec: .h265, key: true, size: 40 + dice.below(200))
            case 46..<49:
                await send(codec: .h265, key: false, size: 40 + dice.below(200))
            case 49..<55:
                fixture.channel.block()
                blocked = true
                note("堵住")
            case 55..<66:
                fixture.channel.unblock()
                blocked = false
                note("放开")
            case 66..<70:
                // 一口气涌来五大帧：堵着的时候足够把它堵到清队。
                await send(codec: .h264, key: true, size: 300_000)
                for _ in 0..<4 { await send(codec: .h264, key: false, size: 300_000) }
            case 70..<88:
                try await settled()
                let spot = places.filter { $0 != model.lastX }[dice.below(places.count - 1)]
                let allowed = fresh() && !model.ignoring
                note("按在 \(spot)（\(allowed ? "该转" : "不该转")）")
                fixture.channel.push(#"{"type":"touches","points":[{"id":1,"x":\#(spot),"y":0.5}]}"#)
                try await handled()
                if allowed {
                    model.expected.append("\(model.down ? "moved" : "began"):0@\(spot)")
                    model.down = true
                    model.lastX = spot
                    seen.passedOn += 1
                } else {
                    if model.ready, !model.ignoring {
                        if model.candidates.isEmpty {
                            seen.heldWithNoKeyframeAtAll += 1
                        } else {
                            seen.heldWhileTheKeyframeWasInFlight += 1
                        }
                    }
                    XCTAssertFalse(model.down, "照规矩，按着的手指在画面作废的那一刻就取消了。\(story())")
                    model.ignoring = true
                }
            case 88..<96:
                try await settled()
                note("全抬起来")
                fixture.channel.push(#"{"type":"touches","points":[]}"#)
                try await handled()
                if model.down { model.expected.append("ended:0@\(model.lastX)") }
                model.down = false
                model.ignoring = false
            default:
                // 钟只在没堵着、发空了的时候往前走：堵着走十几秒是真卡死，该断开，不在这一条里。
                guard !blocked else { continue }
                try await settled()
                // 安静的两段，各十一秒，每段末了它说一句不用回话的（要关键帧）：手里没有等它收的东西，清过队
                // 的也不该因此被当成卡死断开。
                // （没说过「准备好了」的时候它要关键帧没人理，那两句就不说了，光走钟。）
                for _ in 0..<2 {
                    fixture.clock.advance(seconds: 11)
                    guard model.ready else { continue }
                    let asked = await fixture.session.account.viewerKeyframesAsked
                    fixture.channel.push(#"{"type":"keyframe"}"#)
                    // 等这一句办完再往下（它不回话，照「应了几次」认）；断开了的也不再等。
                    try await eventually("那一句办完了。\(story())", seconds: 10) {
                        let account = await fixture.session.account
                        return account.viewerKeyframesAsked > asked || account.kicked
                    }
                }
                note("安静了两段，各 11 秒")
                let kicked = await fixture.session.account.kicked
                XCTAssertFalse(kicked, "手里没有等它收的东西，不该被当成卡死断开。\(story())")
                guard !kicked else { return }
                try await handled()
                if clearedOnce { seen.quietSpellsAfterAClear += 1 }
            }
            try await check("第 \(journal.count) 步之后")
        }

        fixture.channel.unblock()
        fixture.channel.hangUp()
        if model.down { model.expected.append("ended:0@\(model.lastX)") }
        try await eventually("收场。\(story())", seconds: 10) { fixture.inputs.finished }
        XCTAssertEqual(fixture.inputs.touches, model.expected, "连接没了，还按着的抬起。\(story())")
        seen.cancelledWhenThePictureWentAway += model.cancelled
    }

    func testHoweverItGoesOnlyTouchesOnAPictureThatReachedTheViewerArePassedOn() async throws {
        var seen = Seen()
        for seed in 0..<120 {
            try await walk(seed: seedBase &+ UInt64(seed), steps: 70, seen: &seen)
        }
        print("触摸闸口随便走：\(seen)")
        XCTAssertGreaterThan(seen.passedOn, 100)
        XCTAssertGreaterThan(seen.heldWhileTheKeyframeWasInFlight, 20, "关键帧卡在发送里的当口按下去")
        XCTAssertGreaterThan(seen.heldWithNoKeyframeAtAll, 20)
        XCTAssertGreaterThan(seen.cancelledWhenThePictureWentAway, 20)
        XCTAssertGreaterThan(seen.clears, 10, "堵到清队")
        XCTAssertGreaterThan(seen.quietSpellsAfterAClear, 10, "清过队之后安静十几秒")
    }
}

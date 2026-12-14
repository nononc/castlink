import CastLinkCore
import Foundation
import XCTest

@testable import VideoFraming

/// 照种子随便排的用例从哪个种子起：平时是 0（固定的那一组，败了能原样重放）；`CASTLINK_FUZZ_SEED=数字` 换一组
/// （`Tools/ci/fuzz-seeds.sh`；想多试些排法就换着多跑几遍）。
private let seedBase = UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 0

/// 基本流 → 访问单元切分。夹具是 x264 真实码流，期望值取自 ffprobe / ffmpeg `trace_headers`：
/// - `fx_nob.h264`：64x48，5 帧 I P P I P（无 B 帧，每帧 1 切片）。
/// - `fx_b.h264`：64x48，6 帧，解码序 I P B B P B（每帧 2 切片，`first_mb_in_slice` = 0 / 8）。
final class H264AccessUnitSplitterTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "h264"))
        return try Data(contentsOf: url)
    }

    private func split(_ data: Data, chunk: Int) -> [H264AccessUnitSplitter.AccessUnit] {
        var splitter = H264AccessUnitSplitter()
        var units: [H264AccessUnitSplitter.AccessUnit] = []
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + chunk)
            units += splitter.append(Data(data[offset..<end]))
            offset = end
        }
        units += splitter.finish()
        return units
    }

    func testSplitsStreamWithoutBFrames() throws {
        let stream = try fixture("fx_nob")
        let units = split(stream, chunk: stream.count)
        XCTAssertEqual(units.map(\.isKeyframe), [true, false, false, true, false], "ffprobe: I P P I P")
        XCTAssertEqual(units.map(\.hasBSlice), [false, false, false, false, false])
        // ffprobe 的包长：1493 / 10 / 10 / 904 / 36；x264 对非首 NAL 用 3 字节起始码，
        // 这里统一成 4 字节，所以首帧多 2（SEI、IDR）、第四帧多 1（IDR）。
        XCTAssertEqual(units.map(\.annexB.count), [1495, 10, 10, 905, 36])
        let types = try units.map { try AnnexB.units(in: $0.annexB).map { $0[$0.startIndex] & 0x1F } }
        XCTAssertEqual(types, [[7, 8, 6, 5], [1], [1], [7, 8, 5], [1]])
    }

    func testSplitsMultiSliceStreamAndFlagsBFrames() throws {
        let stream = try fixture("fx_b")
        let units = split(stream, chunk: stream.count)
        XCTAssertEqual(units.count, 6, "两个切片属于同一帧，不能切成两帧")
        XCTAssertEqual(units.map(\.isKeyframe), [true, false, false, false, false, false])
        XCTAssertEqual(
            units.map(\.hasBSlice), [false, false, true, true, false, true],
            "trace_headers 的 slice_type：7,5,6,6,5,6（%5==1 为 B）")
        let types = try units.map { try AnnexB.units(in: $0.annexB).map { $0[$0.startIndex] & 0x1F } }
        XCTAssertEqual(types, [[7, 8, 6, 5, 5], [1, 1], [1, 1], [1, 1], [1, 1], [1, 1]])
    }

    /// 切出来的 NAL 内容与原码流逐字节一致（不丢、不多、不改）。
    func testPreservesEveryNALByte() throws {
        for name in ["fx_nob", "fx_b"] {
            let stream = try fixture(name)
            let original = try AnnexB.units(in: stream)
            let rebuilt = try split(stream, chunk: stream.count).flatMap { try AnnexB.units(in: $0.annexB) }
            XCTAssertEqual(rebuilt, original, name)
        }
    }

    /// 增量喂入：无论网络/管道怎么切块（含把起始码劈开），结果都与一次喂完相同。
    func testChunkingDoesNotChangeResult() throws {
        for name in ["fx_nob", "fx_b"] {
            let stream = try fixture(name)
            let whole = split(stream, chunk: stream.count)
            for chunk in [1, 2, 3, 4, 5, 7, 13, 64, 511, 1024] {
                XCTAssertEqual(split(stream, chunk: chunk), whole, "\(name) 每块 \(chunk) 字节")
            }
        }
    }

    /// 实时管道的固有滞后：一帧要等下一帧的头一个 NAL **开了头**才确认结束——看得到它的 NAL 头（切片还要看到
    /// 头后面那一个字节）就够，不用等它整个读完。
    func testFrameIsEmittedAsSoonAsTheNextFrameBegins() throws {
        let sc = Data([0, 0, 0, 1])
        let idr = Data([0x65, 0x88, 0x84, 0x21])
        let slice = Data([0x41, 0x9A, 0x38, 0x11])
        var splitter = H264AccessUnitSplitter()
        XCTAssertTrue(splitter.append(sc + idr).isEmpty, "只有一帧时还不知道它结束没有")
        let emitted = splitter.append(sc + slice)
        XCTAssertEqual(emitted.count, 1, "下一帧的切片开了头（first_mb_in_slice 是 0）：前一帧就此结束")
        XCTAssertEqual(emitted.first?.annexB, sc + idr)
        XCTAssertTrue(emitted.first?.isKeyframe ?? false)
        XCTAssertTrue(splitter.append(sc).isEmpty, "后面再来的起始码不会把它再吐一遍")
        XCTAssertEqual(splitter.finish().map(\.annexB), [sc + slice])
    }

    // MARK: 一帧一帧喂进来时滞后几帧（管道上读编码器的输出就是这样）

    private static let startCode = Data([0, 0, 0, 1])
    private static let delimiter = Data([0, 0, 0, 1, 0x09, 0xF0])
    /// 单片的一帧：`first_mb_in_slice` 是 0（头后面那个字节最高位是 1），最后一个字节是帧的编号。
    private func frame(_ number: UInt8) -> Data { Self.startCode + Data([0x41, 0xE0, number]) }
    /// 一帧里靠后的一片：`first_mb_in_slice` 不是 0。
    private func laterSlice(_ number: UInt8) -> Data { Self.startCode + Data([0x41, 0x20, number]) }

    /// 一块一块喂：每喂一块吐了哪几帧（写成帧里各片的最后一个字节），最后一项是收尾吐的。
    private func fed(_ chunks: [Data]) -> [[[UInt8]]] {
        var splitter = H264AccessUnitSplitter()
        func numbers(_ units: [H264AccessUnitSplitter.AccessUnit]) -> [[UInt8]] {
            units.map { unit in
                ((try? AnnexB.units(in: unit.annexB)) ?? []).filter { ($0.first ?? 0) & 0x1F == 1 }
                    .compactMap(\.last)
            }
        }
        return chunks.map { numbers(splitter.append($0)) } + [numbers(splitter.finish())]
    }

    /// 没有分隔符的单片码流：滞后一帧——第 N+1 帧的切片开了头，第 N 帧就出来。
    /// 早先是两帧：要等第 N+1 帧整个读完（第 N+2 帧的起始码到了）才认它开了新的一帧，五帧喂完每次吐
    /// 0、0、1、1、1，收尾一口气吐两帧。
    func testSingleSliceFramesWithoutDelimitersLagOneFrame() {
        let outputs = fed((1...5).map(frame))
        XCTAssertEqual(outputs, [[], [[1]], [[2]], [[3]], [[4]], [[5]]])
    }

    /// 每帧前面带分隔符：滞后一帧（下一帧的分隔符一到，这一帧就出来）。
    func testFramesLedByADelimiterLagOneFrame() {
        let outputs = fed((1...5).map { Self.delimiter + frame($0) })
        XCTAssertEqual(outputs, [[], [[1]], [[2]], [[3]], [[4]], [[5]]])
    }

    /// 每帧后面跟一个分隔符：不滞后——分隔符只能在一帧开头，它的 NAL 头一到这一帧就出来，不用等它后面再来
    /// 起始码。喂帧的那一头要一帧一出就用上的，这样垫（`Tools/browser-e2e/pace.mjs` 就是这么垫的）。
    func testADelimiterAfterEachFrameLetsItOutAtOnce() {
        let outputs = fed((1...5).map { frame($0) + Self.delimiter })
        XCTAssertEqual(outputs, [[[1]], [[2]], [[3]], [[4]], [[5]], []])
    }

    /// 一帧两片：整帧喂、一片一片喂都是滞后一帧，两片在同一帧里，次序不乱。
    func testMultiSliceFramesLagOneFrameAndKeepTheirSlicesTogether() {
        let frames = (1...4).map { frame(UInt8($0 * 10)) + laterSlice(UInt8($0 * 10 + 1)) }
        XCTAssertEqual(fed(frames), [[], [[10, 11]], [[20, 21]], [[30, 31]], [[40, 41]]])
        let slices = (1...4).flatMap { [frame(UInt8($0 * 10)), laterSlice(UInt8($0 * 10 + 1))] }
        XCTAssertEqual(
            fed(slices), [[], [], [[10, 11]], [], [[20, 21]], [], [[30, 31]], [], [[40, 41]]],
            "靠后的那一片开头不算新的一帧")
    }

    /// 参数集开头的关键帧跟在一帧后面：参数集的 NAL 头一到前一帧就出来。
    func testAFrameIsLetOutWhenParameterSetsBegin() {
        let sets = Self.startCode + Data([0x67, 0x42]) + Self.startCode + Data([0x68, 0xCB])
        let key = sets + Self.startCode + Data([0x65, 0x88, 9])
        var splitter = H264AccessUnitSplitter()
        XCTAssertTrue(splitter.append(frame(1)).isEmpty)
        // 只来了起始码和参数集的头一个字节。
        XCTAssertEqual(splitter.append(key.prefix(5)).map(\.annexB), [frame(1)])
        XCTAssertTrue(splitter.append(key.dropFirst(5)).isEmpty)
        let last = splitter.finish()
        XCTAssertEqual(last.map(\.annexB), [key])
        XCTAssertEqual(last.map(\.isKeyframe), [true])
    }

    /// 起始码、NAL 头正好断在两块之间：一个字节一个字节喂，前一帧在下一帧「起始码 + NAL 头 + 头后面那个字节」
    /// 到齐的那一个字节上出来，不早不晚。
    func testAStartCodeSplitAcrossChunksLetsTheFrameOutWhenTheNextHeaderIsComplete() {
        let frames = (1...4).map(frame)
        let stream = frames.reduce(Data(), +)
        var splitter = H264AccessUnitSplitter()
        var emittedAt: [Int] = []
        var units: [Data] = []
        for (offset, byte) in stream.enumerated() {
            for unit in splitter.append(Data([byte])) {
                emittedAt.append(offset)
                units.append(unit.annexB)
            }
        }
        // 每帧 7 个字节（起始码 4、NAL 头 1、头后面 1、编号 1）：第 k 帧（从 0 数）开头在 7k，它的第 6 个
        // 字节（下标 7k+5）到了，第 k-1 帧出来。
        XCTAssertEqual(emittedAt, [12, 19, 26])
        XCTAssertEqual(units, Array(frames.prefix(3)))
        XCTAssertEqual(splitter.finish().map(\.annexB), [frames[3]])
        XCTAssertTrue(splitter.finish().isEmpty, "收尾两次不多吐")
    }

    /// 块怎么切都不改结果：同一段码流整块喂、每 1–9 个字节喂，吐出来的帧一样（只是早晚不同）。
    func testChunkingNeverChangesWhichFramesComeOut() {
        var stream = Data()
        for number in UInt8(1)...12 {
            let key = number % 4 == 1
            if key { stream += Self.startCode + Data([0x67, 0x42]) + Data([0, 0, 1, 0x68, 0xCB]) }
            if number % 3 == 0 { stream += Self.delimiter }
            stream += key ? Data([0, 0, 1, 0x65, 0x88, number]) : frame(number)
            if number % 2 == 0 { stream += laterSlice(number) }
        }
        let whole = split(stream, chunk: stream.count)
        XCTAssertEqual(whole.count, 12)
        for chunk in 1...9 {
            XCTAssertEqual(split(stream, chunk: chunk), whole, "每 \(chunk) 个字节一块")
        }
    }

    // MARK: 照种子造的码流

    /// 固定种子的随机数（SplitMix64）。
    private struct Dice {
        var state: UInt64
        mutating func below(_ bound: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(bound))
        }
    }

    /// 400 个种子各造一段码流：每帧前面随便带不带分隔符、参数集、补充信息，一到三片（头一片
    /// `first_mb_in_slice` 是 0），起始码三个字节、四个字节混着，NAL 后面随便垫零；再随便切块喂。核：
    /// - 吐出来的帧就是造的时候的那几帧（NAL 一个不少、不串帧，起始码统一成四个字节），带不带关键帧标记对；
    /// - 每一帧最晚在「下一帧头一个 NAL 的头——是切片的话再加头后面那个字节——所在的那一块」喂完时就出来了
    ///   （滞后一帧，不多）；最后一帧在收尾时出来。
    func testRandomStreamsSplitIntoTheFramesTheyWereBuiltFromAndLagOneFrame() {
        for seed in (1...400).map({ seedBase &+ UInt64($0) }) {
            var dice = Dice(state: seed)
            func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8(1 + dice.below(255)) } }
            var stream = Data()
            var expected: [Data] = []
            var keyframes: [Bool] = []
            // 第 k 帧（从 0 数）「说得出它开了新的一帧」的那个字节在码流里的下标。
            var decisive: [Int] = []
            let frames = 2 + dice.below(7)
            for _ in 0..<frames {
                var nals: [[UInt8]] = []
                if dice.below(3) == 0 { nals.append([0x09, 0xF0]) }
                let key = dice.below(4) == 0
                if key || dice.below(6) == 0 {
                    nals.append([0x67] + bytes(3))
                    nals.append([0x68] + bytes(2))
                }
                if dice.below(5) == 0 { nals.append([0x06] + bytes(2)) }
                let slices = 1 + dice.below(3)
                for slice in 0..<slices {
                    let second = slice == 0 ? UInt8(0x80 | dice.below(128)) : UInt8(1 + dice.below(127))
                    nals.append([key ? 0x65 : 0x41, second] + bytes(1 + dice.below(6)))
                }
                var unit = Data()
                for (index, nal) in nals.enumerated() {
                    if dice.below(2) == 0 { stream.append(0) }
                    stream.append(contentsOf: [0, 0, 1])
                    if index == 0 {
                        let isSlice = (1...5).contains(nal[0] & 0x1F)
                        decisive.append(stream.count + (isSlice ? 1 : 0))
                    }
                    stream.append(contentsOf: nal)
                    for _ in 0..<dice.below(3) { stream.append(0) }
                    unit.append(contentsOf: [0, 0, 0, 1])
                    unit.append(contentsOf: nal)
                }
                expected.append(unit)
                keyframes.append(key)
            }

            var splitter = H264AccessUnitSplitter()
            var got: [H264AccessUnitSplitter.AccessUnit] = []
            var offset = 0
            while offset < stream.count {
                let end = min(stream.count, offset + 1 + dice.below(40))
                got += splitter.append(Data(stream[offset..<end]))
                // 喂到这里为止，哪几帧的「开头」已经在里面了：它们前面的那一帧都该出来了。
                let begun = decisive.filter { $0 < end }.count
                XCTAssertGreaterThanOrEqual(
                    got.count, max(0, begun - 1), "种子 \(seed)：喂到第 \(end) 个字节，第 \(begun) 帧开了头，前面的该都出来了")
                XCTAssertLessThanOrEqual(got.count, max(0, begun - 1), "种子 \(seed)：没开头的下一帧不该把这一帧顶出来")
                offset = end
            }
            got += splitter.finish()
            XCTAssertEqual(got.map(\.annexB), expected, "种子 \(seed)：帧和造的时候的不一样")
            XCTAssertEqual(got.map(\.isKeyframe), keyframes, "种子 \(seed)：关键帧标记")
        }
    }

    func testLeadingGarbageAndTrailingZerosAreIgnored() throws {
        let idr = Data([0x65, 0x88, 0x84, 0x21])
        var splitter = H264AccessUnitSplitter()
        var units = splitter.append(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00]))
        units += splitter.append(Data([0, 0, 1]) + idr + Data([0, 0, 0]))
        units += splitter.finish()
        XCTAssertEqual(units.map(\.annexB), [Data([0, 0, 0, 1]) + idr])
    }

    func testParameterSetsOnlyStreamYieldsNoFrame() {
        var splitter = H264AccessUnitSplitter()
        var units = splitter.append(Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCB]))
        units += splitter.finish()
        XCTAssertTrue(units.isEmpty, "没有切片就没有帧")
    }

    func testRandomBytesNeverCrash() {
        // 只验「不崩」：种子固定，真崩了每一遍都崩在同一份输入上。
        var generator = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        for _ in 0..<200 {
            let length = Int.random(in: 0...600, using: &generator)
            // 偏向 0/1，让随机数据里真的出现起始码。
            let bytes = (0..<length).map { _ in UInt8.random(in: 0...3, using: &generator) }
            var splitter = H264AccessUnitSplitter()
            _ = splitter.append(Data(bytes))
            _ = splitter.finish()
        }
    }
}

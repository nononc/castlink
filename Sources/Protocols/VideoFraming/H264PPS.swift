import Foundation

/// H.264 §7.3.2.2。量化参数和 IDR 引用共用必需字段的读法。两个编号都能读出来，
/// 不代表后面的参考帧数、量化起点和三个标志都还在。不解析画面，也不解释可选的扩展矩阵。
struct H264PPS: Sendable {
    let id: Int
    let sequence: Int
    let cabac: Bool
    let bottomFieldPocPresent: Bool
    let grouped: Bool
    let defaultRefs0: Int
    let defaultRefs1: Int
    let weightedPrediction: Bool
    let weightedBipredIDC: Int
    let initQP: Int
    let redundantCountPresent: Bool

    private struct Unreadable: Error {}

    init(_ nal: Data) throws {
        guard let header = nal.first, header & 0x9F == 8 else { throw Unreadable() }
        var reader = RBSPBitReader(nalPayload: nal.dropFirst())
        id = try reader.ue()
        sequence = try reader.ue()
        guard id <= 255, sequence <= 31 else { throw Unreadable() }
        cabac = try reader.flag()
        bottomFieldPocPresent = try reader.flag()
        let groupsMinusOne = try reader.ue()
        guard groupsMinusOne <= 7 else { throw Unreadable() }
        grouped = groupsMinusOne > 0
        if grouped { try Self.skipGroups(groupsMinusOne, in: &reader) }
        defaultRefs0 = try reader.ue() + 1
        defaultRefs1 = try reader.ue() + 1
        guard defaultRefs0 <= 32, defaultRefs1 <= 32 else { throw Unreadable() }
        weightedPrediction = try reader.flag()
        weightedBipredIDC = try reader.bits(2)
        initQP = 26 + (try reader.se())
        let qs = 26 + (try reader.se())
        let chromaOffset = try reader.se()
        guard weightedBipredIDC <= 2, (-36...51).contains(initQP), (0...51).contains(qs),
            (-12...12).contains(chromaOffset)
        else { throw Unreadable() }
        _ = try reader.bit()  // deblocking_filter_control_present_flag
        _ = try reader.bit()  // constrained_intra_pred_flag
        redundantCountPresent = try reader.flag()
        // 必需字段之后至少还有 rbsp_stop_one_bit（最后一个 1），不能把它本身当作最后一项读走。
        guard let last = reader.rbsp.lastIndex(where: { $0 != 0 }) else { throw Unreadable() }
        let stop = last * 8 + 7 - reader.rbsp[last].trailingZeroBitCount
        guard reader.position <= stop else { throw Unreadable() }
        // 必需字段和结束位之间还有东西，就是 High 档的扩展：8×8 变换开关、缩放矩阵开关、第二个色度偏移。
        // 扩展得读得完、读完正好是结束位——后面碰巧还剩一个 1，不等于扩展是全的。带缩放矩阵的要知道色度
        // 格式才数得清有几张表，这里不解释，只照上面那一条要求后面有结束位。
        guard reader.position < stop else { return }
        _ = try reader.bit()  // transform_8x8_mode_flag
        let hasScalingMatrices = try reader.flag()
        guard !hasScalingMatrices else { return }
        let secondChromaOffset = try reader.se()
        guard (-12...12).contains(secondChromaOffset), reader.position == stop else { throw Unreadable() }
    }

    private static func skipGroups(_ groupsMinusOne: Int, in reader: inout RBSPBitReader) throws {
        switch try reader.ue() {
        case 0:
            for _ in 0...groupsMinusOne { _ = try reader.ue() }
        case 1: break
        case 2:
            for _ in 0..<groupsMinusOne {
                _ = try reader.ue()
                _ = try reader.ue()
            }
        case 3...5:
            _ = try reader.bit()
            _ = try reader.ue()
        case 6:
            let units = try reader.ue() + 1
            let width = Int.bitWidth - groupsMinusOne.leadingZeroBitCount
            try reader.skip(units * width)
        default: throw Unreadable()
        }
    }
}

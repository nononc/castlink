import Foundation

/// H.264 片头里最前面的那一项：这一片是哪一种（ITU-T H.264 §7.3.3、表 7-6）。
///
/// 只读片头的头两个字段（`first_mb_in_slice`、`slice_type`），不碰后面的画面数据。用处是回答
/// 「这条码流里有没有 B 片」：有的话解码顺序和显示顺序不一样，解码器必须攒几帧再出画。
public enum H264SliceKind: Equatable, Sendable {
    /// P 片（含切换用的 SP）：只参考前面的画面。
    case predicted
    /// B 片：可以参考后面的画面。
    case bidirectional
    /// I 片（含切换用的 SI）：不参考别的画面。
    case intra

    /// 一个画面单元（类型 1–5，含 1 字节单元头，不含起始码）是哪一种片。不是画面单元、或者短到读不出，
    /// 返回 nil。
    public static func of(_ nal: Data) -> H264SliceKind? {
        guard let header = nal.first, (1...5).contains(header & 0x1F) else { return nil }
        // 两个字段加起来用不了几个字节；只取开头一小截去掉防竞争字节，不动整片。
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(16))
        guard (try? reader.ue()) != nil, let type = try? reader.ue(), type <= 9 else { return nil }
        switch type % 5 {
        case 0, 3: return .predicted
        case 1: return .bidirectional
        default: return .intra
        }
    }
}

/// H.264 §7.3.2.1、§7.3.2.2、§7.3.3。只读带编号的头几个字段，不复制或解码整片。
/// 同一幅 IDR 的每一片都应引用同一份 PPS，再由 PPS 找到实际使用的 SPS。
package enum H264IDRReferences {
    package static func requiredSequenceID(for units: some Sequence<Data>, pictures: [Data]) -> Int? {
        var required: Int?
        for nal in units where nal.first.map({ $0 & 0x1f == 5 }) == true {
            var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(16))
            guard (try? reader.ue()) != nil, let type = try? reader.ue(), type <= 9,
                type % 5 == 2 || type % 5 == 4,
                let picture = try? reader.ue(), picture <= 255,
                required == nil || required == picture
            else { return nil }
            required = picture
        }
        guard let required else { return nil }
        // 同号参数集以最后交给解码器的为准。遇到读不出的引用，不能回头借一份更早的。
        for pps in pictures.reversed() {
            var reader = RBSPBitReader(nalPayload: pps.dropFirst().prefix(8))
            guard let picture = try? reader.ue(), picture == required else { continue }
            guard let sequence = try? reader.ue(), sequence <= 31 else { return nil }
            return sequence
        }
        return nil
    }

    package static func sequenceID(of sps: Data) -> Int? {
        var bits = RBSPBitReader(nalPayload: sps.dropFirst().prefix(12))
        guard (try? bits.bits(24)) != nil, let id = try? bits.ue(), id <= 31 else { return nil }
        return id
    }
}

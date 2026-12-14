import CastLinkCore
import Foundation

/// H.264 Annex-B 基本流（`.h264` 文件 / 编码器管道）→ 访问单元（一帧）切分，可增量喂入。
///
/// 访问单元边界按 §7.4.1.2.3/7.4.1.2.4 的常用判据：当前单元已含切片后，遇到 AUD/SPS/PPS/SEI
/// 或 `first_mb_in_slice == 0` 的新切片即开新单元（不处理 ASO/FMO 这类乱序切片，实时编码器不用）。
///
/// 基本流没有长度前缀，一帧要等到**下一帧的第一个 NAL 开了头**才能确认结束，所以从管道上一帧一帧读
/// （`castlink-preview serve --h264 -`、编码器的输出）有一帧的固有滞后；文件结束时调 `finish()` 取出最后一帧。
/// 「开了头」只要看得到它的 NAL 头——是切片的话再多一个字节（`first_mb_in_slice` 在那里）——不等它整个读完：
/// 早先等的是它后面的起始码，没有分隔符的单片码流因此滞后两帧（第 N+2 帧的起始码到了第 N 帧才出来）。
///
/// 喂的那一头要一帧一出就用上的，在每帧后面垫一个访问单元分隔符（`00 00 00 01 09 F0`）：它只能在一帧开头，
/// 头一到前一帧就出来，不滞后。
///
/// 这个滞后只是这种「没有帧界的字节流」的事。手机来的画面本来就一帧一帧带着界（不经过这里），没有这一帧。
public struct H264AccessUnitSplitter: Sendable {
    public struct AccessUnit: Equatable, Sendable {
        /// 本帧的 Annex-B 字节（统一 4 字节起始码）。
        public let annexB: Data
        /// 含 IDR 切片。
        public let isKeyframe: Bool
        /// 含 B 切片：说明码流有帧重排，解码序 ≠ 显示序（低延迟投屏不该出现）。
        public let hasBSlice: Bool
    }

    private var buffer: [UInt8] = []
    private var scanFrom = 0
    /// 当前 NAL 内容在 `buffer` 里的起点；nil 表示还没见到第一个起始码。
    private var nalStart: Int?
    /// 当前 NAL 开没开新的一帧已经照它的头看过了（见 `lookAtTheHead`）。
    private var headSeen = false
    private var current: [Data] = []
    private var currentHasVCL = false
    private var currentIsKey = false
    private var currentHasB = false

    public init() {}

    /// 喂入一段字节，返回已能确认结束的访问单元。
    public mutating func append(_ bytes: Data) -> [AccessUnit] {
        buffer.append(contentsOf: bytes)
        var out: [AccessUnit] = []
        // 上一块正好断在起始码后面、NAL 头还没到齐的：这一块来了先看。
        lookAtTheHead(into: &out)
        var i = scanFrom
        let count = buffer.count
        while i + 3 <= count {
            // 起始码 `00 00 01` 的第三字节是 1、前两字节是 0：第三字节非 0 时，
            // 起始码不可能从 i、i+1、i+2 任何一处开始，可一次跳 3 字节。
            let third = buffer[i + 2]
            if third == 0 {
                i += 1
            } else if third == 1, buffer[i] == 0, buffer[i + 1] == 0 {
                if let start = nalStart { accept(start: start, end: i, into: &out) }
                nalStart = i + 3
                headSeen = false
                lookAtTheHead(into: &out)
                i += 3
            } else {
                i += 3
            }
        }
        scanFrom = min(i, count)
        if let start = nalStart, start > 0 {
            buffer.removeFirst(start)
            scanFrom = max(0, scanFrom - start)
            nalStart = 0
        } else if nalStart == nil, count > 3 {
            // 还没见到起始码：只留可能跨边界的末 2 字节，避免垃圾前缀无限堆积。
            buffer.removeFirst(count - 2)
            scanFrom = 0
        }
        return out
    }

    /// 流结束：把最后一个 NAL 与未闭合的访问单元取出。
    public mutating func finish() -> [AccessUnit] {
        var out: [AccessUnit] = []
        if let start = nalStart { accept(start: start, end: buffer.count, into: &out) }
        if currentHasVCL { out.append(takeCurrent()) }
        buffer = []
        scanFrom = 0
        nalStart = nil
        headSeen = false
        current = []
        return out
    }

    /// 当前 NAL 的头到齐了就看它开没开新的一帧，开了就把前面攒着的那一帧交出去——不等这个 NAL 读完。
    /// 不是切片的只看类型（1 个字节）；切片还要看头后面那个字节的最高位（`first_mb_in_slice == 0`）。
    /// 没到齐就先不看，下一块来了再看；一直没到齐的（码流断在这里），`accept` 里照整个 NAL 再判一次。
    private mutating func lookAtTheHead(into out: inout [AccessUnit]) {
        guard !headSeen, let start = nalStart, start < buffer.count else { return }
        let type = buffer[start] & 0x1F
        if (1...5).contains(type) {
            guard start + 1 < buffer.count else { return }
            headSeen = true
            if currentHasVCL, buffer[start + 1] & 0x80 != 0 { out.append(takeCurrent()) }
        } else {
            headSeen = true
            if currentHasVCL, Self.opensAUnit(type) { out.append(takeCurrent()) }
        }
    }

    /// 只能出现在一帧开头的非切片 NAL：补充信息、参数集、分隔符，和 14–18 那几种。
    private static func opensAUnit(_ type: UInt8) -> Bool {
        type == 6 || type == 7 || type == 8 || type == 9 || (14...18).contains(type)
    }

    private mutating func accept(start: Int, end: Int, into out: inout [AccessUnit]) {
        var stop = end
        while stop > start, buffer[stop - 1] == 0 { stop -= 1 }  // 起始码前的补零不属于 NAL
        guard stop > start else { return }
        let nal = Data(buffer[start..<stop])
        let type = nal[nal.startIndex] & 0x1F
        let isVCL = (1...5).contains(type)

        // 开没开新的一帧多半在它的头到齐时就判过、前一帧已经交出去了（`lookAtTheHead`）：那样这里
        // `currentHasVCL` 已经是 false，不会再交一遍。头一直没到齐的在这里判。
        let startsNewUnit: Bool
        if isVCL {
            // first_mb_in_slice 是切片头第一个 ue(v)：值 0 编码为单个比特 1。
            let firstMBIsZero = nal.count >= 2 && nal[nal.startIndex + 1] & 0x80 != 0
            startsNewUnit = currentHasVCL && firstMBIsZero
        } else {
            startsNewUnit = currentHasVCL && Self.opensAUnit(type)
        }
        if startsNewUnit { out.append(takeCurrent()) }

        current.append(nal)
        if isVCL {
            currentHasVCL = true
            if type == 5 { currentIsKey = true }
            if Self.isBSlice(nal) { currentHasB = true }
        }
    }

    private mutating func takeCurrent() -> AccessUnit {
        let unit = AccessUnit(
            annexB: NALInspector.annexB(current), isKeyframe: currentIsKey, hasBSlice: currentHasB)
        current = []
        currentHasVCL = false
        currentIsKey = false
        currentHasB = false
        return unit
    }

    /// 切片头：`first_mb_in_slice` ue(v)、`slice_type` ue(v)；`slice_type % 5 == 1` 为 B。
    private static func isBSlice(_ nal: Data) -> Bool {
        var reader = RBSPBitReader(nalPayload: nal.dropFirst().prefix(12))
        guard (try? reader.ue()) != nil, let sliceType = try? reader.ue() else { return false }
        return sliceType % 5 == 1
    }
}

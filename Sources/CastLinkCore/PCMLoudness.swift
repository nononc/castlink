import CastLinkPorts
import Foundation

/// 一包 PCM 声音（16 位小端有符号整数，见 `AudioFrame.Encoding.pcm`）有多响，只分三档。
///
/// 手机什么都不放的时候，系统照样交来声音包，里面逐字节全是零，或者带一点底噪。要分「有没有声音」的地方
/// 都凭它：亿连宿数全零的包、「没声音时不发」；编排器认「音乐停了一阵又响」（`AudioRestartWatch`）。
public enum PCMLoudness: Sendable, Equatable {
    /// 逐字节全是零。
    case zero
    /// 不全是零，可是最响的样本也不超过 `faintPeak`：带一点底噪的静音。
    case faint
    case audible

    /// 16 位的样本里，最响的不超过这么多个最小刻度的包算「几乎是零」（满刻度 32767 的万分之二点几）。
    public static let faintPeak: Int32 = 8

    /// 一包里最响的样本到了这么大，才算「够得上人声」：满刻度的 1/32，约 −30 dB。`audible` 的门槛（超过
    /// `faintPeak`）只比数字静音高一点——没接麦克风的输入口上的底噪、车里的环境声都过得去，凭它分不出有没有
    /// 人在说话；对着麦克风正常说话，最响的样本在几千以上。
    public static let speechPeak: Int32 = 1024

    /// 这一包里最响的样本有多大（绝对值，0…32768）。只是一个数，不留声音内容。样本是 16 位小端；末尾落单的
    /// 一个字节按它自己的大小算（和 `of` 一样）。
    public static func peak(of payload: Data) -> Int32 {
        payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
            var peak: Int32 = 0
            var index = 0
            while index + 1 < raw.count {
                let sample = Int16(bitPattern: UInt16(raw[index]) | UInt16(raw[index + 1]) << 8)
                peak = max(peak, abs(Int32(sample)))
                index += 2
            }
            if index < raw.count { peak = max(peak, Int32(raw[index])) }
            return peak
        }
    }

    /// 看一包声音有多响：从头扫，碰到一个够响的样本就不再往下看——有声音的包几个样本就有结论，全程扫完的
    /// 只有静着的包。样本是 16 位小端；末尾落单的一个字节按它自己的大小算。
    public static func of(_ payload: Data) -> PCMLoudness {
        payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> PCMLoudness in
            var anything = false
            var index = 0
            while index + 1 < raw.count {
                let sample = Int16(bitPattern: UInt16(raw[index]) | UInt16(raw[index + 1]) << 8)
                if sample != 0 {
                    if abs(Int32(sample)) > faintPeak { return .audible }
                    anything = true
                }
                index += 2
            }
            if index < raw.count, raw[index] != 0 {
                if Int32(raw[index]) > faintPeak { return .audible }
                anything = true
            }
            return anything ? .faint : .zero
        }
    }
}

/// 实时读数只看最近一秒达到过的最高一档。保存三个时刻，不保存样本，也不用定时器。
package struct PCMActivity: Sendable {
    package static let window = TimeSpan.seconds(1)
    private var last: Instant?
    private var nonzero: Instant?
    private var signal: Instant?

    package init() {}

    package mutating func record(_ level: PCMLoudness, at now: Instant) {
        last = now
        if level != .zero { nonzero = now }
        if level == .audible { signal = now }
    }

    package func peak(at now: Instant) -> PCMLoudness? {
        guard let last, now < last.adding(Self.window) else { return nil }
        if let signal, now < signal.adding(Self.window) { return .audible }
        if let nonzero, now < nonzero.adding(Self.window) { return .faint }
        return .zero
    }
}

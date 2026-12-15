import CastLinkCore
import EasyConnProtocol
import Foundation

/// 两句播报挨得很近，车机上一句的裸 PCM 可能还在播放器队列里。此时只换手机这边的样本，
/// 不换车机正在使用的音轨。只用于已声明的 TTS；同格式、音乐都不经过这里。
struct PromptPCM {
    private var origin: AudioFrame.Origin?
    private var inputRate = 0
    private var inputChannels = 0
    // 一个输入采样跨 outputRate 个刻度，一个输出采样跨 inputRate 个。余数跨包保留，
    // 例如 48 kHz → 44.1 kHz 不能每包各自截成整数个采样。
    private var ticks = 0
    private var sums = (left: 0, right: 0)
    private var previous: (left: Int, right: Int)?

    /// 目标格式在这条音轨的生命周期中固定。nil 是无效输入，空包表示还没攒够一个输出采样。
    mutating func convert(_ frame: AudioFrame, to rate: Int, channels: Int) -> AudioFrame? {
        guard (8000...48000).contains(frame.sampleRate), (8000...48000).contains(rate),
            (1...2).contains(frame.channels), (1...2).contains(channels),
            frame.payload.count <= EasyConnFraming.maxPayload,
            frame.payload.count.isMultiple(of: 2 * frame.channels)
        else { return nil }
        if origin !== frame.origin || inputRate != frame.sampleRate || inputChannels != frame.channels {
            self = PromptPCM()
            origin = frame.origin
            inputRate = frame.sampleRate
            inputChannels = frame.channels
        }
        let count = frame.payload.count / (2 * inputChannels)
        let outputBytes = (ticks + count * rate) / inputRate * channels * 2
        guard outputBytes <= EasyConnFraming.maxPayload else { return nil }
        var output = Data(count: outputBytes)
        output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            var offset = 0
            func emit(_ left: Int, _ right: Int) {
                out.storeBytes(of: Int16(left).littleEndian, toByteOffset: offset, as: Int16.self)
                offset += 2
                if channels == 2 {
                    out.storeBytes(of: Int16(right).littleEndian, toByteOffset: offset, as: Int16.self)
                    offset += 2
                }
            }
            frame.payload.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                func sample(_ offset: Int) -> Int {
                    Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                }
                for i in 0..<count {
                    let start = i * 2 * inputChannels
                    let a = sample(start)
                    let b = inputChannels == 1 ? a : sample(start + 2)
                    let left = channels == 1 ? (a + b) / 2 : a
                    if rate >= inputRate {
                        // 升采样：与前一个样本线性插值，开头用首样本延拓，不等待下一块。
                        let last = previous ?? (left, b)
                        ticks += rate
                        while ticks >= inputRate {
                            ticks -= inputRate
                            emit(
                                (last.left * ticks + left * (rate - ticks)) / rate,
                                (last.right * ticks + b * (rate - ticks)) / rate)
                        }
                        previous = (left, b)
                    } else {
                        // 降采样：按落在输出采样区间里的时间加权平均，不直接丢掉间隔内的样本。
                        let part = min(rate, inputRate - ticks)
                        sums.left += left * part
                        sums.right += b * part
                        ticks += part
                        if ticks == inputRate {
                            emit(sums.left / inputRate, sums.right / inputRate)
                            ticks = rate - part
                            sums = (left * ticks, b * ticks)
                        }
                    }
                }
            }
        }
        var outputFrame = AudioFrame(
            encoding: .pcm, payload: output, ptsNanos: frame.ptsNanos, sampleRate: rate, channels: channels,
            lane: frame.lane)
        outputFrame.origin = frame.origin
        return outputFrame
    }
}

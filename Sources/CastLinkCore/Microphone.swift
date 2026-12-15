import CastLinkPorts
import Foundation

/// 内容源要接收端那头的麦克风声音时说的话：要什么样的。
///
/// 声音的方向和画面反着：从接收端（车机的麦克风）到内容源（手机里的语音助手、电话）。格式只有一种：
/// 单声道、16 位、小端 PCM；可以挑的只有采样率。编码、打包、加密都是内容源自己的事。
public struct MicrophoneRequest: Sendable, Equatable {
    /// 采样率（赫兹）。
    public var sampleRate: Int

    /// 同一要求持续期间，用户再次明确发起、源也确认是新的一次。只用本地序号去重，不传手机的流号。
    package var renewal: (id: Int, invokedAt: Instant)?
    /// 这段连续要求结束时置位，防止排着的要求在撤回之后才开录。不是要求本身的一部分。
    package var withdrawn: OneShotSignal?
    /// 重连只会重播当前值，可能看不见中途的一次「不要」。用同一对象标识从要到不要的一段；
    /// 单纯换采样率会撤回旧格式的块，但不是一段新的要求。
    package final class Demand: Sendable {
        package init() {}
    }
    package var demand: Demand?

    public init(sampleRate: Int) {
        self.sampleRate = sampleRate
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sampleRate == rhs.sampleRate && lhs.renewal?.id == rhs.renewal?.id
    }
}

/// 交给内容源的一块麦克风声音：单声道、16 位、小端 PCM，整 `chunkMilliseconds` 毫秒。
public struct MicrophoneAudio: Sendable, Equatable {
    /// 每一块多长（毫秒）。车载界面那一头按 20 毫秒一包发给手机，所以交过去的每一块都是整 20 毫秒。
    public static let chunkMilliseconds = 20

    public var sampleRate: Int
    public var pcm: Data
    /// 只回报本次交付的结果。不是音频内容，不参与值比较。
    package var receipt: MicrophoneReceipt?

    public init(sampleRate: Int, pcm: Data) {
        self.sampleRate = sampleRate
        self.pcm = pcm
    }

    /// 这个采样率下整一块有多少字节（单声道、16 位）。
    public static func chunkBytes(sampleRate: Int) -> Int {
        max(0, sampleRate) * chunkMilliseconds / 1000 * 2
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sampleRate == rhs.sampleRate && lhs.pcm == rhs.pcm
    }
}

/// 同一次录音的块共用。异步出口不能把上一次迟到的结果记到下一次录音上。
package struct MicrophoneReceipt: Sendable {
    package let withdrawn: OneShotSignal?
    package let report: @Sendable (MicrophoneDelivery) -> Void
}

extension ProjectionSource {
    public func microphoneRequests() -> AsyncStream<MicrophoneRequest?> {
        AsyncStream { continuation in
            continuation.yield(nil)
            continuation.finish()
        }
    }

    public func deliverMicrophoneAudio(_ audio: MicrophoneAudio) {}
}

extension SinkSession {
    public func startMicrophone(sampleRate: Int) async -> AsyncStream<Data>? { nil }
    public func stopMicrophone() async {}
}

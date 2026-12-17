#if canImport(SwiftUI)
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 下行几路共用一句状态。车麦是独立的上行，只有异常时才在图标旁边加字。
struct HomeAudioRow: View {
    let readout: HomeReadout.Display
    let title: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCompactHeight) private var wide
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var iconSide: CGFloat = 18
    private var colors: CastPalette { CastPalette(scheme: scheme) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                row(compact: false)
                row(compact: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                heading.fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    summary()
                    summary(stacked: true)
                }
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: wide ? 46 : 61, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(readout.spokenAudio)
    }

    private var heading: some View {
        Label(title, systemImage: "speaker.wave.2").castFont(16, weight: .medium)
    }

    /// 窄屏先省下标题前的扬声器，把空间留给真正有信息的通道和提示。
    private func row(compact: Bool) -> some View {
        HStack(spacing: 0) {
            if compact {
                Text(title).castFont(14, weight: .medium).fixedSize()
            } else {
                heading.fixedSize()
            }
            Spacer(minLength: compact ? 5 : 10)
            summary(compact: compact)
        }
    }

    private func summary(compact: Bool = false, stacked: Bool = false) -> some View {
        let side = min(24, iconSide * (compact ? 0.82 : 1))
        let layout =
            stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: compact ? 6 : 10))
        return layout {
            HStack(spacing: compact ? 4 : 7) {
                if !readout.audioChannels.isEmpty {
                    HStack(spacing: compact ? 2 : 4) {
                        ForEach(readout.audioChannels, id: \.lane) { channel in
                            symbol(channel.lane, side: side)
                                .frame(width: side, height: side)
                                .foregroundStyle(channel.hasSignal ? colors.dot : colors.info)
                        }
                    }
                }
                Text(readout.audio)
            }
            if let mic = readout.microphone {
                microphone(mic)
            }
        }
        .castFont(compact ? 13 : 14.5, weight: .medium)
        .foregroundStyle(colors.info)
        .fixedSize(horizontal: !stacked, vertical: true)
    }

    @ViewBuilder private func symbol(_ lane: AudioFrame.Lane, side: CGFloat) -> some View {
        switch lane {
        case .main, .mainHigh:
            Text(verbatim: lane == .main ? "♪" : "♫")
                .font(.system(size: side * 1.16, weight: .bold))
                .fixedSize()
        case .alternate:
            Image(systemName: "bubble.left")
                .resizable().scaledToFit()
                .overlay {
                    Image(systemName: "waveform")
                        .resizable().scaledToFit()
                        .frame(width: side * 0.58, height: side * 0.45)
                        .offset(y: -side * 0.07)
                }
        }
    }

    @ViewBuilder private func microphone(_ mic: HomeReadout.Microphone) -> some View {
        switch mic {
        case .waiting:
            Image(systemName: "mic")
        case .receiving(let hasSignal):
            Image(systemName: "mic.fill").foregroundStyle(hasSignal ? colors.dot : colors.info)
        case .unavailable(let text), .warning(let text):
            HStack(spacing: 3) {
                Image(systemName: "mic.slash")
                    .foregroundStyle(mic == .warning(text) ? Color.orange : colors.info)
                Text(text)
            }
        }
    }
}
#endif

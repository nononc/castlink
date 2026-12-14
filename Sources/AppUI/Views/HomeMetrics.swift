#if canImport(SwiftUI)
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 从投屏页打开时也锁定点按时的那台车；完整读数和原来的诊断入口共用同一页。
@MainActor
struct HomeDiagnosticsLink: View {
    @ObservedObject var model: CastViewModel
    let peer: DiscoveredPeer
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let destination = CastRoute.connectionDiagnostics(
            TappedReceiver(peer), number: model.snapshot.session?.castNumber)
        NavigationLink(value: destination) {
            HStack(spacing: 4) {
                Text(model.copy.connectionDiagnostics).castFont(14, weight: .medium)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
            }
            .multilineTextAlignment(.trailing)
            .foregroundStyle(CastPalette(scheme: scheme).highlight)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 三列只在数和单位都放得下时并排；窄屏、大号字和长累计数按行显示。
struct HomeMetrics: View {
    let readout: HomeReadout.Display
    let copy: CastCopy
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCompactHeight) private var wide
    @Environment(\.dynamicTypeSize) private var typeSize
    private var colors: CastPalette { CastPalette(scheme: scheme) }

    var body: some View {
        VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                rows
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        ForEach(readout.metrics.indices, id: \.self) { index in
                            if index > 0 { colors.hairline.frame(width: 1, height: 44) }
                            let metric = readout.metrics[index]
                            VStack(spacing: 5) {
                                value(metric)
                                Text(metric.label).castFont(14).foregroundStyle(colors.info)
                            }
                            .fixedSize()
                            .frame(maxWidth: .infinity)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(spoken(metric))
                        }
                    }
                    .frame(minHeight: wide ? 72 : 89)
                    rows
                }
            }
            colors.hairline.frame(height: 1)
            sound
            if let viewers = readout.viewers {
                colors.hairline.frame(height: 1)
                Text(viewers).castFont(15).foregroundStyle(colors.info).frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 19)
        .foregroundStyle(colors.ink)
    }

    private var rows: some View {
        VStack(spacing: 12) {
            ForEach(readout.metrics, id: \.label) { metric in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        Text(metric.label).castFont(15).fixedSize()
                        Spacer()
                        value(metric).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(metric.label).castFont(15)
                        value(metric)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken(metric))
            }
        }
        .padding(.vertical, 14)
    }

    private func value(_ metric: HomeReadout.Metric) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(metric.value)
                .castFont(wide ? 20 : 26, weight: .bold)
                .monospacedDigit()
                .foregroundStyle(metric.warning ? Color.orange : colors.ink)
            if !metric.unit.isEmpty {
                Text(metric.unit).castFont(13, weight: .medium).foregroundStyle(colors.info)
            }
        }
    }

    private func spoken(_ metric: HomeReadout.Metric) -> String {
        let text = [metric.value, metric.unit].filter { !$0.isEmpty }.joined(separator: " ")
        return metric.label + copy.spokenPause + copy.spoken(text)
    }

    private var sound: some View {
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Label(copy.carAudio, systemImage: "speaker.wave.2")
                .castFont(16, weight: .medium)
                .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack(spacing: 9) {
                if readout.flowing && !typeSize.isAccessibilitySize && !wide {
                    HStack(spacing: 2) {
                        ForEach([8, 15, 20, 11, 16, 6], id: \.self) { height in
                            Capsule().fill(colors.dot).frame(width: 2.5, height: CGFloat(height))
                        }
                    }
                    .accessibilityHidden(true)
                }
                Text(readout.audio)
                    .castFont(14.5, weight: .medium)
                    .foregroundStyle(colors.info)
                    .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: wide ? 46 : 61, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(copy.carAudio + copy.spokenPause + copy.spoken(readout.audio))
    }
}
#endif

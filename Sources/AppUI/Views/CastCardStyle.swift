#if canImport(SwiftUI)
import SwiftUI

/// v4 设计稿按 390 × 844 点绘制。宽度跟随可用空间，固定值用于内边距和最小触区。
enum CastLayout {
    static let gutter: CGFloat = 16
    static let radius: CGFloat = 21
    static let rowHeight: CGFloat = 75
    static let compactRowHeight: CGFloat = 62
    static let identityHeight: CGFloat = 58
    static let controlHeight: CGFloat = 55
}

struct CastPalette {
    let scheme: ColorScheme

    var backdrop: Color { color(0xf3f5f9, 0x0b111c) }
    var card: Color { color(0xffffff, 0x182130) }
    var ink: Color { color(0x131b2a, 0xf1f5fa) }
    var info: Color { color(0x59687e, 0xb0bcd0) }
    var faint: Color { color(0x6c7c92, 0x94a2b9) }
    var pageDot: Color { color(0x9fadc0, 0x9fadc0) }
    var muted: Color { color(0xeef2f7, 0x253246) }
    var soft: Color { color(0xeaf2ff, 0x1a3558) }
    var haloOuter: Color { color(0xf8fbff, 0x131e2e) }
    var haloMiddle: Color { color(0xeaf2ff, 0x192b42) }
    var haloInner: Color { color(0xdbeaff, 0x1e385c) }
    var recoveryCover: Color { color(0x0b1e38, 0x071627) }
    var hairline: Color { color(0xe5eaf1, 0x2c384a) }
    var action: Color { color(0x1066ed, 0x186cec) }
    var highlight: Color { color(0x1062e6, 0x83b6ff) }
    var dot: Color { color(0x0bad70, 0x3fda9c) }
    var stop: Color { color(0xcc313c, 0xff8991) }
    var danger: Color { color(0xffeaed, 0x391f2c) }

    private func color(_ day: Int, _ night: Int) -> Color {
        Self.rgb(scheme == .dark ? night : day)
    }

    static func rgb(_ rgb: Int) -> Color {
        Color(
            .sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255)
    }
}

private struct CastFont: ViewModifier {
    @ScaledMetric var size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    func castFont(_ size: CGFloat, weight: Font.Weight = .regular) -> some View {
        modifier(CastFont(size: size, weight: weight))
    }

    func castSurface(_ colors: CastPalette, radius: CGFloat = CastLayout.radius) -> some View {
        frame(maxWidth: .infinity)
            .background(colors.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// 列表里的每个按钮独立响应。次操作也留足 44 点，换辅助字号后字能折行，点按范围跟着长。
struct CastButtonStyle: ButtonStyle {
    enum Kind { case primary, compact, secondary, cancel, stop }

    let kind: Kind
    var height: CGFloat?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let colors = CastPalette(scheme: scheme)
        let compact = kind == .compact || kind == .cancel
        let foreground: Color =
            switch kind {
            case .primary: .white
            case .stop: colors.stop
            case .compact: colors.highlight
            case .cancel, .secondary: colors.ink
            }
        let background: Color =
            switch kind {
            case .primary: colors.action
            case .stop: colors.danger
            case .compact: colors.soft
            case .secondary, .cancel: colors.muted
            }
        let minimum: CGFloat = kind == .cancel ? 73 : kind == .compact ? 86 : 44
        let defaultHeight: CGFloat = compact ? 44 : kind == .stop ? 56 : 54
        return configuration.label
            .castFont(compact || kind == .secondary ? 16 : 17, weight: .semibold)
            .foregroundStyle(foreground)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, compact ? 13 : 10)
            .padding(.vertical, 8)
            .frame(
                minWidth: minimum, maxWidth: compact ? nil : .infinity,
                minHeight: height ?? defaultHeight
            )
            .background(background, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
    }
}

/// 静态图示。正在搜索的波纹仍在标题，不能再用一圈动画暗示又有一项任务。
struct CastHalo: View {
    let symbol: String
    var side: CGFloat = 156
    var solid = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = CastPalette(scheme: scheme)
        ZStack {
            Circle().fill(colors.haloOuter)
            Circle().fill(colors.haloMiddle).padding(side * 0.12)
            Circle().fill(colors.haloInner).padding(side * 0.235)
            if solid { Circle().fill(colors.action).padding(side * 0.295) }
            Image(systemName: symbol)
                .font(.system(size: side * 0.23, weight: .medium))
                .foregroundStyle(solid ? .white : colors.highlight)
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}
#endif

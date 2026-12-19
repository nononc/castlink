#if canImport(SwiftUI)
import SwiftUI
import WallpaperEditing

/// 独立包自带配色；与宿主使用相同的明暗值，不反向依赖宿主的 SwiftUI 模块。
struct StudioPalette {
    let scheme: ColorScheme

    var background: Color { color(0xF3F3F8, 0x0C0C10) }
    var card: Color { color(0xFFFFFF, 0x232429) }
    var ink: Color { color(0x111215, 0xF4F5F9) }
    var secondary: Color { color(0x565961, 0xC3C4CE) }
    var muted: Color { color(0xE4E5EB, 0x34353C) }
    var accent: Color { color(0x0065D0, 0x76B7FF) }
    var action: Color { color(0x0069DF, 0x0969DA) }
    var lightBlue: Color { color(0xEAF2FF, 0x1A3558) }

    private func color(_ light: Int, _ dark: Int) -> Color {
        let hex = scheme == .dark ? dark : light
        return Color(
            .sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
            blue: Double(hex & 255) / 255)
    }
}

extension WallpaperLook {
    var symbol: String { self == .day ? "sun.max.fill" : "moon.stars.fill" }
    var tint: Color { self == .day ? .orange : .indigo }
}

struct StudioButtonStyle: ButtonStyle {
    var primary = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let colors = StudioPalette(scheme: scheme)
        return configuration.label
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56)
            .foregroundStyle(primary ? Color.white : colors.accent)
            .background(primary ? colors.action : colors.lightBlue, in: RoundedRectangle(cornerRadius: 28))
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
    }
}

struct LookPicker: View {
    @Binding var look: WallpaperLook
    let copy: StudioCopy
    let colors: StudioPalette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
        layout {
            ForEach(WallpaperLook.allCases, id: \.self) { option in
                let selected = look == option
                Button {
                    look = option
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: option.symbol)
                            .foregroundStyle(selected ? option.tint : colors.secondary)
                        Text(copy.look(option))
                            .fontWeight(selected ? .semibold : .medium)
                    }
                    .font(.body)
                    .foregroundStyle(selected ? colors.ink : colors.secondary)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 22)
                                .fill(colors.card)
                                .shadow(color: .black.opacity(0.07), radius: 3, y: 1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("studio.\(option.rawValue)")
            }
        }
        .padding(3)
        .background(colors.muted, in: RoundedRectangle(cornerRadius: 25))
    }
}

struct StudioSlider: View {
    let name: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let startIcon: String
    let endIcon: String
    let colors: StudioPalette

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(name).font(.body.weight(.medium))
                Spacer()
                Text(valueText).monospacedDigit().font(.body.weight(.semibold)).foregroundStyle(
                    colors.accent)
            }
            HStack(spacing: 12) {
                Image(systemName: startIcon).accessibilityHidden(true)
                Slider(value: $value, in: range)
                    .accessibilityLabel(name)
                    .accessibilityValue(valueText)
                    .frame(minHeight: 44)
                Image(systemName: endIcon).accessibilityHidden(true)
            }
            .font(.subheadline)
            .foregroundStyle(colors.secondary)
        }
    }
}

struct StudioNightSlider: View {
    let copy: StudioCopy
    @Binding var shade: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        StudioSlider(
            name: copy.brightness, valueText: NightBrightness.value(forShade: shade).formatted(.percent),
            value: Binding(
                get: { NightBrightness.value(forShade: shade) },
                set: { shade = NightBrightness.shade(for: $0) }),
            range: NightBrightness.range, startIcon: "moon.fill", endIcon: "sun.max.fill",
            colors: StudioPalette(scheme: scheme))
    }
}

struct WallpaperHelpButton: View {
    let copy: StudioCopy
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.circle")
                if typeSize < .xxLarge { Text(copy.help) }
            }
            .font(.body.weight(.medium))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(copy.wallpaperHelp)
        .accessibilityIdentifier("wallpaper.help")
    }
}

#if canImport(ImageIO)
/// Clip after compositing the wallpaper and the icon rail, before adding any controls.
struct VehicleScreen<Artwork: View>: View {
    let size: CanvasSize
    let showsGuide: Bool
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        let bezel = RoundedRectangle(cornerRadius: 20, style: .continuous)
        artwork()
            .aspectRatio(size.aspect, contentMode: .fit)
            .overlay { if showsGuide { ScreenGuide() } }
            .clipShape(bezel)
            .overlay { bezel.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5) }
    }
}
#endif

struct WallpaperPreviewButton: View {
    let preview: WallpaperPreview
    let copy: StudioCopy
    var caption = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = StudioPalette(scheme: scheme)
        let target = preview.active
        let source = Label(copy.target(target), systemImage: target.source == .recent ? "car" : "aspectratio")
            .foregroundStyle(colors.ink)
        let pixels = Text(target.size.label).font(.callout).foregroundStyle(colors.secondary)
        Button(action: action) {
            HStack(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        source.fixedSize()
                        Spacer(minLength: 0)
                        pixels.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        source
                        pixels
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 5) {
                    Text(target.size.ratioLabel).fontWeight(.semibold)
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, caption ? 11 : 0)
                .padding(.vertical, caption ? 6 : 0)
                .background(caption ? colors.lightBlue : Color.clear, in: Capsule())
                .layoutPriority(1)
            }
            .font(.body)
            .monospacedDigit()
            .foregroundStyle(colors.accent)
            .padding(.horizontal, caption ? 3 : 14)
            .padding(.vertical, caption ? 3 : 8)
            .frame(maxWidth: .infinity, minHeight: caption ? 46 : 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copy.aspect)
        .accessibilityValue("\(copy.target(target)), \(target.size.ratioLabel), \(target.size.label)")
        .accessibilityIdentifier("wallpaper.preview.ratio")
    }
}
#endif

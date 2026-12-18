#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import WallpaperEditing

/// The same crop control as the editor, with a binding only to the temporary exercise.
struct WallpaperPracticePage: View {
    @Binding var practice: WallpaperPractice
    let sample: CGImage
    let copy: StudioCopy
    let open: (WallpaperDestination) -> Void
    let exit: () -> Void
    @Environment(\.colorScheme) private var scheme
    private var colors: StudioPalette { StudioPalette(scheme: practice.step == .adjust ? .dark : scheme) }
    private var size: CanvasSize { practice.preview.active.size }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ProgressView(value: Double(practice.step.rawValue), total: 3) {
                        Text(copy.progress(practice.step)).font(.callout.weight(.medium))
                    }
                    .id("progress")
                    .tint(colors.accent)
                    Text(copy.stepTitle(practice.step))
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    switch practice.step {
                    case .choose: choose
                    case .adjust: adjust
                    case .review: review
                    }
                    Text(copy.stepHint(practice.step)).font(.body).foregroundStyle(colors.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 560)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: practice.step) { _ in scroll.scrollTo("progress", anchor: .top) }
        }
        .background(colors.background.ignoresSafeArea())
        .foregroundStyle(colors.ink)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                Button(copy.next(practice.step)) {
                    if practice.step == .review { exit() } else { practice.advance() }
                }
                .buttonStyle(StudioButtonStyle())
                .accessibilityIdentifier("wallpaper.practice.next")
                Text(copy.safePractice).font(.callout).foregroundStyle(colors.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(practice.step == .choose ? copy.exit : copy.previous) {
                    if practice.step == .choose { exit() } else { practice.back() }
                }
            }
            ToolbarItem(placement: .automatic) {
                WallpaperHelpButton(copy: copy) { open(.help) }
            }
        }
        .environment(\.colorScheme, colors.scheme)
    }

    private var ratio: some View {
        WallpaperPreviewButton(preview: practice.preview, copy: copy) { open(.ratio) }
            .background(colors.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder private var choose: some View {
        VStack(spacing: 6) {
            VehicleScreen(size: size, showsGuide: true) {
                PracticeArtwork(sample: practice.sample, night: practice.look == .night)
            }
            .frame(maxWidth: .infinity, maxHeight: 270)
            .accessibilityHidden(true)
            WallpaperPreviewButton(preview: practice.preview, copy: copy, caption: true) { open(.ratio) }
        }
        LookPicker(look: $practice.look, copy: copy, colors: colors)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14) {
            ForEach(WallpaperPractice.Sample.allCases, id: \.self) { item in
                ThumbnailButton(label: copy.group(item.rawValue + 1), selected: item == practice.sample) {
                    practice.sample = item
                } content: {
                    PracticeArtwork(sample: item, night: practice.look == .night)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var adjust: some View {
        WallpaperCrop(
            photo: sample, size: size, copy: copy, look: .day, shade: 0,
            showsGuide: practice.showsIcons, framing: $practice.framing, outputSize: practice.outputSize
        )
        .frame(maxHeight: 340)
        .overlay {
            if !practice.showsIcons {
                CropGrid().stroke(.white.opacity(0.7), lineWidth: 0.7)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        Label(
            practice.framing.zoom == 1 ? copy.zoomFirst : copy.adjust,
            systemImage: "arrow.up.left.and.arrow.down.right"
        )
        .frame(maxWidth: .infinity)
        .font(.body)
        ratio
        VStack(spacing: 8) {
            StudioSlider(
                name: copy.zoom, valueText: practice.framing.zoom.formatted(.percent),
                value: Binding(
                    get: { practice.framing.zoom },
                    set: { practice.framing = practice.framing.zoomed(to: $0) }),
                range: 1...5, startIcon: "minus.magnifyingglass", endIcon: "plus.magnifyingglass",
                colors: colors)
            Divider()
            Toggle(isOn: $practice.showsIcons) { Label(copy.overlay, systemImage: "square.grid.2x2") }
                .toggleStyle(.switch)
                .frame(minHeight: 48)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(colors.card, in: RoundedRectangle(cornerRadius: 20))
        Button {
            practice.resetCrop()
        } label: {
            Label(copy.reset, systemImage: "arrow.counterclockwise").frame(minHeight: 44)
        }
        .foregroundStyle(colors.accent)
    }

    @ViewBuilder private var review: some View {
        ratio
        ForEach(WallpaperLook.allCases, id: \.self) { look in
            WallpaperCanvas(
                photo: sample, size: size, framing: practice.framing, shade: practice.shade(look),
                outputSize: practice.outputSize
            )
            .frame(maxHeight: 260)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Label(copy.look(look), systemImage: look.symbol)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
            }
        }
        StudioSlider(
            name: copy.brightness, valueText: practice.brightness.formatted(.percent),
            value: $practice.brightness, range: NightBrightness.range,
            startIcon: "moon.fill", endIcon: "sun.max.fill", colors: colors
        )
        .padding(14)
        .background(colors.card, in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct CropGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for index in 1...2 {
            let x = rect.width * CGFloat(index) / 3
            let y = rect.height * CGFloat(index) / 3
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: rect.height))
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: rect.width, y: y))
        }
        return path
    }
}

struct PracticeArtwork: View {
    let sample: WallpaperPractice.Sample
    let night: Bool

    private var palette: [Color] {
        switch sample {
        case .ocean: [.cyan, .blue, .indigo, .purple]
        case .sunset: [.yellow, .orange, .red, .pink]
        case .meadow: [.mint, .green, .teal, .cyan]
        case .iris: [.pink, .purple, .indigo, .pink]
        case .glacier: [.white, .cyan, .blue, .indigo]
        case .coral: [.orange, .pink, .purple, .red]
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            ZStack {
                LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
                ForEach(0..<3, id: \.self) { index in
                    let level = height * (0.35 + 0.22 * CGFloat(index))
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: level))
                        path.addCurve(
                            to: CGPoint(x: width, y: level - height * 0.25),
                            control1: CGPoint(x: width * 0.36, y: level - height * 0.58),
                            control2: CGPoint(x: width * 0.54, y: level + height * 0.85))
                        path.addLine(to: CGPoint(x: width, y: height))
                        path.addLine(to: CGPoint(x: 0, y: height))
                    }
                    .fill(
                        LinearGradient(
                            colors: [palette[index + 1], palette[index]],
                            startPoint: .bottomLeading, endPoint: .topTrailing))
                }
            }
            .overlay(Color.black.opacity(night ? 0.43 : 0))
        }
        .clipped()
    }
}
#endif

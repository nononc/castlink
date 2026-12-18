#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import WallpaperEditing

/// Only the ratio picker can return a preference. The tutorial always uses bundled artwork.
struct WallpaperToolsSheet: View {
    let preview: WallpaperPreview
    let copy: StudioCopy
    let artwork: RatioArtwork<CGImage>
    @Binding private var manual: CanvasSize?
    @State private var flow: WallpaperHelpFlow
    @State private var sample: CGImage?
    @State private var loadFailed = false
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var height: PresentationDetent
    #endif

    init(
        _ destination: WallpaperDestination, copy: StudioCopy, preview: WallpaperPreview,
        manual: Binding<CanvasSize?>, artwork: RatioArtwork<CGImage>
    ) {
        self.preview = preview
        self.copy = copy
        self.artwork = artwork
        _manual = manual
        _flow = State(initialValue: WallpaperHelpFlow(root: destination, preview: preview))
        #if os(iOS)
        _height = State(initialValue: destination == .help ? .fraction(0.68) : .large)
        #endif
    }

    var body: some View {
        NavigationStack(path: $flow.path) {
            page(flow.root)
                .navigationDestination(for: WallpaperDestination.self) { page($0) }
        }
        .tint(StudioPalette(scheme: scheme).accent)
        .onChange(of: preview) { flow.refresh($0) }
        #if os(iOS)
        .presentationDetents([.fraction(0.68), .large], selection: $height)
        .presentationDragIndicator(.visible)
        .onAppear { if typeSize.isAccessibilitySize { height = .large } }
        .onChange(of: flow.path) { path in if !path.isEmpty { height = .large } }
        #else
        .frame(minWidth: 440, minHeight: 540)
        #endif
        .task(id: attempt) {
            guard sample == nil, flow.root != .ratio else { return }
            loadFailed = false
            do {
                let pair = try await WallpaperImages().previews(WallpaperProject())
                try Task.checkCancellation()
                sample = pair.day
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
    }

    @ViewBuilder
    private func page(_ destination: WallpaperDestination) -> some View {
        switch destination {
        case .help, .guide:
            WallpaperHelpPage(copy: copy, sample: sample, guide: destination == .guide) { flow.open($0) }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            if flow.practicing { flow.returnToPractice() } else { dismiss() }
                        } label: {
                            Label(copy.close, systemImage: "xmark.circle.fill")
                        }
                    }
                }
        case .ratio:
            WallpaperRatioPicker(
                preview: flow.practicing ? flow.practice.preview : flow.preview,
                copy: copy, artwork: flow.artwork(outside: artwork, sample: sample)
            ) { choice in
                flow.applyPreview(choice)
                if !flow.practicing {
                    manual = flow.preview.manual
                    dismiss()
                }
            }
            .toolbar {
                if flow.root == .ratio {
                    ToolbarItem(placement: .cancellationAction) { Button(copy.cancel) { dismiss() } }
                }
            }
        case .practice:
            if let sample {
                WallpaperPracticePage(
                    practice: $flow.practice, sample: sample, copy: copy,
                    open: { flow.open($0) }, exit: { dismiss() })
            } else {
                VStack(spacing: 16) {
                    if loadFailed {
                        Text(copy.photoError)
                        Button(copy.retry) { attempt += 1 }
                    } else {
                        ProgressView(copy.sampleCaption)
                    }
                    Button(copy.close) { dismiss() }
                }
                .padding()
            }
        }
    }
}

private struct WallpaperHelpPage: View {
    let copy: StudioCopy
    let sample: CGImage?
    let guide: Bool
    let open: (WallpaperDestination) -> Void
    @State private var expanded: WallpaperQuestion?
    @Environment(\.colorScheme) private var scheme
    private var colors: StudioPalette { StudioPalette(scheme: scheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if guide { instructions } else { questions }
            }
            .frame(maxWidth: 560)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(colors.background.ignoresSafeArea())
        .navigationTitle(guide ? copy.guideTitle : copy.wallpaperHelp)
    }

    private var artwork: some View {
        colors.accent
            .overlay {
                if let sample {
                    Image(decorative: sample, scale: 1)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
    }

    @ViewBuilder private var questions: some View {
        Button {
            open(.guide)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(copy.guideTitle).font(.title2.bold())
                    Text(copy.guideSubtitle).font(.body)
                }
                .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.forward.circle.fill")
                    .font(.title)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.white)
            .padding(20)
            .frame(minHeight: 124)
            .background {
                artwork.scaleEffect(x: -1, y: 1)
                    .overlay(
                        LinearGradient(
                            colors: [.black.opacity(0.78), .black.opacity(0.15)],
                            startPoint: .leading, endPoint: .trailing))
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("wallpaper.help.guide")

        Text(copy.questions).font(.title3.bold()).accessibilityAddTraits(.isHeader)
        VStack(spacing: 0) {
            ForEach(WallpaperQuestion.allCases, id: \.self) { topic in
                if topic != .ratio { Divider() }
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { expanded == topic },
                        set: { expanded = $0 ? topic : nil }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copy.answer(topic)).font(.body).foregroundStyle(colors.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let destination = topic.destination {
                            Button {
                                open(destination)
                            } label: {
                                HStack {
                                    Text(copy.shortcut(destination))
                                    Image(systemName: "chevron.forward")
                                }
                                .font(.body.weight(.medium))
                                .frame(minHeight: 44)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 14)
                } label: {
                    Label {
                        Text(copy.question(topic)).foregroundStyle(colors.ink)
                    } icon: {
                        Image(systemName: icon(topic)).foregroundStyle(colors.accent)
                    }
                    .font(.body)
                    .frame(minHeight: 56)
                }
            }
        }
        .padding(.horizontal, 16)
        .background(colors.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func icon(_ topic: WallpaperQuestion) -> String {
        switch topic {
        case .ratio: "aspectratio"
        case .icons: "square.grid.2x2"
        case .brightness: "moon.fill"
        case .original: "photo"
        }
    }

    @ViewBuilder private var instructions: some View {
        artwork
            .aspectRatio(2.2, contentMode: .fit)
            .overlay {
                HStack(spacing: 0) {
                    Color.clear
                    Color.black.opacity(0.49)
                }
            }
            .overlay(alignment: .bottom) {
                HStack {
                    Image(systemName: WallpaperLook.day.symbol)
                    Spacer()
                    Image(systemName: WallpaperLook.night.symbol)
                }
                .font(.title2)
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .padding()
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .accessibilityHidden(true)
        ForEach(WallpaperPractice.Step.allCases, id: \.self) { step in
            HStack(alignment: .top, spacing: 14) {
                Text("\(step.rawValue)")
                    .font(.headline)
                    .frame(minWidth: 34, minHeight: 34)
                    .foregroundStyle(colors.accent)
                    .background(colors.lightBlue, in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    Text(copy.stepTitle(step)).font(.headline)
                    Text(copy.stepHint(step)).font(.body).foregroundStyle(colors.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
        Text(copy.safePractice).font(.callout).foregroundStyle(colors.secondary)
            .multilineTextAlignment(.center).frame(maxWidth: .infinity)
        Button {
            open(.practice(.tour))
        } label: {
            Label(copy.trySample, systemImage: "mountain.2")
        }
        .buttonStyle(StudioButtonStyle())
        .accessibilityIdentifier("wallpaper.help.start")
    }
}
#endif

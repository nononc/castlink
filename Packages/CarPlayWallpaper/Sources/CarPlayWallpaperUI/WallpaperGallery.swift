#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import WallpaperEditing

/// Read-only snapshots. Choosing a thumbnail here never changes the editor, files or app settings.
struct WallpaperGallery: View {
    struct Picture {
        let photo: CGImage?
        let size: CanvasSize?
    }

    struct Pair: Identifiable {
        let id: String
        let name: String
        let day: Picture?
        let night: Picture?

        func picture(for look: WallpaperLook) -> Picture? {
            look == .day ? (day ?? night) : (night ?? day)
        }
    }

    let pairs: [Pair]
    let recent: (width: Int, height: Int)?
    let copy: StudioCopy
    @Binding var manual: CanvasSize?
    @Binding var tool: WallpaperDestination?
    let openStudio: () -> Void
    @State private var selection: String?
    @State private var look: WallpaperLook = .day
    @Environment(\.colorScheme) private var scheme

    private var colors: StudioPalette { StudioPalette(scheme: scheme) }
    private var pair: Pair? { pairs.first { $0.id == selection } ?? pairs.first }
    private var picture: Picture? { pair?.picture(for: look) }
    private var preview: WallpaperPreview {
        WallpaperPreview(recent: recent, original: picture?.size, manual: manual)
    }

    private var artwork: RatioArtwork<CGImage> {
        guard pair != nil else { return .pattern(.ocean, look) }
        guard let photo = picture?.photo else { return .unavailable }
        return .photo(photo, framing: Framing(), shade: 0, output: nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 6) {
                VehicleScreen(size: preview.active.size, showsGuide: picture?.photo != nil || pair == nil) {
                    image(pair)
                }
                .frame(maxWidth: .infinity, maxHeight: 310)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pair?.name ?? copy.sampleCaption)
                WallpaperPreviewButton(preview: preview, copy: copy, caption: true) { tool = .ratio }
            }

            if pair == nil || (pair?.day != nil && pair?.night != nil) {
                LookPicker(look: $look, copy: copy, colors: colors)
            }
            if pairs.isEmpty {
                Text(copy.sampleCaption).font(.callout).foregroundStyle(colors.secondary)
            } else {
                HStack {
                    Text(copy.previewOnly).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    if let pair, pair.day == nil || pair.night == nil {
                        let available: WallpaperLook = pair.day == nil ? .night : .day
                        Spacer()
                        Label(copy.look(available), systemImage: available.symbol)
                            .font(.callout).foregroundStyle(colors.secondary)
                    }
                }
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14
                ) {
                    ForEach(pairs) { item in
                        ThumbnailButton(label: item.name, selected: item.id == pair?.id) {
                            selection = item.id
                            if item.day == nil { look = .night }
                            if item.night == nil { look = .day }
                        } content: {
                            image(item)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            VStack(spacing: 10) {
                Button(action: openStudio) {
                    Label(copy.editOffline, systemImage: "photo.on.rectangle")
                }
                .buttonStyle(StudioButtonStyle())
                .accessibilityIdentifier("wallpaper.studio")
                Text(pairs.isEmpty ? copy.scope : copy.draftHint)
                    .font(.callout)
                    .foregroundStyle(colors.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(colors.accent)
        .sheet(item: $tool) { destination in
            WallpaperToolsSheet(
                destination, copy: copy, preview: preview, manual: $manual, artwork: artwork)
        }
    }

    @ViewBuilder
    private func image(_ item: Pair?) -> some View {
        if let item {
            colors.muted.overlay {
                if let photo = item.picture(for: look)?.photo {
                    Image(decorative: photo, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").font(.title2).foregroundStyle(colors.secondary)
                }
            }.clipped()
        } else {
            PracticeArtwork(sample: .ocean, night: look == .night)
        }
    }
}

struct ThumbnailButton<Content: View>: View {
    let label: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button(action: action) {
            content()
                .aspectRatio(1.65, contentMode: .fit)
                .frame(minHeight: 48)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(Color.accentColor, lineWidth: 3)
                            .padding(-4)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.blue)
                            .padding(5)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
#endif

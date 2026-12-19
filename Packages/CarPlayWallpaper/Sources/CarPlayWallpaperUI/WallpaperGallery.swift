#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import WallpaperEditing

/// Read-only snapshots. Choosing a thumbnail here never changes the editor, files or app settings.
struct WallpaperGallery: View {
    enum EntryIcon: String, CaseIterable {
        case manage = "square.grid.2x2.fill"
        case studio = "photo.on.rectangle"
    }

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
    let pending: Int
    let busy: Bool
    let openManager: () -> Void
    let openStudio: () -> Void
    @State private var selection: String?
    @State private var look: WallpaperLook = .day
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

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
        let sections = WallpaperSections(
            variants: pairs.map { ($0.day != nil, $0.night != nil) }, pending: pending)
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(pair == nil ? copy.sampleCaption : copy.previewTitle)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    if let pair, pair.day == nil || pair.night == nil {
                        let available: WallpaperLook = pair.day == nil ? .night : .day
                        Spacer(minLength: 0)
                        Label(copy.look(available), systemImage: available.symbol)
                            .font(.subheadline).foregroundStyle(colors.secondary)
                    }
                }
                .padding(.horizontal, 3)
                VehicleScreen(size: preview.active.size, showsGuide: picture?.photo != nil || pair == nil) {
                    image(pair)
                }
                .frame(maxWidth: .infinity, maxHeight: 310)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pair?.name ?? copy.sampleCaption)
                .accessibilityIdentifier("wallpaper.vehicle")
                WallpaperPreviewButton(preview: preview, copy: copy, caption: true) { tool = .ratio }
                if pair == nil || (pair?.day != nil && pair?.night != nil) {
                    LookPicker(look: $look, copy: copy, colors: colors)
                }
                if sections.showsThumbnails { choices }
            }
            VStack(spacing: 0) {
                Button(action: openManager) {
                    entry(
                        title: copy.manage,
                        hint: busy
                            ? copy.loading : copy.managementSummary(count: sections.count, pending: pending),
                        symbol: .manage, tint: colors.accent, attention: pending > 0)
                }
                .accessibilityIdentifier("wallpaper.manage")
                Divider().padding(.leading, typeSize.isAccessibilitySize ? 16 : 68)
                Button(action: openStudio) {
                    entry(title: copy.create, hint: copy.draftHint, symbol: .studio, tint: .indigo)
                }
                .accessibilityIdentifier("wallpaper.studio")
            }
            .buttonStyle(.plain)
            .background(colors.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .tint(colors.accent)
        .sheet(item: $tool) { destination in
            WallpaperToolsSheet(
                destination, copy: copy, preview: preview, manual: $manual, artwork: artwork)
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(pairs) { item in
                        ThumbnailButton(label: item.name, selected: item.id == pair?.id) {
                            selection = item.id
                            if item.day == nil { look = .night }
                            if item.night == nil { look = .day }
                        } content: {
                            image(item)
                        }
                        .frame(width: typeSize.isAccessibilitySize ? 112 : 88)
                    }
                }
                .padding(6)  // Space for the selection ring at both ends of the strip.
            }
            Text(copy.previewOnly).font(.footnote).foregroundStyle(colors.secondary)
                .padding(.horizontal, 4)
        }
    }

    private func entry(
        title: String, hint: String, symbol: EntryIcon, tint: Color, attention: Bool = false
    ) -> some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: symbol.rawValue)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(colors.ink)
                Text(hint).font(.subheadline).foregroundStyle(attention ? colors.accent : colors.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, minHeight: 76)
        .contentShape(Rectangle())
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

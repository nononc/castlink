#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import WallpaperEditing

/// The unconfirmed crop is local to this presentation, including while comparing ratios.
struct WallpaperRatioPicker: View {
    let preview: WallpaperPreview
    let copy: StudioCopy
    let artwork: RatioArtwork<CGImage>
    let confirm: (CanvasSize?) -> Void
    @State private var picker: PreviewPickerState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        preview: WallpaperPreview, copy: StudioCopy, artwork: RatioArtwork<CGImage>,
        confirm: @escaping (CanvasSize?) -> Void
    ) {
        _picker = State(initialValue: PreviewPickerState(preview))
        self.preview = preview
        self.copy = copy
        self.artwork = artwork
        self.confirm = confirm
    }

    private var colors: StudioPalette { StudioPalette(scheme: scheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let target = picker.displayed {
                    if case .unavailable = artwork {
                        Label(copy.noPreview, systemImage: "photo").foregroundStyle(colors.secondary)
                    } else {
                        picture(target.size)
                            .frame(maxHeight: 260)
                            .frame(maxWidth: .infinity)
                            .accessibilityHidden(true)
                    }
                    Text("\(copy.target(target)) · \(target.size.ratioLabel) · \(target.size.label)")
                        .font(.body.monospacedDigit())
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                }
                if let proposal = picker.proposal, let reference = proposal.comparison {
                    comparison(proposal.active, reference)
                }
                let automatic = picker.initial.automatic
                option(
                    .automatic, title: copy.target(automatic), value: automatic.size.label,
                    symbol: automatic.source == .recent ? "car" : "aspectratio")
                Text(copy.otherRatios).font(.headline)
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: typeSize >= .xxLarge ? 150 : 95), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(WallpaperPreview.presets, id: \.self) { size in
                        preset(size)
                    }
                }
                option(.custom, title: copy.custom, value: nil, symbol: "slider.horizontal.3")
                if picker.mode == .custom {
                    HStack {
                        dimension(copy.width, value: $picker.width)
                        Text("×").accessibilityHidden(true)
                        dimension(copy.height, value: $picker.height)
                    }
                    Text(copy.sizeHint)
                        .font(.callout)
                        .foregroundStyle(picker.proposal == nil ? Color.red : colors.secondary)
                }
                Text(copy.previewHint).font(.callout).foregroundStyle(colors.secondary)
            }
            .frame(maxWidth: 560)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(colors.background.ignoresSafeArea())
        .navigationTitle(copy.aspect)
        .onChange(of: preview) { picker.refresh($0) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(copy.confirmRatio(picker.proposal?.active)) {
                if let proposal = picker.proposal { confirm(proposal.manual) }
            }
            .buttonStyle(StudioButtonStyle())
            .disabled(picker.proposal == nil)
            .accessibilityIdentifier("wallpaper.preview.confirm")
            .frame(maxWidth: 560)
            .padding(16)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
    }

    private func comparison(_ choice: WallpaperPreview.Target, _ reference: WallpaperPreview.Target)
        -> some View
    {
        let layout =
            typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ForEach([false, true], id: \.self) { comparing in
                let target = comparing ? reference : choice
                let selected = picker.comparing == comparing
                Button {
                    picker.comparing = comparing
                } label: {
                    Text("\(copy.target(target)) \(target.size.ratioLabel)")
                        .font(.body.weight(selected ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            selected ? colors.card : Color.clear, in: RoundedRectangle(cornerRadius: 19)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(colors.muted, in: RoundedRectangle(cornerRadius: 23))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(copy.compare)
    }

    @ViewBuilder
    private func picture(_ size: CanvasSize) -> some View {
        switch artwork {
        case .photo(let photo, let framing, let shade, let outputSize):
            WallpaperCanvas(photo: photo, size: size, framing: framing, shade: shade, outputSize: outputSize)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        case .pattern(let sample, let look):
            PracticeArtwork(sample: sample, night: look == .night)
                .aspectRatio(size.aspect, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        case .unavailable:
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(colors.secondary, lineWidth: 1.5)
                .aspectRatio(size.aspect, contentMode: .fit)
        }
    }

    private func preset(_ size: CanvasSize) -> some View {
        let selected = picker.mode == .preset(size)
        return Button {
            picker.mode = .preset(size)
        } label: {
            VStack(spacing: 4) {
                picture(size).frame(height: 54).accessibilityHidden(true)
                Text(copy.preset(size)).font(.body.weight(.medium))
                Text(size.ratioLabel).font(.callout.monospacedDigit()).foregroundStyle(colors.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(colors.card, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(selected ? colors.accent : Color.clear, lineWidth: 2)
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, colors.action)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func option(_ mode: PreviewPickerState.Mode, title: String, value: String?, symbol: String)
        -> some View
    {
        let selected = picker.mode == mode
        return Button {
            picker.mode = mode
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(colors.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.medium))
                    if let value {
                        Text(value).font(.callout.monospacedDigit()).foregroundStyle(colors.secondary)
                    }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(colors.accent) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 54)
            .background(colors.card, in: RoundedRectangle(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func dimension(_ name: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.callout).foregroundStyle(colors.secondary)
            TextField(name, text: value)
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .background(colors.card, in: RoundedRectangle(cornerRadius: 12))
                #if os(iOS)
            .keyboardType(.numberPad)
                #endif
        }
    }
}
#endif

#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import UniformTypeIdentifiers
import WallpaperEditing

#if canImport(PhotosUI)
import PhotosUI
#endif

struct StudioSizeSheet: View {
    @ObservedObject var model: WallpaperViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var width: String
    @State private var height: String

    init(model: WallpaperViewModel) {
        self.model = model
        _width = State(initialValue: String(model.project.size.width))
        _height = State(initialValue: String(model.project.size.height))
    }

    private var selection: CanvasSize? {
        CanvasSize.custom(width: width, height: height)
    }

    var body: some View {
        let copy = model.copy
        NavigationStack {
            Form {
                Section {
                    ForEach(CanvasSize.options(including: model.suggestedSize), id: \.self) { size in
                        Button {
                            width = String(size.width)
                            height = String(size.height)
                        } label: {
                            HStack(spacing: 14) {
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(lineWidth: 1.5)
                                    .frame(width: 34, height: 34 / size.aspect)
                                Text(size.label).monospacedDigit()
                                Spacer()
                                if model.suggestedSize == size {
                                    Text(copy.recent).font(.callout).foregroundStyle(.secondary)
                                }
                                if selection == size {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selection == size ? .isSelected : [])
                    }
                }
                Section {
                    HStack {
                        dimension(copy.width, text: $width)
                        Text("×").foregroundStyle(.secondary)
                        dimension(copy.height, text: $height)
                    }
                } header: {
                    Text(copy.custom)
                } footer: {
                    Text(copy.sizeHint).foregroundStyle(selection == nil ? Color.red : .secondary)
                }
                if let selection, let photo = model.previews?[model.look] {
                    Section {
                        HStack(spacing: 14) {
                            WallpaperCanvas(
                                photo: photo, size: selection, framing: model.framing,
                                shade: model.project.shade(model.look)
                            )
                            .frame(maxWidth: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(copy.canvasPreview).font(.callout).foregroundStyle(.secondary)
                                Text(selection.label).font(.body.weight(.semibold)).monospacedDigit()
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(copy.dimensions)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(copy.cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copy.done) {
                        if let selection {
                            model.changeSize(selection)
                            dismiss()
                        }
                    }
                    .disabled(selection == nil || model.busy)
                }
            }
        }
    }

    private func dimension(_ name: String, text: Binding<String>) -> some View {
        TextField(name, text: text)
            .multilineTextAlignment(.center)
            .monospacedDigit()
            .frame(minHeight: 44)
            .accessibilityLabel(name)
            #if os(iOS)
        .keyboardType(.numberPad)
            #endif
    }
}

struct StudioExportSheet: View {
    @ObservedObject var model: WallpaperViewModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<WallpaperLook> = [.day, .night]

    private var colors: StudioPalette { StudioPalette(scheme: scheme) }

    var body: some View {
        let copy = model.copy
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if let previews = model.previews {
                        ForEach(WallpaperLook.allCases, id: \.self) { look in
                            choice(look, photo: previews[look])
                        }
                    }
                    Text(copy.exportHint)
                        .font(.callout)
                        .foregroundStyle(colors.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .disabled(model.busy)
                .frame(maxWidth: 540)
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .background(colors.background.ignoresSafeArea())
            .navigationTitle(copy.export)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy.cancel) { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if let failure = model.failure {
                        Text(failure).font(.footnote).foregroundStyle(.red)
                    }
                    Button {
                        model.prepareExport(WallpaperLook.allCases.filter { selected.contains($0) })
                    } label: {
                        if model.busy {
                            HStack {
                                ProgressView().controlSize(.small).tint(.white)
                                Text(copy.activity(.exporting))
                            }
                        } else {
                            Text(copy.exportButton(selected.count))
                        }
                    }
                    .buttonStyle(StudioButtonStyle())
                    .disabled(selected.isEmpty || model.busy || model.choosesDestination)
                }
                .frame(maxWidth: 540)
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
            }
            .fileExporter(
                isPresented: $model.choosesDestination, documents: model.documents, contentType: .jpeg
            ) {
                result in
                model.completeExport(result)
                if case .success(let urls) = result, !urls.isEmpty, model.failure == nil { dismiss() }
            }
        }
        .onDisappear { model.leaveExport() }
    }

    private func choice(_ look: WallpaperLook, photo: CGImage) -> some View {
        let checked = selected.contains(look)
        return Button {
            if checked { selected.remove(look) } else { selected.insert(look) }
        } label: {
            VStack(spacing: 8) {
                WallpaperCanvas(
                    photo: photo, size: model.project.size, framing: model.project.artwork(look).framing,
                    shade: model.project.shade(look)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                HStack(spacing: 8) {
                    Image(systemName: look.symbol).foregroundStyle(look.tint)
                    Text(model.copy.look(look)).font(.body.weight(.semibold))
                    Spacer()
                    Text("JPEG · \(model.project.size.label)")
                        .font(.callout.monospacedDigit()).foregroundStyle(colors.secondary)
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(checked ? colors.accent : colors.secondary)
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 4)
            }
            .padding(10)
            .background(colors.card, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .stroke(checked ? colors.accent : .clear, lineWidth: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

/// 从「车载壁纸 → 制作与导出」打开，编辑本机草稿并导出 JPEG 副本。
struct WallpaperStudioSheet: View {
    @StateObject private var model: WallpaperViewModel
    private let recentDisplay: CanvasSize?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    #if DEBUG && targetEnvironment(simulator)
    @Environment(\.wallpaperDemoScene) private var demo
    #endif
    #if canImport(PhotosUI)
    @State private var photo: PhotosPickerItem?
    #endif
    @State private var panel: Panel?
    @State private var confirmation: Confirmation?

    private enum Panel: Int, Identifiable {
        case size, export, help, ratio
        var id: Int { rawValue }
    }

    private enum Confirmation: Int, Identifiable {
        case clear, relink, overwrite
        var id: Int { rawValue }
    }

    init(
        suggestedSize: (width: Int, height: Int)? = nil,
        previewOverride: CanvasSize? = nil,
        language: WallpaperLanguage = .preferred,
        directory: URL? = nil,
        onEvent: @escaping @Sendable (WallpaperEvent) -> Void = { _ in }
    ) {
        let suggested = suggestedSize.flatMap { CanvasSize.slotCanvas(width: $0.width, height: $0.height) }
        self.recentDisplay = suggested
        let resolvedDirectory =
            directory
            ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("WallpaperStudio", isDirectory: true)
        _model = StateObject(
            wrappedValue: WallpaperViewModel(
                size: suggested, language: language, store: DraftStore(directory: resolvedDirectory),
                previewOverride: previewOverride, onEvent: onEvent
            ))
    }

    private var copy: StudioCopy { model.copy }
    private var colors: StudioPalette { StudioPalette(scheme: scheme) }
    private var artwork: RatioArtwork<CGImage> {
        guard let photo = model.previews?[model.look] else { return .unavailable }
        return .photo(
            photo, framing: model.framing, shade: model.project.shade(model.look), output: model.project.size)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    LookPicker(look: $model.look, copy: copy, colors: colors)
                        .disabled(model.busy)
                    if let previews = model.previews {
                        studioPreview(previews[model.look])
                            #if DEBUG && targetEnvironment(simulator)
                        .onAppear { demo?.appeared(.studio) }
                            #endif
                        studioAdjustments.disabled(model.busy)
                        studioPreferences.disabled(model.busy)
                    } else if !model.busy {
                        Button(copy.retry) { model.open() }
                    }
                    Text(copy.scope)
                        .font(.callout)
                        .foregroundStyle(colors.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 600)
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(colors.ink)
            .background(colors.background.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) { studioActions }
            .tint(colors.accent)
            .navigationTitle(copy.editOffline)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy.done) {
                        Task {
                            if await model.completePendingSaveBeforeDismiss() {
                                dismiss()
                            }
                        }
                    }
                    .disabled(model.jobs.current == .saving)
                }
                ToolbarItem(placement: .automatic) {
                    WallpaperHelpButton(copy: copy) { panel = .help }
                }
                ToolbarItem(placement: .automatic) {
                    Menu {
                        Button(copy.reset) { model.setFraming(Framing()) }
                        if !model.usingSample {
                            Button(copy.sample) { model.useSample() }
                        }
                        if model.hasDraft {
                            Button(copy.clear, role: .destructive) { confirmation = .clear }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(model.busy)
                }
            }
            .interactiveDismissDisabled(model.jobs.current == .saving)
            .onAppear {
                if model.recentDisplay != recentDisplay { model.recentDisplay = recentDisplay }
                model.open()
            }
            .onChange(of: recentDisplay) { model.recentDisplay = $0 }
            .onDisappear { model.handleDisappear() }
            .sheet(item: $panel) { item in
                switch item {
                case .size: StudioSizeSheet(model: model)
                case .export: StudioExportSheet(model: model)
                case .help, .ratio:
                    WallpaperToolsSheet(
                        item == .help ? .help : .ratio,
                        copy: copy, preview: model.preview, manual: $model.previewOverride,
                        artwork: artwork)
                }
            }
            .alert(item: $confirmation) { item in
                switch item {
                case .clear:
                    Alert(
                        title: Text(copy.clear), message: Text(copy.clearDetail),
                        primaryButton: .destructive(Text(copy.clear)) { model.clear() },
                        secondaryButton: .cancel(Text(copy.cancel)))
                case .relink:
                    Alert(
                        title: Text(copy.relink), message: Text(copy.relinkDetail),
                        primaryButton: .default(Text(copy.done)) { model.setLinked(true) },
                        secondaryButton: .cancel(Text(copy.cancel)))
                case .overwrite:
                    Alert(
                        title: Text(copy.overwrite),
                        primaryButton: .destructive(Text(copy.saveDraft)) { model.save() },
                        secondaryButton: .cancel(Text(copy.cancel)))
                }
            }
        }
    }

    private func studioPreview(_ photoImage: CGImage) -> some View {
        let stacked = typeSize >= .xxLarge
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        return VStack(spacing: 0) {
            WallpaperCrop(
                photo: photoImage, size: model.preview.active.size, copy: copy, look: model.look,
                shade: model.project.shade(model.look), showsGuide: model.showsGuide,
                framing: Binding(get: { model.framing }, set: { model.setFraming($0) }),
                outputSize: model.project.size
            )
            .id(model.look)
            .frame(maxHeight: 360)
            .disabled(model.busy)
            WallpaperPreviewButton(preview: model.preview, copy: copy) { panel = .ratio }
                .disabled(model.busy)
            Divider()
            layout {
                Text(model.framing.zoom == 1 ? copy.zoomFirst : copy.adjust)
                if !stacked { Spacer(minLength: 0) }
                Button {
                    model.setFraming(Framing())
                } label: {
                    Label(copy.reset, systemImage: "arrow.counterclockwise")
                        .foregroundStyle(colors.accent)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .disabled(model.busy)
            }
            .font(.callout)
            .foregroundStyle(colors.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 6)

            #if canImport(PhotosUI)
            let pickLabel = model.usingSample ? copy.pickPhoto : copy.replacePhoto
            PhotosPicker(selection: $photo, matching: .images) {
                Label(pickLabel, systemImage: "photo.on.rectangle")
            }
            .buttonStyle(StudioButtonStyle(primary: false))
            .disabled(model.busy && model.jobs.current != .importing)
            .onChange(of: photo) { item in
                guard let item else { return }
                photo = nil
                model.importPhoto {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return data
                }
            }
            #endif
        }
        .padding(10)
        .background(colors.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var studioAdjustments: some View {
        VStack(spacing: 8) {
            StudioSlider(
                name: copy.zoom, valueText: String(format: "%.2f×", model.framing.zoom),
                value: Binding(
                    get: { model.framing.zoom }, set: { model.setFraming(model.framing.zoomed(to: $0)) }),
                range: 1...5, startIcon: "minus.magnifyingglass", endIcon: "plus.magnifyingglass",
                colors: colors)
            if model.look == .night {
                Divider()
                StudioNightSlider(
                    copy: copy,
                    shade: Binding(get: { model.project.shade(.night) }, set: { model.setShade($0) }))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .background(colors.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var studioPreferences: some View {
        let linked = Binding(
            get: { model.project.linked },
            set: { value in
                if value && model.project.artwork(.day) != model.project.artwork(.night) {
                    confirmation = .relink
                } else {
                    model.setLinked(value)
                }
            })
        return VStack(spacing: 0) {
            Toggle(isOn: $model.showsGuide) {
                Label(copy.overlay, systemImage: "square.grid.2x2")
            }
            .frame(minHeight: 54)
            Divider()
            Toggle(isOn: linked) { Label(copy.linked, systemImage: "link") }
                .frame(minHeight: 54)
            Divider()
            Button {
                panel = .size
            } label: {
                HStack {
                    Label(copy.dimensions, systemImage: "photo")
                    Spacer()
                    Text(model.project.size.label).monospacedDigit().foregroundStyle(colors.secondary)
                    Image(systemName: "chevron.forward").foregroundStyle(colors.secondary)
                }
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("studio.export.size")
        }
        .font(.body)
        .toggleStyle(.switch)
        .tint(colors.action)
        .padding(.horizontal, 16)
        .background(colors.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var studioActions: some View {
        let layout =
            typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return VStack(spacing: 10) {
            if let operation = model.jobs.current, operation != .exporting {
                layout {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text(copy.activity(operation)).font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if operation == .importing {
                        Button {
                            model.cancel()
                        } label: {
                            Text(copy.cancel).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                    }
                }
            } else if let failure = model.failure {
                Text(failure).foregroundStyle(.red).font(.footnote)
            } else if let notice = model.notice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(colors.accent)
            }
            layout {
                Button(copy.saveDraft) {
                    if model.unreadableDraft { confirmation = .overwrite } else { model.save() }
                }
                .buttonStyle(StudioButtonStyle(primary: false))
                Button {
                    model.failure = nil
                    panel = .export
                } label: {
                    Label(copy.export, systemImage: "square.and.arrow.up")
                }
                .buttonStyle(StudioButtonStyle())
            }
            .disabled(model.busy || model.previews == nil)
        }
        .frame(maxWidth: 600)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }
}
#endif

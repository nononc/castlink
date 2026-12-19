import WallpaperEditing

/// 一组能有两种外观。选组、按外观筛选和批量操作的出现条件各不相同。
struct WallpaperSections {
    let count: Int
    let showsThumbnails: Bool
    let showsFilter: Bool
    let showsApplyBar: Bool
    var showsBatch: Bool { count > 1 }

    init(variants: [(day: Bool, night: Bool)], pending: Int) {
        let days = variants.filter(\.day).count
        let nights = variants.filter(\.night).count
        count = days + nights
        showsThumbnails = variants.count > 1
        showsFilter = days > 0 && nights > 0
        showsApplyBar = count > 0 && pending > 0
    }

    func effectiveFilter(_ selected: WallpaperAppearanceFilter) -> WallpaperAppearanceFilter {
        showsFilter ? selected : .all
    }

    func includes(day: Bool, night: Bool, filter: WallpaperAppearanceFilter) -> Bool {
        switch effectiveFilter(filter) {
        case .all: day || night
        case .light: day
        case .dark: night
        }
    }
}

/// A variant may exist even when its pixel dimensions are unavailable.
struct CropAppearance {
    struct Variant {
        let look: WallpaperLook
        let size: CanvasSize?
    }

    let canSwitch: Bool
    let canEdit: Bool
    let look: WallpaperLook
    let output: CanvasSize?
    let shade: Double

    init(
        primary: Variant, counterpart: Variant?, selected: WallpaperLook, hasPhoto: Bool,
        importing: Bool = false, nightDimming: Double
    ) {
        canEdit = hasPhoto && !importing
        let visible: Variant
        if hasPhoto, let counterpart, counterpart.look != primary.look {
            canSwitch = true
            visible = selected == counterpart.look ? counterpart : primary
        } else {
            canSwitch = false
            visible = primary
        }
        look = visible.look
        output = visible.size
        shade = hasPhoto && visible.look == .night ? nightDimming : 0
    }
}

/// Keep the photo and its rendering parameters together. A missing thumbnail is not a sample.
enum RatioArtwork<Photo> {
    case photo(Photo, framing: Framing, shade: Double, output: CanvasSize?)
    case pattern(WallpaperPractice.Sample, WallpaperLook)
    case unavailable
}

extension RatioArtwork: Equatable where Photo: Equatable {}

/// A sheet edits this copy. Closing it without confirming cannot change the caller's preview.
struct PreviewPickerState {
    enum Mode: Equatable { case automatic, preset(CanvasSize), custom }
    private(set) var initial: WallpaperPreview
    var comparing = false
    var mode: Mode { didSet { comparing = false } }
    var width: String { didSet { comparing = false } }
    var height: String { didSet { comparing = false } }

    init(_ preview: WallpaperPreview) {
        initial = preview
        width = String(preview.active.size.width)
        height = String(preview.active.size.height)
        if let size = preview.manual {
            mode = WallpaperPreview.presets.contains(size) ? .preset(size) : .custom
        } else {
            mode = .automatic
        }
    }

    mutating func refresh(_ preview: WallpaperPreview) {
        guard preview != initial else { return }
        initial = preview
        comparing = false
        if mode == .automatic {
            width = String(preview.automatic.size.width)
            height = String(preview.automatic.size.height)
        }
    }

    var proposal: WallpaperPreview? {
        var result = initial
        switch mode {
        case .automatic: result.manual = nil
        case .preset(let size): result.manual = size
        case .custom:
            guard let size = CanvasSize.custom(width: width, height: height) else { return nil }
            result.manual = size
        }
        return result
    }

    var displayed: WallpaperPreview.Target? {
        guard let proposal else { return nil }
        if comparing, let comparison = proposal.comparison { return comparison }
        return proposal.active
    }
}

enum WallpaperDestination: Hashable, Identifiable {
    case help, guide, ratio, practice(WallpaperPractice.Entry)

    var id: Self { self }

    var entry: WallpaperPractice.Entry? {
        if case .practice(let entry) = self { return entry }
        return nil
    }
}

/// One navigation stack per sheet. Help opened in practice must return to that same lesson.
struct WallpaperHelpFlow {
    let root: WallpaperDestination
    var path: [WallpaperDestination] = []
    private(set) var preview: WallpaperPreview
    var practice: WallpaperPractice

    init(root: WallpaperDestination, preview: WallpaperPreview) {
        self.root = root
        self.preview = preview
        practice = WallpaperPractice(entry: root.entry ?? .tour, preview: preview)
    }

    var practicing: Bool { root.entry != nil || path.contains { $0.entry != nil } }

    func artwork<Photo>(outside: RatioArtwork<Photo>, sample: Photo?) -> RatioArtwork<Photo> {
        guard practicing else { return outside }
        if practice.step == .choose { return .pattern(practice.sample, practice.look) }
        guard let sample else { return .unavailable }
        let shade = practice.step == .review ? practice.shade(.night) : 0
        return .photo(sample, framing: practice.framing, shade: shade, output: practice.outputSize)
    }

    mutating func refresh(_ latest: WallpaperPreview) {
        preview = latest
        let localChoice = practice.preview.manual
        practice.preview = latest
        if practicing { practice.preview.manual = localChoice }
    }

    mutating func open(_ destination: WallpaperDestination) {
        if let entry = destination.entry {
            if practicing {
                practice.open(entry)
                returnToPractice()
                return
            }
            practice = WallpaperPractice(entry: entry, preview: preview)
        }
        path.append(destination)
    }

    mutating func applyPreview(_ manual: CanvasSize?) {
        if practicing {
            practice.preview.manual = manual
            returnToPractice()
        } else {
            preview.manual = manual
        }
    }

    mutating func returnToPractice() {
        while let last = path.last, last.entry == nil { path.removeLast() }
    }
}

enum WallpaperQuestion: CaseIterable {
    case ratio, icons, brightness, original

    var destination: WallpaperDestination? {
        switch self {
        case .ratio: .ratio
        case .icons: .practice(.icons)
        case .brightness: .practice(.brightness)
        case .original: nil
        }
    }
}

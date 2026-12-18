/// A throwaway lesson. It owns only display state, never a photo, a draft store or an editor.
package struct WallpaperPractice: Equatable, Sendable {
    package enum Entry: Sendable { case tour, icons, brightness }
    package enum Step: Int, CaseIterable, Sendable { case choose = 1, adjust, review }
    package enum Sample: Int, CaseIterable, Sendable { case ocean, sunset, meadow, iris, glacier, coral }

    package private(set) var step = Step.choose
    package var preview: WallpaperPreview
    package var sample = Sample.ocean
    package var look = WallpaperLook.day
    package var framing = Framing(y: 0.38, zoom: 1.15)
    package var showsIcons = false
    package var brightness = 0.53
    /// Practice has no file, but the same two-stage crop as a real one.
    /// Without an original wallpaper the bundled sample uses a 16:9 output.
    package var outputSize: CanvasSize { preview.original ?? .standard }

    package init(entry: Entry, preview: WallpaperPreview) {
        self.preview = preview
        open(entry)
    }

    package mutating func open(_ entry: Entry) {
        switch entry {
        case .tour: step = .choose
        case .icons:
            step = .adjust
            showsIcons = true
        case .brightness: step = .review
        }
    }

    package mutating func advance() {
        if let next = Step(rawValue: step.rawValue + 1) { step = next }
    }

    package mutating func back() {
        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
    }

    package mutating func resetCrop() {
        framing = Framing()
    }

    package func shade(_ look: WallpaperLook) -> Double {
        look == .day ? 0 : NightBrightness.shade(for: brightness)
    }
}

import Foundation

package enum WallpaperLook: String, CaseIterable, Sendable {
    case day
    case night
}

/// The editor stores dimming; people adjust brightness (darker on the left).
package enum NightBrightness {
    package static let range = (1 - WallpaperProject.maxShade)...1

    package static func shade(for brightness: Double) -> Double {
        min(WallpaperProject.maxShade, max(0, 1 - brightness))
    }

    package static func value(forShade shade: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, 1 - shade))
    }
}

/// Only metadata-free, upright JPEGs enter the draft. A nil photo means the bundled landscape.
package struct Artwork: Codable, Equatable, Sendable {
    package var jpeg: Data?
    package var framing = Framing()

    fileprivate var isValid: Bool {
        let photoFits = jpeg.map { (1...WallpaperProject.maxPhotoBytes).contains($0.count) } ?? true
        return photoFits && framing == Framing(x: framing.x, y: framing.y, zoom: framing.zoom)
    }
}

/// When linked, there is just one photo and one crop. Night dimming never alters the day image.
package struct WallpaperProject: Codable, Equatable, Sendable {
    package static let maxPhotoBytes = 16 * 1024 * 1024
    package static let maxShade = 0.7
    package var size: CanvasSize
    private var day = Artwork()
    private var separateNight: Artwork?
    private var nightShade = 0.4

    package init(size: CanvasSize = .standard) {
        self.size = size
    }

    package var linked: Bool { separateNight == nil }

    package func artwork(_ look: WallpaperLook) -> Artwork {
        look == .day ? day : separateNight ?? day
    }

    package func shade(_ look: WallpaperLook) -> Double {
        look == .day ? 0 : nightShade
    }

    package mutating func setNightShade(_ level: Double) {
        guard level.isFinite else { return }
        nightShade = min(Self.maxShade, max(0, level))
    }

    package mutating func setLinked(_ linked: Bool) {
        guard linked != self.linked else { return }
        separateNight = linked ? nil : day
    }

    package mutating func replacePhoto(_ jpeg: Data?, for look: WallpaperLook) {
        let newImage = Artwork(jpeg: jpeg)
        if look == .night && !linked {
            separateNight = newImage
        } else {
            day = newImage
        }
    }

    package mutating func setFraming(_ framing: Framing, for look: WallpaperLook) {
        if look == .night && !linked {
            separateNight?.framing = framing
        } else {
            day.framing = framing
        }
    }

    var isValid: Bool {
        CanvasSize(width: size.width, height: size.height) != nil && day.isValid
            && (separateNight?.isValid ?? true) && (0...Self.maxShade).contains(nightShade)
    }
}

/// A new selection supersedes an in-flight import. All other operations are exclusive.
/// Ownership is checked even for errors, since providers may finish after cancellation.
package struct EditorJobs: Sendable {
    package enum Operation: Sendable {
        case opening, importing, saving, exporting, clearing
    }

    package private(set) var current: Operation?
    private var owner: UUID?

    package init() {}

    package mutating func begin(_ operation: Operation) -> UUID? {
        guard current == nil || (current == .importing && operation == .importing) else { return nil }
        let ticket = UUID()
        owner = ticket
        current = operation
        return ticket
    }

    package mutating func finish(_ ticket: UUID) -> Bool {
        guard owner == ticket else { return false }
        cancel()
        return true
    }

    package mutating func cancel() {
        owner = nil
        current = nil
    }
}

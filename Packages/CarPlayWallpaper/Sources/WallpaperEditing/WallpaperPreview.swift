import Foundation

extension CanvasSize {
    package var ratioLabel: String {
        var a = width
        var b = height
        while b != 0 { (a, b) = (b, a % b) }
        return "\(width / a):\(height / a)"
    }

    package static func custom(width: String, height: String) -> Self? {
        guard let w = Int(width.trimmingCharacters(in: .whitespacesAndNewlines)),
            let h = Int(height.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        return Self(width: w, height: h)
    }

    func hasSameAspect(as other: Self) -> Bool {
        width * other.height == height * other.width
    }
}

/// Display geometry only. Never use a receiver's dimensions to allocate an export bitmap.
package struct WallpaperPreview: Equatable, Sendable {
    package enum Source: Sendable { case recent, original, standard, manual }

    package struct Target: Equatable, Sendable {
        package let source: Source
        package let size: CanvasSize
    }

    /// One example per aspect, unlike the JPEG size picker which also offers 720p.
    package static let presets: [CanvasSize] = [.standard, .wide, .panoramic]

    private let recent: CanvasSize?
    package var original: CanvasSize?
    package var manual: CanvasSize?

    package init(
        recent: (width: Int, height: Int)? = nil,
        original: CanvasSize? = nil, manual: CanvasSize? = nil
    ) {
        self.recent = recent.flatMap { CanvasSize.slotCanvas(width: $0.width, height: $0.height) }
        self.original = original
        self.manual = manual
    }

    package var automatic: Target {
        if let recent { return Target(source: .recent, size: recent) }
        if let original { return Target(source: .original, size: original) }
        return Target(source: .standard, size: .standard)
    }

    package var active: Target {
        if let manual { return Target(source: .manual, size: manual) }
        return automatic
    }

    package var comparison: Target? {
        if !active.size.hasSameAspect(as: automatic.size) { return automatic }
        guard let original, !active.size.hasSameAspect(as: original) else { return nil }
        return Target(source: .original, size: original)
    }
}

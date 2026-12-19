#if DEBUG && (targetEnvironment(simulator) || os(macOS)) && canImport(SwiftUI) && canImport(ImageIO)
import CarPlayWallpaperCore
import SwiftUI
import WallpaperEditing

enum WallpaperDemoPage: String, Sendable {
    case single, pair, wallpaper, manage, pending, studio
}

/// An intermediate gallery must not release the screenshot while the destination is still opening.
public struct WallpaperDemoScene: Sendable {
    enum Surface: CaseIterable, Sendable { case gallery, management, studio }

    let page: WallpaperDemoPage
    private let ready: @MainActor @Sendable () -> Void

    public init?(named name: String, ready: @escaping @MainActor @Sendable () -> Void) {
        guard let page = WallpaperDemoPage(rawValue: name) else { return nil }
        self.page = page
        self.ready = ready
    }

    var target: Surface {
        switch page {
        case .single, .pair, .wallpaper: .gallery
        case .manage, .pending: .management
        case .studio: .studio
        }
    }

    @MainActor func appeared(_ surface: Surface) {
        if surface == target { ready() }
    }
}

#if targetEnvironment(simulator)
private struct WallpaperDemoKey: EnvironmentKey {
    static let defaultValue: WallpaperDemoScene? = nil
}

extension EnvironmentValues {
    public var wallpaperDemoScene: WallpaperDemoScene? {
        get { self[WallpaperDemoKey.self] }
        set { self[WallpaperDemoKey.self] = newValue }
    }
}
#endif

/// Both screens see the same in-memory pictures. No album, cache or staged files are read or written.
@MainActor
struct WallpaperDemoAlbum {
    private(set) var entries: [WallpaperCacheEntry] = []
    private(set) var photos: [String: CGImage] = [:]
    private(set) var pending: [String: CGImage] = [:]

    init?(page: WallpaperDemoPage) async {
        if page == .single || page == .studio {
            guard let lake = try? await WallpaperImages().previews(WallpaperProject()).day else { return nil }
            add(lake, group: "Alpine", appearance: .light)
            return
        }
        let samples: [WallpaperPractice.Sample] = page == .pair ? [.ocean] : WallpaperPractice.Sample.allCases
        for sample in samples {
            for appearance in WallpaperAppearance.allCases {
                let art = PracticeArtwork(sample: sample, night: appearance == .dark)
                    .frame(width: 480, height: 270)
                guard let image = ImageRenderer(content: art).cgImage else { return nil }
                add(image, group: String(describing: sample).capitalized, appearance: appearance)
            }
        }
        if page == .pending {
            let days = entries.filter { $0.descriptor.appearance == .light }
            guard let first = days.min(by: { $0.id < $1.id }),
                let lake = try? await WallpaperImages().previews(WallpaperProject()).day
            else { return nil }
            pending[first.id] = lake
        }
    }

    private mutating func add(_ photo: CGImage, group: String, appearance: WallpaperAppearance) {
        let name = "demo-\(group)-\(appearance.rawValue)"
        photos[name] = photo
        entries.append(
            WallpaperCacheEntry(
                descriptor: .init(fileName: name, slotKey: group, appearance: appearance),
                fullPath: "", byteCount: 0, pixelSize: .init(width: photo.width, height: photo.height),
                isLocked: false, sha256: ""))
    }
}
#endif

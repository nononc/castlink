#if canImport(SwiftUI)
@testable import CarPlayWallpaperUI
import SwiftUI
import Testing

@MainActor
struct WallpaperTileLayoutTests {
    @Test func theSmallGlyphsReserveSeparateTargetsOnTheThumbnail() throws {
        for kind in [WallpaperTileGlyph.Kind.discard, .lock(false), .lock(true)] {
            let view = WallpaperTileGlyph(kind: kind)
            let image = try #require(ImageRenderer(content: view).cgImage)
            #expect(image.width == 44)
            #expect(image.height == 44)
            #expect(image.height * 2 < 102, "同一缩略图上下两个按钮不重叠")
        }
    }
}
#endif

#if canImport(ImageIO) && canImport(SwiftUI)
@testable import CarPlayWallpaperUI
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
import WallpaperEditing

@Suite("壁纸制作：真实图片编解码")
struct RenderingTests {
    @MainActor @Test func bothEntryIconsRenderWithoutTheirColoredBackgrounds() throws {
        // A missing SF Symbol still leaves a 40 pt colored tile on iOS 16.
        for icon in WallpaperGallery.EntryIcon.allCases {
            let symbol = Image(systemName: icon.rawValue).font(.system(size: 19, weight: .medium))
            let image = try #require(ImageRenderer(content: symbol).cgImage, "\(icon.rawValue)")
            #expect(image.width > 8 && image.height > 8)
        }
    }

    @MainActor @Test func helpFreesToolbarSpaceAtLargeSizesWithoutShrinkingItsTarget() throws {
        let help = WallpaperHelpButton(copy: StudioCopy(language: .chinese)) {}.buttonStyle(.plain)
        let large = help.environment(\.dynamicTypeSize, .accessibility1)
        let image = try #require(ImageRenderer(content: large).cgImage)
        #expect(image.width == 44)
        #expect(image.height >= 44)
    }

    @MainActor @Test func aSingleImageKeepsTheTwoEntryPointsWithoutAnExtraThumbnailRow() throws {
        let image = WallpaperGallery.Picture(photo: nil, size: .wide)
        let single = WallpaperGallery.Pair(id: "1", name: "Blue", day: image, night: nil)
        let other = WallpaperGallery.Pair(id: "2", name: "Lake", day: image, night: image)
        let six = (1...6).map {
            WallpaperGallery.Pair(id: "\($0)", name: "Group \($0)", day: image, night: image)
        }
        for language in [WallpaperLanguage.chinese, .english] {
            @MainActor func height(_ pairs: [WallpaperGallery.Pair], size: DynamicTypeSize = .large) throws
                -> Int
            {
                let content = WallpaperGallery(
                    pairs: pairs, recent: (1904, 672), copy: StudioCopy(language: language),
                    manual: .constant(nil), tool: .constant(nil), pending: 0, busy: false,
                    openManager: {}, openStudio: {}
                )
                .frame(width: 343)
                .environment(\.dynamicTypeSize, size)
                let rendered = try #require(ImageRenderer(content: content).cgImage)
                #expect(rendered.width == 343)
                return rendered.height
            }
            let basic = try height([single])
            let large = try height([single], size: .accessibility2)
            #expect(basic > 275 && basic < 500)
            #expect(try height([single, other]) > basic)
            #expect(try height([single, other], size: .accessibility2) > large)
            // macOS doesn't scale system fonts like iOS. The picker stacks at AX sizes on both.
            let picker = try height([other]) - basic
            let stackedPicker = try height([other], size: .accessibility2) - large
            #expect(picker >= 44 && stackedPicker > picker)
            for size in [DynamicTypeSize.large, .accessibility2] {
                let twoGroups = try height(Array(six.prefix(2)), size: size)
                #expect(try height(six, size: size) == twoGroups, "更多壁纸不能把两个入口一排一排往下挤")
            }
            #if os(iOS)
            #expect(large > basic)
            #endif
        }
    }

    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    @MainActor @Test func nativeSnapshotsUseCompleteAlbumsAndOnlyAcknowledgeTheirOwnScreen() async throws {
        for (page, count, target) in [
            (WallpaperDemoPage.single, 1, WallpaperDemoScene.Surface.gallery),
            (.pair, 2, .gallery), (.wallpaper, 12, .gallery), (.manage, 12, .management),
            (.pending, 12, .management), (.studio, 1, .studio),
        ] {
            let rendered = await WallpaperDemoAlbum(page: page)
            let album = try #require(rendered)
            #expect(album.entries.count == count && album.photos.count == count)
            #expect(album.pending.count == (page == .pending ? 1 : 0))
            #expect(album.pending.keys.allSatisfy { album.photos[$0] != nil })
            var ready = false
            let scene = try #require(WallpaperDemoScene(named: page.rawValue) { ready = true })
            for surface in WallpaperDemoScene.Surface.allCases where surface != target {
                scene.appeared(surface)
            }
            #expect(!ready, "不能把尚未弹出编辑器或进入管理页时的首页当作目标截图")
            scene.appeared(target)
            #expect(ready)
        }
    }
    #endif

    @MainActor @Test func theEntireVehicleScreenIncludingTheIconRailHasFourRoundedCorners() throws {
        let renderer = ImageRenderer(
            content: VehicleScreen(size: .panoramic, showsGuide: true) { Color.blue }
                .frame(width: 340, height: 120))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let context = try #require(
            CGContext(
                data: nil, width: 340, height: 120, bitsPerComponent: 8, bytesPerRow: 340 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 340, height: 120))
        let bytes = Data(bytes: try #require(context.data), count: 340 * 120 * 4)
        for row in [1, 118] {
            #expect(bytes[(row * 340 + 1) * 4 + 3] == 0)
            #expect(bytes[(row * 340 + 338) * 4 + 3] == 0)
            #expect(bytes[(row * 340 + 170) * 4 + 3] == 255)
        }
    }

    @Test func sampleMakesTwoRealFilesWithoutAccessToPhotos() async throws {
        let renderer = WallpaperImages()
        let project = WallpaperProject(size: .panoramic)
        let previews = try await renderer.previews(project)
        #expect(previews.day.width > 512)
        let files = try await renderer.export(project, looks: [.day, .night])
        #expect(files.map(\.name) == ["Wallpaper-Day.jpg", "Wallpaper-Night.jpg"])
        for file in files {
            let image = try decode(file.data)
            #expect(image.width == 1904 && image.height == 672)
        }
        #expect(files[0].data != files[1].data)
    }

    @Test func landscapePreservesTopAndBottomWhenPanningPortrait() async throws {
        let renderer = WallpaperImages()
        let input = try await renderer.importPhoto(twoStripes())
        var project = WallpaperProject()
        project.replacePhoto(input.jpeg, for: .day)
        project.setLinked(false)
        project.setNightShade(0)
        project.setFraming(Framing(y: 0), for: .day)
        project.setFraming(Framing(y: 1), for: .night)
        let files = try await renderer.export(project, looks: [.day, .night])
        let top = try color(files[0].data)
        let bottom = try color(files[1].data)
        #expect(top.red > 240 && top.blue < 15)
        #expect(bottom.blue > 240 && bottom.red < 15)
    }

    @Test func cameraOrientationIsAppliedOnceAndNoMetadataIsCopied() async throws {
        let photo = try await WallpaperImages().importPhoto(twoStripes(orientation: 6))
        #expect(photo.preview.width == 160 && photo.preview.height == 80)
        let source = try #require(CGImageSourceCreateWithData(photo.jpeg as CFData, nil))
        let fields = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        #expect(fields[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(fields[kCGImagePropertyOrientation as String] as? Int ?? 1 == 1)
    }

    @Test func unusablePhotoIsRejected() async {
        let renderer = WallpaperImages()
        await #expect(throws: (any Error).self) { try await renderer.importPhoto(Data([1, 2, 3])) }
    }

    @MainActor @Test func linkingPreviewsAndSavingAreIndependentOfTheReceiver() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DraftStore(directory: directory)
        let model = WallpaperViewModel(size: .wide, language: .chinese, store: store) { _ in }
        model.open()
        await model.work?.value
        #expect(model.previews != nil && !model.hasDraft)
        #expect(model.project.size == .wide)
        model.setLinked(false)
        model.look = .night
        let portrait = try twoStripes()
        model.importPhoto { portrait }
        await model.work?.value
        #expect(model.previews?.night.width == 80)
        #expect(model.project.artwork(.day).jpeg == nil)
        let before = model.project
        model.importPhoto { Data() }
        await model.work?.value
        #expect(model.project == before && model.failure != nil)
        #expect(try await store.load() == nil)
        model.save()
        await model.work?.value
        #expect(model.failure == nil && model.hasDraft)
        let reopened = WallpaperViewModel(size: .panoramic, language: .english, store: store) { _ in }
        reopened.open()
        await reopened.work?.value
        #expect(reopened.project == before)
        #expect(reopened.previews?.night.width == 80)
        reopened.setLinked(true)
        #expect(reopened.previews?.night.width == reopened.previews?.day.width)
        #expect(reopened.copy.title == "Wallpaper Studio")
    }

    @MainActor @Test func canceledExportAndPartialResultsAreNotSuccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = DraftStore(directory: directory)
        let model = WallpaperViewModel(size: nil, language: .chinese, store: store) { _ in }
        model.open()
        await model.work?.value
        model.showsGuide = true
        model.prepareExport([.day])
        await model.work?.value
        let day = try #require(model.documents.first)
        let plain = try await WallpaperImages().export(model.project, looks: [.day])
        #expect(day.data == plain.first?.data)
        #expect(model.notice == nil)
        model.completeExport(.failure(CocoaError(.userCancelled)))
        #expect(model.notice == nil && model.failure == nil && model.documents.isEmpty)
        model.prepareExport([.day, .night])
        await model.work?.value
        model.completeExport(.success([directory.appendingPathComponent(day.name)]))
        #expect(model.failure == model.copy.exportError && model.notice == nil)
        #expect(try await store.load() == nil)
    }

    @MainActor @Test func previewingAnotherVehicleDoesNotRewriteASavedDraftOrItsJPEG() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DraftStore(directory: directory)
        var saved = WallpaperProject(size: .wide)
        saved.setFraming(Framing(x: 0.4, y: 0.6, zoom: 1.8), for: .day)
        try await store.save(saved)
        let model = WallpaperViewModel(size: .panoramic, language: .chinese, store: store) { _ in }
        model.open()
        await model.work?.value
        #expect(model.preview.active.source == .recent)
        #expect(model.preview.active.size == .panoramic)
        #expect(model.preview.comparison?.size == .wide)
        model.recentDisplay = nil
        #expect(model.preview.active.source == .original)
        #expect(model.preview.active.size == .wide)
        model.recentDisplay = CanvasSize(width: 1920, height: 720)
        #expect(model.preview.active.size.ratioLabel == "8:3")
        model.previewOverride = .standard
        model.recentDisplay = .panoramic
        #expect(model.preview.active.size == .standard)
        #expect(model.preview.comparison?.size == .panoramic)
        #expect(model.project == saved)
        model.prepareExport([.day])
        await model.work?.value
        let document = try #require(model.documents.first)
        let image = try decode(document.data)
        #expect(image.width == saved.size.width && image.height == saved.size.height)
        #expect(try await store.load() == saved)
    }

    @MainActor @Test func tallDisplayCanBePreviewedWithoutBecomingAnInvalidDraftSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tall = try #require(CanvasSize.slotCanvas(width: 720, height: 1280))
        let model = WallpaperViewModel(
            size: tall, language: .english, store: DraftStore(directory: directory)
        ) { _ in }
        model.open()
        await model.work?.value
        #expect(model.preview.active.size == tall)
        #expect(model.project.size == .standard)
        #expect(model.suggestedSize == nil)
    }

    @MainActor @Test func damagedDraftIsNotReplacedWhenOpened() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DraftStore(directory: directory)
        var damaged = WallpaperProject()
        damaged.replacePhoto(Data([0xff, 0x02, 0x3f]), for: .day)
        try await store.save(damaged)
        let model = WallpaperViewModel(size: .wide, language: .chinese, store: store) { _ in }
        model.open()
        await model.work?.value
        #expect(model.unreadableDraft && model.usingSample && model.previews != nil)
        #expect(try await store.load() == damaged)
        model.clear()
        await model.work?.value
        #expect(!model.hasDraft && !model.unreadableDraft)
        #expect(try await store.load() == nil)
    }

    private func twoStripes(orientation: Int = 1) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: 80, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 80, width: 80, height: 80))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let output = try #require(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let fields: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45.0],
        ]
        CGImageDestinationAddImage(output, image, fields as CFDictionary)
        try #require(CGImageDestinationFinalize(output))
        return data as Data
    }

    private func decode(_ data: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func color(_ data: Data) throws -> (red: UInt8, blue: UInt8) {
        let context = try #require(
            CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(try decode(data), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
        return (bytes[0], bytes[2])
    }
}
#endif

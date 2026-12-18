import Foundation
import Testing
import WallpaperEditing

#if canImport(CoreGraphics)
import CoreGraphics
#endif

@Suite("壁纸制作：无车机、无宿主、无相册也能工作")
struct EditingTests {
    @Test func withoutReceiver() {
        let project = WallpaperProject()
        #expect(project.size == .standard)
        #expect(project.linked)
        #expect(project.artwork(.day).jpeg == nil)
        #expect(project.artwork(.night) == project.artwork(.day))
        #expect(project.shade(.day) == 0)
        #expect(project.shade(.night) > 0)
    }

    @Test func receiverSizeIsAnOptionalSuggestion() {
        let known = CanvasSize(width: 1904, height: 672)
        #expect(known == .panoramic)
        #expect(CanvasSize.options(including: known) == CanvasSize.presets)
        let unusual = CanvasSize(width: 1456, height: 608)
        #expect(CanvasSize.options(including: unusual).first == unusual)
        #expect(CanvasSize.options(including: nil) == CanvasSize.presets)
        #expect(CanvasSize(width: 0, height: 720) == nil)
        #expect(CanvasSize(width: 320, height: 512) == nil)
        #expect(CanvasSize(width: 4096, height: 240) == nil)
        #expect(CanvasSize(width: .max, height: .max) == nil)
    }

    @Test func portraitCoversTheWholeCanvas() {
        let source = CGSize(width: 1080, height: 1920)
        let crop = Framing()
        let rect = crop.window(source: source, canvas: .standard)
        #expect(rect == CGRect(x: 0, y: 656.25, width: 1080, height: 607.5))
        let dragged = crop.moved(x: 2, y: -10, source: source, canvas: .standard)
        let bottom = dragged.window(source: source, canvas: .standard)
        #expect(bottom.maxY == source.height)
        #expect(bottom.minX == 0)
        let nudged = dragged.moved(x: 0, y: 0.1, source: source, canvas: .standard)
        #expect(abs(nudged.window(source: source, canvas: .standard).maxY - 1859.25) < 0.001)
    }

    @Test func previewAndExportUseTheSameWindow() {
        let source = CGSize(width: 2560, height: 1440)
        let original = Framing(zoom: 2)
        let dragged = original.moved(x: 0.25, y: -0.1, source: source, canvas: .standard)
        let rect = dragged.window(source: source, canvas: .standard)
        #expect(rect.minX == 320 && abs(rect.minY - 432) < 0.0001)
        #expect(rect.size == CGSize(width: 1280, height: 720))
        let preview = dragged.window(source: CGSize(width: 640, height: 360), canvas: .standard)
        #expect(preview.origin.x * 4 == rect.minX)
        #expect(preview.maxY * 4 == rect.maxY)
        #expect(preview.width * 4 == rect.width)
        let placed = dragged.placement(
            source: source, canvas: .standard, viewport: CGSize(width: 320, height: 180))
        #expect(placed.minX == -80 && abs(placed.minY + 108) < 0.0001)
        #expect(placed.size == CGSize(width: 640, height: 360))
    }

    @Test func zoomLimitsAndCanvasChangesNeverExposeEmptyPixels() {
        let sources = [CGSize(width: 8000, height: 512), CGSize(width: 900, height: 2800)]
        for source in sources {
            for zoom in [-1.0, 1, 1.17, 5, 100, .infinity, .nan] {
                for size in CanvasSize.presets {
                    let framing = Framing(x: -2, y: 8, zoom: zoom)
                    #expect((1...5).contains(framing.zoom))
                    let rect = framing.window(source: source, canvas: size)
                    #expect(rect.minX >= -0.0001 && rect.maxX <= source.width + 0.0001)
                    #expect(rect.minY >= -0.0001 && rect.maxY <= source.height + 0.0001)
                    #expect(abs(rect.width / rect.height - size.aspect) < 0.0001)
                }
            }
        }
    }

    @Test func linkingAndDetachingHaveExplicitSemantics() {
        var project = WallpaperProject()
        project.replacePhoto(Data([1]), for: .day)
        project.setFraming(Framing(zoom: 2), for: .night)
        #expect(project.artwork(.day).framing.zoom == 2)
        project.setLinked(false)
        #expect(project.artwork(.day) == project.artwork(.night))
        project.replacePhoto(Data([2]), for: .night)
        #expect(project.artwork(.day).jpeg == Data([1]))
        #expect(project.artwork(.night).jpeg == Data([2]))
        #expect(project.artwork(.night).framing == Framing())
        #expect(project.artwork(.day).framing.zoom == 2)
        project.setNightShade(0.58)
        project.setLinked(true)
        #expect(project.artwork(.night) == project.artwork(.day))
        #expect(project.shade(.night) == 0.58)
        #expect(project.shade(.day) == 0)
    }

    @Test func laterPhotoWinsEvenWhenAnEarlierTaskFinishesLast() throws {
        var jobs = EditorJobs()
        let a = jobs.begin(.importing)
        let b = jobs.begin(.importing)
        let first = try #require(a)
        let second = try #require(b)
        let stale = jobs.finish(first)
        #expect(!stale)
        #expect(jobs.current == .importing)
        #expect(jobs.begin(.exporting) == nil)
        let accepted = jobs.finish(second)
        #expect(accepted)
        #expect(jobs.current == nil)
        let repeats = [jobs.finish(first), jobs.finish(second)]
        #expect(repeats == [false, false])
    }

    @Test func exclusiveWorkAndCancellation() throws {
        var jobs = EditorJobs()
        for operation in [EditorJobs.Operation.opening, .saving, .exporting, .clearing] {
            let token = jobs.begin(operation)
            let ticket = try #require(token)
            #expect(jobs.begin(.importing) == nil)
            #expect(jobs.begin(operation) == nil)
            jobs.cancel()
            let stale = jobs.finish(ticket)
            #expect(!stale)
            #expect(jobs.current == nil)
        }
    }

    @Test func bothLooksSurviveReopeningAsOneDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DraftStore(directory: directory)
        #expect(try await store.load() == nil)
        var project = WallpaperProject(size: .panoramic)
        project.replacePhoto(Data([1, 2, 3]), for: .day)
        project.setLinked(false)
        project.setFraming(Framing(x: 0.1, y: 0.6, zoom: 3.7), for: .night)
        project.replacePhoto(Data([4, 5, 6]), for: .day)
        try await store.save(project)
        let other = DraftStore(directory: directory)
        #expect(try await other.load() == project)
        try await other.clear()
        #expect(try await store.load() == nil)
    }

    @Test func failedSaveDoesNotDamageThePreviousPair() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DraftStore(directory: directory)
        let previous = WallpaperProject(size: .standard)
        try await store.save(previous)
        var broken = previous
        broken.setLinked(false)
        broken.replacePhoto(Data(), for: .night)
        await #expect(throws: (any Error).self) { try await store.save(broken) }
        #expect(try await store.load() == previous)
    }
}

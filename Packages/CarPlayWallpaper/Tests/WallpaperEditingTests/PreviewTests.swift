import Foundation
import Testing
import WallpaperEditing

@Suite("车载壁纸：预览画幅与文件尺寸分离")
struct PreviewTests {
    @Test func recentVehicleWinsEvenWhenAnOriginalExists() {
        let preview = WallpaperPreview(recent: (1920, 720), original: .standard)
        #expect(preview.active.source == .recent)
        #expect(preview.active.size.label == "1920 × 720")
        #expect(preview.active.size.ratioLabel == "8:3")
        #expect(preview.comparison?.source == .original)
        #expect(preview.comparison?.size == .standard)
    }

    @Test func absenceAndInvalidReadingsFallBackInOrder() throws {
        let portrait = try #require(CanvasSize.slotCanvas(width: 800, height: 1280))
        for recent in [(0, 720), (1920, -1), (Int.max, 800), (1200, 16385)] {
            let preview = WallpaperPreview(recent: recent, original: portrait)
            #expect(preview.active.source == .original)
            #expect(preview.active.size == portrait)
            #expect(preview.comparison == nil)
        }
        let empty = WallpaperPreview()
        #expect(empty.active.source == .standard)
        #expect(empty.active.size == .standard)
        #expect(empty.active.size.ratioLabel == "16:9")
    }

    @Test func receiverIsNotRestrictedByTheJPEGExportLimits() {
        let preview = WallpaperPreview(recent: (3840, 720), original: .wide)
        #expect(preview.active.size.ratioLabel == "16:3")
        #expect(preview.active.source == .recent)
        #expect(CanvasSize(width: 3840, height: 720) == nil)
    }

    @Test func sameAspectDoesNotOfferAMeaninglessComparison() {
        let preview = WallpaperPreview(recent: (1280, 720), original: .standard)
        #expect(preview.active.source == .recent)
        #expect(preview.active.size.width == 1280)
        #expect(preview.comparison == nil)
        #expect(WallpaperPreview.presets.map(\.ratioLabel) == ["16:9", "2:1", "17:6"])
        #expect(CanvasSize.presets.contains { $0.width == 1280 })
    }

    @Test func uncommonRatiosStayExactInsteadOfRoundingToAnotherPreset() {
        let almostWide = WallpaperPreview(recent: (4095, 2048), original: .wide)
        #expect(almostWide.active.size.ratioLabel == "4095:2048")
        #expect(almostWide.comparison?.size.ratioLabel == "2:1")
        #expect(WallpaperPreview(recent: (1024, 600)).active.size.ratioLabel == "128:75")
        #expect(WallpaperPreview(recent: (600, 1024)).active.size.ratioLabel == "75:128")
    }

    @Test func tryingSizesIsReversibleAndPreservesTheSource() {
        let preview = WallpaperPreview(recent: (1920, 720), original: .standard)
        var picker = preview
        picker.manual = .wide
        #expect(picker.active.source == .manual)
        #expect(picker.active.size == .wide)
        #expect(picker.comparison == preview.automatic)
        #expect(preview.active.source == .recent)
        picker.manual = CanvasSize.custom(width: " 1280 ", height: "800")
        #expect(picker.active.size.ratioLabel == "8:5")
        picker.manual = nil
        #expect(picker == preview)
        #expect(picker.active.source == .recent)
        #expect(picker.comparison?.source == .original)
    }

    @Test func manualDimensionsMustBeValidBeforeConfirmation() {
        for pair in [
            ("", "720"), ("0", "720"), ("1280.5", "800"), ("1280", "239"),
            ("800", "1280"), ("4097", "1080"), ("3000", "300"),
        ] {
            #expect(CanvasSize.custom(width: pair.0, height: pair.1) == nil)
        }
        #expect(CanvasSize.custom(width: "1920", height: "720")?.ratioLabel == "8:3")
    }

    @Test func dragAndPinchUseTheDisplayedWindowAndIgnoreEmptyLayout() {
        let image = CGSize(width: 1920, height: 1080)
        let preview = WallpaperPreview(recent: (1920, 720), original: .standard)
        let original = Framing()
        let movement = CGSize(width: 0, height: 45)
        let crop = original.adjusted(
            drag: movement, magnification: 2, viewport: CGSize(width: 480, height: 180),
            source: image, canvas: preview.active.size)
        #expect(crop.zoom == 2)
        #expect(abs(crop.window(source: image, canvas: preview.active.size).midY - 450) < 0.001)
        #expect(
            crop.adjusted(
                drag: movement, magnification: 5, viewport: .zero, source: image, canvas: .wide) == crop)
    }

    @Test func carPreviewCannotPanPixelsThatAreFixedInTheExport() {
        let photo = CGSize(width: 1920, height: 1080)
        let car = WallpaperPreview(recent: (1920, 720)).active.size
        for dy in [-45.0, 0, 45] {
            let result = Framing().adjusted(
                drag: CGSize(width: 0, height: dy), magnification: 1,
                viewport: CGSize(width: 480, height: 180), source: photo, canvas: car, through: .standard)
            #expect(result == Framing())
            #expect(
                result.window(source: photo, canvas: car, through: .standard)
                    == CGRect(x: 0, y: 180, width: 1920, height: 720))
        }
    }

    @Test func zoomedMovementIsMeasuredOnScreenButClampedInTheFile() {
        let photo = CGSize(width: 1920, height: 1080)
        let car = WallpaperPreview(recent: (1920, 720)).active.size
        let viewport = CGSize(width: 480, height: 180)
        let crop = Framing().adjusted(
            drag: CGSize(width: 0, height: 45), magnification: 2, viewport: viewport,
            source: photo, canvas: car, through: .standard)
        #expect(
            crop.window(source: photo, canvas: .standard) == CGRect(x: 480, y: 180, width: 960, height: 540))
        #expect(
            crop.window(source: photo, canvas: car, through: .standard)
                == CGRect(x: 480, y: 270, width: 960, height: 360))
        let atEdge = crop.moved(x: 0, y: 100, source: photo, canvas: car, through: .standard)
        let back = atEdge.moved(x: 0, y: -0.1, source: photo, canvas: car, through: .standard)
        #expect(atEdge.window(source: photo, canvas: .standard).minY == 0)
        #expect(abs(back.window(source: photo, canvas: .standard).minY - 36) < 0.001)
    }

    @Test func previewEqualsAspectFillOfTheExportForDifferentSourceShapes() throws {
        let vertical = try #require(CanvasSize.slotCanvas(width: 720, height: 1280))
        for photo in [CGSize(width: 4000, height: 500), CGSize(width: 700, height: 1200)] {
            for display in [vertical, .standard, .panoramic] {
                let crop = Framing(x: 0.94, y: 0.22, zoom: 1.6)
                let output = crop.window(source: photo, canvas: .wide)
                let visible = crop.window(source: photo, canvas: display, through: .wide)
                let viewport = CGSize(width: display.width, height: display.height)
                let placement = crop.placement(
                    source: photo, canvas: display, viewport: viewport, through: .wide)
                #expect(abs(visible.midX - output.midX) < 0.001)
                #expect(abs(visible.midY - output.midY) < 0.001)
                #expect(visible.width <= output.width + 0.001 && visible.height <= output.height + 0.001)
                #expect(abs(visible.width / visible.height - display.aspect) < 0.001)
                #expect(abs(placement.minX + visible.minX * viewport.width / visible.width) < 0.001)
                #expect(abs(placement.minY + visible.minY * viewport.height / visible.height) < 0.001)
            }
        }
    }
}

@Suite("壁纸帮助：独立示例练习")
struct PracticeTests {
    @Test func eachShortcutOpensTheRelevantStep() {
        let start = WallpaperPractice(entry: .tour, preview: WallpaperPreview())
        #expect(start.step == .choose)
        #expect(start.look == .day)
        #expect(!start.showsIcons)
        #expect(WallpaperPractice.Sample.allCases.count == 6)
        let icons = WallpaperPractice(entry: .icons, preview: WallpaperPreview())
        #expect(icons.step == .adjust && icons.showsIcons)
        let dim = WallpaperPractice(entry: .brightness, preview: WallpaperPreview())
        #expect(dim.step == .review)
    }

    @Test func navigationAndHelpPreserveEditsButNeverMutateTheCaller() {
        let original = WallpaperPreview(recent: (1920, 720), original: .standard)
        var practice = WallpaperPractice(entry: .tour, preview: original)
        practice.sample = .coral
        practice.look = .night
        practice.advance()
        #expect(practice.step == .adjust)
        practice.framing = Framing(x: 0.3, y: 0.7, zoom: 2.5)
        practice.preview.manual = .panoramic
        practice.advance()
        #expect(practice.step == .review)
        practice.brightness = 0.52
        practice.back()
        #expect(practice.step == .adjust)
        #expect(practice.framing == Framing(x: 0.3, y: 0.7, zoom: 2.5))
        practice.back()
        #expect(practice.sample == .coral && practice.look == .night)
        #expect(practice.preview.active.size == .panoramic)
        #expect(original.active.source == .recent)
        #expect(WallpaperPractice(entry: .tour, preview: original).preview == original)
    }

    @Test func brightnessOnlyChangesTheNightAndResetOnlyChangesTheCrop() {
        var practice = WallpaperPractice(entry: .icons, preview: WallpaperPreview())
        practice.brightness = 0.5
        #expect(practice.shade(.day) == 0)
        #expect(practice.shade(.night) == 0.5)
        practice.framing = Framing(x: 0.1, y: 0.2, zoom: 3)
        practice.resetCrop()
        #expect(practice.framing.zoom == 1)
        #expect(practice.showsIcons)
        #expect(practice.brightness == 0.5)
    }

    @Test func movingBrightnessLeftDimsBothEditorAndPracticeByTheSameAmount() {
        var practice = WallpaperPractice(entry: .brightness, preview: WallpaperPreview())
        var project = WallpaperProject()
        for brightness in [1.0, 0.75, 0.42, NightBrightness.range.lowerBound] {
            practice.brightness = brightness
            project.setNightShade(NightBrightness.shade(for: brightness))
            #expect(practice.shade(.night) == project.shade(.night))
            #expect(abs(NightBrightness.value(forShade: project.shade(.night)) - brightness) < 0.0001)
            #expect(project.shade(.day) == 0)
        }
        #expect(NightBrightness.shade(for: 1) == 0)
        #expect(NightBrightness.shade(for: 0) == WallpaperProject.maxShade)
    }
}

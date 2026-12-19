import Foundation
import Testing
import WallpaperEditing

@testable import CarPlayWallpaperUI

@Suite("壁纸制作：预览、导出与帮助的展示约定")
struct StudioPresentationTests {
    @Test func labelsDistinguishTheCarFromTheExport() {
        let zh = StudioCopy(language: .chinese)
        let en = StudioCopy(language: .english)
        #expect(zh.recent == "最近车机")
        #expect(zh.dimensions == "导出尺寸")
        #expect(zh.overlay == "预览车机图标")
        #expect(en.recent == "Last vehicle")
        #expect(en.dimensions == "Export size")
    }

    @Test func comparisonIsOnlyForInspectionAndCustomInputCanBeCleared() {
        let preview = WallpaperPreview(recent: (1920, 720), original: .standard)
        var picker = PreviewPickerState(preview)
        #expect(picker.displayed == preview.active)
        picker.comparing = true
        #expect(picker.displayed?.source == .original)
        #expect(picker.proposal?.manual == nil)
        picker.mode = .preset(.panoramic)
        #expect(!picker.comparing)
        #expect(picker.displayed?.size == .panoramic)
        #expect(picker.proposal?.comparison == preview.automatic)
        picker.mode = .custom
        picker.width = "1280"
        picker.height = ""
        #expect(picker.proposal == nil)
        #expect(picker.displayed == nil)
        picker.height = "800"
        #expect(picker.proposal?.active.size.ratioLabel == "8:5")
        picker.mode = .automatic
        #expect(picker.proposal == preview)
    }

    @Test func reopeningManualPreviewKeepsItsChoiceEvenAtTheSameRatio() {
        let manual = CanvasSize(width: 1280, height: 480)
        let preview = WallpaperPreview(recent: (1920, 720), original: .standard, manual: manual)
        let picker = PreviewPickerState(preview)
        #expect(picker.mode == .custom)
        #expect(picker.width == "1280" && picker.height == "480")
        #expect(picker.proposal?.active.source == .manual)
        #expect(picker.proposal?.comparison?.source == .original)
    }

    @Test func confirmNamesTheChosenRatioNotTheTemporaryReference() {
        let copy = StudioCopy(language: .chinese)
        var picker = PreviewPickerState(WallpaperPreview(recent: (1920, 720), original: .standard))
        picker.comparing = true
        #expect(picker.displayed?.source == .original)
        #expect(copy.confirmRatio(picker.proposal?.active) == "按最近车机预览")
        picker.mode = .preset(.panoramic)
        picker.comparing = true
        #expect(picker.displayed?.source == .recent)
        #expect(copy.confirmRatio(picker.proposal?.active) == "按 17:6 预览")
    }

    @Test func wallpaperHelpStaysOnTopicAndRoutesDirectlyToPractice() {
        #expect(WallpaperQuestion.allCases.count == 4)
        #expect(WallpaperQuestion.ratio.destination == .ratio)
        #expect(WallpaperQuestion.icons.destination == .practice(.icons))
        #expect(WallpaperQuestion.brightness.destination == .practice(.brightness))
        #expect(WallpaperQuestion.original.destination == nil)
        let zh = StudioCopy(language: .chinese)
        let en = StudioCopy(language: .english)
        #expect(zh.answer(.ratio).contains("最近车机"))
        #expect(en.answer(.ratio).contains("last vehicle"))
        #expect(zh.answer(.original).contains("原图"))
        for topic in WallpaperQuestion.allCases {
            #expect(zh.question(topic) != en.question(topic))
            #expect(zh.answer(topic) != en.answer(topic))
        }
    }

    @Test func aSecondHelpVisitReturnsToTheExistingPractice() {
        let preview = WallpaperPreview(recent: (1920, 720), original: .standard)
        var flow = WallpaperHelpFlow(root: .help, preview: preview)
        flow.open(.guide)
        flow.open(.practice(.tour))
        flow.practice.advance()
        flow.practice.framing = Framing(x: 0.3, y: 0.4, zoom: 2)
        flow.open(.help)
        flow.open(.practice(.brightness))
        #expect(flow.path == [.guide, .practice(.tour)])
        #expect(flow.practice.step == .review)
        #expect(flow.practice.framing.zoom == 2)
        flow.open(.ratio)
        flow.applyPreview(.panoramic)
        #expect(flow.path == [.guide, .practice(.tour)])
        #expect(flow.practice.preview.manual == .panoramic)
        #expect(flow.preview == preview)
    }

    @Test func onlyExplicitConfirmationChangesTheMainPreview() {
        let preview = WallpaperPreview(recent: (1920, 720))
        var flow = WallpaperHelpFlow(root: .help, preview: preview)
        flow.open(.ratio)
        flow.path.removeLast()
        #expect(flow.preview == preview)
        flow.open(.ratio)
        flow.applyPreview(.wide)
        #expect(flow.preview.manual == .wide)
        flow.applyPreview(nil)
        #expect(flow.preview.active.source == .recent)
    }

    @Test func aLiveSizeChangeUpdatesOpenAutomaticPickersButNotManualInput() {
        let old = WallpaperPreview(recent: (1920, 720), original: .standard)
        let new = WallpaperPreview(recent: (1920, 960), original: .standard)
        var picker = PreviewPickerState(old)
        picker.comparing = true
        picker.refresh(new)
        #expect(picker.displayed == new.automatic)
        #expect(picker.width == "1920" && picker.height == "960")
        picker.mode = .custom
        picker.width = "1280"
        picker.height = ""
        picker.refresh(old)
        #expect(picker.proposal == nil)
        picker.height = "800"
        #expect(picker.proposal?.active.size.ratioLabel == "8:5")
        #expect(picker.proposal?.comparison == old.automatic)
        picker.mode = .automatic
        picker.refresh(WallpaperPreview(original: .wide))
        #expect(picker.displayed?.source == .original)
        picker.refresh(WallpaperPreview())
        #expect(picker.displayed?.source == .standard)
    }

    @Test func changesReachNestedHelpWithoutDiscardingPracticeOrOverridingManualChoices() {
        var flow = WallpaperHelpFlow(root: .practice(.icons), preview: WallpaperPreview(recent: (1920, 720)))
        flow.practice.framing = Framing(y: 0.6, zoom: 2.5)
        flow.open(.help)
        flow.open(.ratio)
        flow.refresh(WallpaperPreview(recent: (1920, 960)))
        #expect(flow.practice.preview.active.size == .wide)
        #expect(flow.path == [.help, .ratio])
        flow.applyPreview(.panoramic)
        flow.refresh(WallpaperPreview(recent: (1280, 720)))
        #expect(flow.preview.active.size.label == "1280 × 720")
        #expect(flow.practice.preview.active.size == .panoramic)
        #expect(flow.practice.preview.comparison == flow.preview.active)
        #expect(flow.practice.framing == Framing(y: 0.6, zoom: 2.5))
        #expect(flow.practice.showsIcons)
    }

    @Test func galleryExplainsThatTheStudioIsAnIndependentDraft() {
        let zh = StudioCopy(language: .chinese)
        let en = StudioCopy(language: .english)
        #expect(zh.manage == "管理壁纸")
        #expect(zh.create == "制作与导出")
        #expect(zh.managementSummary(count: 1, pending: 0) == "1 张壁纸")
        #expect(zh.managementSummary(count: 2, pending: 1) == "1 张修改待应用")
        #expect(en.managementSummary(count: 1, pending: 0) == "1 wallpaper")
        #expect(en.managementSummary(count: 8, pending: 2) == "2 pending changes")
        #expect(zh.previewOnly.contains("仅预览"))
        #expect(zh.editOffline.contains("独立"))
        #expect(en.editOffline == "Photo editor")
        #expect(zh.draftHint == "从本机草稿或示例开始")
        #expect(en.draftHint == "Start from a draft or sample")
        #expect(zh.scope.contains("不会更改系统壁纸"))
        #expect(en.scope.contains("does not change"))
    }

    @Test func theSingleDayScreenDoesNotRepeatTheImageOrShowEmptyActions() {
        let single = WallpaperSections(variants: [(true, false)], pending: 0)
        #expect(single.count == 1)
        #expect(!single.showsThumbnails)
        #expect(!single.showsFilter)
        #expect(!single.showsBatch)
        #expect(!single.showsApplyBar)
        #expect(single.effectiveFilter(.dark) == .all, "刷新后不能用旧筛选藏起唯一一张")
        let night = WallpaperSections(variants: [(false, true)], pending: 1)
        #expect(night.effectiveFilter(.light) == .all)
        #expect(night.showsApplyBar)
        let empty = WallpaperSections(variants: [], pending: 1)
        #expect(!empty.showsApplyBar && !empty.showsThumbnails && !empty.showsFilter)
    }

    @Test func groupsAndDayNightChoicesAreIndependent() {
        let pair = WallpaperSections(variants: [(true, true)], pending: 0)
        #expect(!pair.showsThumbnails && pair.showsFilter && pair.showsBatch)
        #expect(pair.effectiveFilter(.dark) == .dark)
        let days = WallpaperSections(variants: [(true, false), (true, false)], pending: 1)
        #expect(days.showsThumbnails && !days.showsFilter && days.showsBatch && days.showsApplyBar)
        let mixed = WallpaperSections(variants: [(false, true), (true, true), (true, false)], pending: 0)
        #expect(mixed.count == 4)
        #expect(mixed.showsThumbnails && mixed.showsFilter)
        #expect(!mixed.includes(day: true, night: false, filter: .dark))
        #expect(!mixed.includes(day: false, night: true, filter: .light))
        #expect(mixed.includes(day: false, night: true, filter: .all))
        #expect(mixed.includes(day: true, night: true, filter: .light))
    }

    @Test func selectingBothLooksNeverDimsTheDayPreview() {
        let day = CropAppearance.Variant(look: .day, size: .standard)
        let night = CropAppearance.Variant(look: .night, size: .wide)
        for primary in [day, night] {
            let other = primary.look == .day ? night : day
            let light = CropAppearance(
                primary: primary, counterpart: other, selected: .day, hasPhoto: true, nightDimming: 0.52)
            let dark = CropAppearance(
                primary: primary, counterpart: other, selected: .night, hasPhoto: true, nightDimming: 0.52)
            #expect(light.canSwitch && dark.canSwitch)
            #expect(light.look == .day && light.shade == 0)
            #expect(dark.look == .night && dark.shade == 0.52)
            #expect(light.output == .standard)
            #expect(dark.output == .wide)
        }
    }

    @Test func aLoneVariantDoesNotOfferAnImaginaryCounterpart() {
        for look in WallpaperLook.allCases {
            let only = CropAppearance.Variant(look: look, size: .panoramic)
            for missing in [nil, only] {
                let crop = CropAppearance(
                    primary: only, counterpart: missing, selected: look == .day ? .night : .day,
                    hasPhoto: true, nightDimming: 0.3)
                #expect(!crop.canSwitch)
                #expect(crop.look == look)
                #expect(crop.output == .panoramic)
                #expect(crop.shade == (look == .night ? 0.3 : 0))
            }
        }
    }

    @Test func readOnlyThumbnailsAndPendingImportsDoNotEnableCropControls() {
        let night = CropAppearance.Variant(look: .night, size: .panoramic)
        let day = CropAppearance.Variant(look: .day, size: .standard)
        let thumbnail = CropAppearance(
            primary: night, counterpart: day, selected: .day, hasPhoto: false, nightDimming: 0.6)
        #expect(!thumbnail.canEdit && !thumbnail.canSwitch)
        #expect(thumbnail.look == .night && thumbnail.output == .panoramic)
        #expect(thumbnail.shade == 0)
        let loading = CropAppearance(
            primary: night, counterpart: day, selected: .night, hasPhoto: true, importing: true,
            nightDimming: 0.6)
        #expect(!loading.canEdit)
        let ready = CropAppearance(
            primary: night, counterpart: day, selected: .night, hasPhoto: true, nightDimming: 0.6)
        #expect(ready.canEdit && ready.canSwitch && ready.shade == 0.6)
    }

    @Test func switchingToAnUnknownSizeDoesNotBorrowTheDaySize() {
        let crop = CropAppearance(
            primary: .init(look: .day, size: .wide), counterpart: .init(look: .night, size: nil),
            selected: .night, hasPhoto: true, nightDimming: 0.6)
        #expect(crop.canSwitch && crop.output == nil)
        #expect(WallpaperPreview(original: crop.output).active.source == .standard)
    }

    @Test func ratioPanelUsesTheCurrentPracticeStepNotTheLastAppearanceSwitch() {
        var flow = WallpaperHelpFlow(root: .practice(.tour), preview: WallpaperPreview())
        flow.practice.sample = .coral
        flow.practice.look = .night
        let outside = RatioArtwork.photo("user", framing: Framing(), shade: 0.2, output: .wide)
        let chosen = flow.artwork(outside: outside, sample: "lake")
        #expect(chosen == .pattern(.coral, .night))
        flow.practice.advance()
        flow.practice.framing = Framing(x: 0.7, y: 0.4, zoom: 3)
        let crop = flow.artwork(outside: outside, sample: "lake")
        #expect(crop == .photo("lake", framing: flow.practice.framing, shade: 0, output: .standard))
        flow.practice.advance()
        flow.practice.brightness = 0.5
        let review = flow.artwork(outside: outside, sample: "lake")
        #expect(review == .photo("lake", framing: flow.practice.framing, shade: 0.5, output: .standard))
    }

    @Test func changingPracticePreviewNeverChangesTheSimulatedFile() {
        var flow = WallpaperHelpFlow(
            root: .practice(.icons), preview: WallpaperPreview(recent: (1904, 672), original: .wide))
        let before = flow.artwork(outside: .unavailable, sample: "lake")
        flow.applyPreview(.standard)
        let after = flow.artwork(outside: .unavailable, sample: "lake")
        #expect(before == .photo("lake", framing: flow.practice.framing, shade: 0, output: .wide))
        #expect(after == before)
        #expect(flow.practice.preview.active.size == .standard)
        #expect(flow.preview.active.size == .panoramic)
    }

    @Test func resetPracticeHasTheSamePanLimitsAsTheEditorOnAPanoramicCar() {
        let preview = WallpaperPreview(recent: (1904, 672), original: .standard)
        var flow = WallpaperHelpFlow(root: .practice(.icons), preview: preview)
        flow.practice.resetCrop()
        guard case .photo(_, let framing, _, let output) = flow.artwork(outside: .unavailable, sample: "lake")
        else { Issue.record("Expected the sample photo"); return }
        let source = CGSize(width: 1280, height: 720)
        for scale in [1.0, 2] {
            for y in [-30.0, 0, 30] {
                let dragged = framing.adjusted(
                    drag: CGSize(width: 0, height: y), magnification: scale,
                    viewport: CGSize(width: 340, height: 120), source: source, canvas: .panoramic,
                    through: output)
                let editor = framing.adjusted(
                    drag: CGSize(width: 0, height: y), magnification: scale,
                    viewport: CGSize(width: 340, height: 120), source: source, canvas: .panoramic,
                    through: .standard)
                #expect(
                    dragged.window(source: source, canvas: .panoramic, through: output)
                        == editor.window(source: source, canvas: .panoramic, through: .standard))
            }
        }
    }

    @Test func aMissingThumbnailDoesNotSilentlyBecomeThePracticePhoto() {
        let flow = WallpaperHelpFlow(root: .ratio, preview: WallpaperPreview())
        let outside = RatioArtwork.photo("active", framing: Framing(zoom: 2), shade: 0, output: .standard)
        #expect(flow.artwork(outside: outside, sample: "lake") == outside)
        #expect(flow.artwork(outside: .unavailable, sample: "lake") == .unavailable)
        #expect(flow.artwork(outside: .pattern(.ocean, .day), sample: "lake") == .pattern(.ocean, .day))
    }
}

import Foundation
import WallpaperEditing

/// 由宿主传入设置页当前的语言，独立使用时按系统偏好选取。
public enum WallpaperLanguage: Sendable {
    case chinese, english

    public static var preferred: Self {
        for code in Bundle.main.preferredLocalizations + Locale.preferredLanguages {
            if code.hasPrefix("zh") { return .chinese }
            if code.hasPrefix("en") { return .english }
        }
        return .english
    }
}

public enum WallpaperEvent: String, Sendable {
    case draftSaved, draftCleared, exported, importFailed, exportFailed
}

struct StudioCopy: Sendable {
    let language: WallpaperLanguage

    private func text(_ zh: String, _ en: String) -> String {
        language == .chinese ? zh : en
    }

    var title: String { text("车载壁纸", "Wallpaper Studio") }
    var done: String { text("完成", "Done") }
    var cancel: String { text("取消", "Cancel") }
    var more: String { text("更多选项", "More options") }
    var reset: String { text("重置构图", "Reset crop") }
    var sample: String { text("使用山湖示例", "Use lake sample") }
    var pickPhoto: String { text("选择照片", "Choose photo") }
    var replacePhoto: String { text("更换照片", "Change photo") }
    var linked: String { text("日夜共用照片和构图", "Link day and night") }
    var relink: String { text("夜间改用日间构图", "Use day photo and crop at night") }
    var relinkDetail: String {
        text("将替换夜间照片和构图，保留夜间暗度。", "Replaces the night photo and crop. Dimming stays the same.")
    }
    var zoom: String { text("缩放", "Zoom") }
    var brightness: String { text("夜间亮度", "Night brightness") }
    var overlay: String { text("预览车机图标", "Preview car icons") }
    var guideHint: String { text("图标仅供预览，不会导出。", "Guide icons are not exported.") }
    var adjust: String { text("拖动照片或双指缩放", "Drag or pinch to crop") }
    var zoomFirst: String { text("移不动？先放大照片", "Can’t move the photo? Zoom in first.") }
    var chooseBeforeCropping: String {
        text("选一张照片或使用示例后，就能调整画面。", "Choose a photo or the sample to adjust the crop.")
    }
    func cropTitle(_ look: WallpaperLook) -> String {
        text("\(self.look(look))壁纸裁剪", "Crop \(self.look(look)) Wallpaper")
    }
    var moveLeft: String { text("将照片向左移动", "Move photo left") }
    var moveRight: String { text("将照片向右移动", "Move photo right") }
    var moveUp: String { text("将照片向上移动", "Move photo up") }
    var moveDown: String { text("将照片向下移动", "Move photo down") }
    var dimensions: String { text("导出尺寸", "Export size") }
    var canvasPreview: String { text("画幅预览", "Canvas preview") }
    var retry: String { text("重新载入", "Try again") }
    var recent: String { text("最近车机", "Last vehicle") }
    var custom: String { text("自定义", "Custom") }
    var width: String { text("宽度", "Width") }
    var height: String { text("高度", "Height") }
    var sizeHint: String {
        text(
            "宽 320–4096 像素，高 240–2160 像素，宽高比 1:1 至 4:1。",
            "Width 320–4096 px, height 240–2160 px, ratio 1:1 to 4:1.")
    }
    var saveDraft: String { text("保存草稿", "Save draft") }
    var saved: String { text("草稿已保存", "Draft saved") }
    var clear: String { text("删除本机草稿", "Delete local draft") }
    var clearDetail: String {
        text("将删除日间和夜间草稿并恢复示例。相册和已导出的图片不受影响。", "Resets both looks. Photos and exports are not affected.")
    }
    var cleared: String { text("已删除草稿", "Draft deleted") }
    var export: String { text("导出图片", "Export images") }
    var scope: String {
        text(
            "草稿仅保存在本机。导出图片不会更改系统壁纸。",
            "Drafts stay on this device. Exporting does not change the system wallpaper.")
    }
    var exportHint: String {
        text(
            "选择要保存的图片。导出不包含界面图标，也不会更改系统壁纸。",
            "Choose images to save. Guide icons are excluded. System wallpaper won’t change.")
    }
    var draftError: String {
        text("无法读取草稿。已显示示例，原草稿仍保留。", "Couldn’t open the draft. Your original is preserved.")
    }
    var photoError: String {
        text("无法载入照片，请重试或选择其他图片。", "Couldn’t load the photo. Try again or choose another image.")
    }
    var saveError: String { text("无法保存草稿，请检查可用空间。", "Couldn’t save the draft. Check available storage.") }
    var clearError: String { text("无法删除草稿，请稍后重试。", "Couldn’t delete the draft. Try again later.") }
    var exportError: String { text("未能导出图片，请重试。", "Couldn’t export the images. Try again.") }
    var overwrite: String { text("覆盖无法读取的旧草稿", "Replace unreadable draft") }
    var exportSuccess: String { text("图片已导出", "Images exported") }

    func look(_ look: WallpaperLook) -> String {
        look == .day ? text("日间", "Day") : text("夜间", "Night")
    }

    func exportButton(_ count: Int) -> String {
        text("导出 \(count) 张图片", count == 1 ? "Export 1 image" : "Export \(count) images")
    }

    func activity(_ operation: EditorJobs.Operation) -> String {
        switch operation {
        case .opening: text("正在打开草稿", "Opening draft")
        case .importing: text("正在载入照片", "Loading photo")
        case .saving: text("正在保存草稿", "Saving draft")
        case .clearing: text("正在删除草稿", "Deleting draft")
        case .exporting: text("正在生成图片", "Preparing images")
        }
    }
}

extension StudioCopy {
    var aspect: String { text("预览比例", "Preview ratio") }
    func confirmRatio(_ selection: WallpaperPreview.Target?) -> String {
        guard let selection else { return text("使用这个比例", "Use this ratio") }
        if selection.source == .recent { return text("按最近车机预览", "Use last vehicle") }
        let ratio = selection.size.ratioLabel
        return text("按 \(ratio) 预览", "Preview at \(ratio)")
    }

    var compare: String { text("对比裁剪范围", "Compare crops") }
    var otherRatios: String { text("其他比例", "Other ratios") }
    var previewHint: String {
        text("切换比例只影响预览，不会更改导出尺寸。", "Changing the preview won’t resize the exported image.")
    }
    var previewTitle: String { text("车机预览", "Car preview") }
    var previewOnly: String { text("轻点缩略图仅预览", "Tap a thumbnail to preview only") }
    var manage: String { text("管理壁纸", "Manage wallpapers") }
    var create: String { text("制作与导出", "Create and export") }
    var loading: String { text("正在载入壁纸", "Loading wallpapers") }
    func managementSummary(count: Int, pending: Int) -> String {
        if pending > 0 {
            return text("\(pending) 张修改待应用", pending == 1 ? "1 pending change" : "\(pending) pending changes")
        }
        guard count > 0 else { return text("查看壁纸状态", "Check wallpaper availability") }
        return text("\(count) 张壁纸", count == 1 ? "1 wallpaper" : "\(count) wallpapers")
    }
    var editOffline: String { text("独立制图与导出", "Photo editor") }
    var draftHint: String { text("从本机草稿或示例开始", "Start from a draft or sample") }
    var noPreview: String { text("暂无预览图", "Preview unavailable") }
    var help: String { text("帮助", "Help") }
    var wallpaperHelp: String { text("壁纸帮助", "Wallpaper help") }
    var questions: String { text("常见问题", "Common questions") }
    var guideTitle: String { text("第一次换壁纸", "Your first wallpaper") }
    var guideSubtitle: String { text("跟着示例，三步学会", "Try it in three steps") }
    var trySample: String { text("用示例照片练习", "Try a sample photo") }
    var safePractice: String {
        text("不用打开相册，不会更改草稿或壁纸。", "No Photos access needed. Your draft and wallpaper stay unchanged.")
    }
    var exit: String { text("退出", "Exit") }
    var previous: String { text("上一步", "Back") }
    var close: String { text("关闭", "Close") }
    var sampleCaption: String { text("示例照片", "Sample photo") }

    func target(_ target: WallpaperPreview.Target) -> String {
        switch target.source {
        case .recent: recent
        case .original: text("原壁纸", "Original")
        case .standard: preset(.standard)
        case .manual: preset(target.size)
        }
    }

    func preset(_ size: CanvasSize) -> String {
        switch size {
        case .standard: text("标准屏", "Standard")
        case .wide: text("宽屏", "Wide")
        case .panoramic: text("超宽屏", "Panoramic")
        default: custom
        }
    }

    func question(_ topic: WallpaperQuestion) -> String {
        switch topic {
        case .ratio: text("屏幕比例怎么选？", "Which ratio should I use?")
        case .icons: text("图标挡住了照片？", "Are icons in the way?")
        case .brightness: text("夜间壁纸太亮？", "Too bright at night?")
        case .original: text("会改动相册原图吗？", "Will my original photo change?")
        }
    }

    func answer(_ topic: WallpaperQuestion) -> String {
        switch topic {
        case .ratio:
            text(
                "默认跟随最近车机，使用上次投屏的画面比例。没有记录时用原壁纸比例，两者都没有才用 16:9。",
                "The preview uses the last vehicle’s video size. Without a record it uses the original wallpaper, then 16:9."
            )
        case .icons:
            text(
                "打开「预览车机图标」，再拖动照片，让主体避开图标。",
                "Turn on Preview car icons, then drag your subject clear of the icons.")
        case .brightness:
            text("把夜间亮度滑块向左拖。日间效果不会改变。", "Move Night brightness to the left. Your day image stays the same.")
        case .original:
            text(
                "不会。导出的是新的 JPEG 图片，相册里的原图会保留。",
                "No. Export creates new JPEG files and leaves the original in Photos.")
        }
    }

    func shortcut(_ destination: WallpaperDestination) -> String {
        switch destination {
        case .help: help
        case .ratio: compare
        case .guide: guideTitle
        case .practice(.tour): trySample
        case .practice(.icons): text("试着移动照片", "Try moving the photo")
        case .practice(.brightness): text("试调夜间亮度", "Try changing brightness")
        }
    }

    func stepTitle(_ step: WallpaperPractice.Step) -> String {
        switch step {
        case .choose: text("选一组壁纸", "Choose a wallpaper")
        case .adjust: text("调整位置", "Adjust the crop")
        case .review: text("日夜效果", "Day & night")
        }
    }

    func stepHint(_ step: WallpaperPractice.Step) -> String {
        switch step {
        case .choose: text("轻点任意一组，看看它在车上的样子。", "Tap a thumbnail to preview it in the car.")
        case .adjust: text("拖动或缩放照片，让主体避开图标。", "Drag or pinch to keep the subject clear of icons.")
        case .review:
            text("向左调暗夜间壁纸，日间效果不变。", "Slide left to dim the night image without changing the day image.")
        }
    }

    func progress(_ step: WallpaperPractice.Step) -> String {
        text("第 \(step.rawValue) 步，共 3 步", "Step \(step.rawValue) of 3")
    }

    func next(_ step: WallpaperPractice.Step) -> String {
        switch step {
        case .choose: text("下一步：调整位置", "Next: Adjust crop")
        case .adjust: text("查看日夜效果", "Preview day & night")
        case .review: text("完成练习", "Finish practice")
        }
    }

    func group(_ number: Int) -> String { text("第 \(number) 组", "Wallpaper \(number)") }
}

#if canImport(SwiftUI) && canImport(CoreGraphics) && canImport(ImageIO)
import CarPlayWallpaperCore
@testable import CarPlayWallpaperUI
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import WallpaperEditing
import WallpaperSandboxBridge

@Suite("系统壁纸更换：CPBitmap 编解码器与控制器全流程", .serialized)
struct ControllerAndCodecTests {
    @Test func cpbitmapCodecEncodesAndDecodesBothChannelOrdersWithFramingAndDimming() throws {
        let source = try WallpaperImageCodec.loadBundledSamplePhoto(maxDimension: 640)
        let original = try CPBitmapTemplate.makeValidCPBitmap(
            width: 320,
            height: 180,
            alignment: 16,
            format: 1,
            metadata: ["Slot": "Aurora"],
            fillByte: 0x30
        )

        for order in CPBitmapChannelOrder.allCases {
            let encoded = try WallpaperImageCodec.encodeReplacement(
                sourceImage: source,
                originalCPBitmapData: original,
                centerX: 0.35,
                centerY: 0.65,
                zoom: 1.8,
                dimming: 0.35,
                order: order
            )
            #expect(CPBitmapTemplate.hasCPBitmapSignature(encoded.cpbitmapData))
            #expect(
                WallpaperImageCodec.resolveTargetPixelSize(from: encoded.cpbitmapData)
                    == WallpaperPixelSize(width: 320, height: 180))
            #expect(encoded.thumbnail != nil)

            let decodedThumb = WallpaperImageCodec.decodePreviewThumbnail(
                from: encoded.cpbitmapData,
                order: order,
                maxDimension: 160
            )
            #expect(decodedThumb != nil)
            #expect((decodedThumb?.width ?? 0) <= 160)
        }
    }

    @MainActor
    @Test func controllerProbesStagesBatchAppliesAndRestoresEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrl-e2e-\(UUID().uuidString)", isDirectory: true)
        let storageDir = root.appendingPathComponent("storage", isDirectory: true)
        let suiteName = "ctrl-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let registry = WallpaperRuntimeBootstrap.makeDemoFixtureRegistry(in: root)
        let controller = CarPlayWallpaperController(
            registry: registry,
            storageDirectory: storageDir,
            language: .chinese,
            suggestedSize: (1920, 1080),
            defaults: defaults
        )

        controller.runProbe()
        // 等待后台探测完成
        for _ in 0..<100 where controller.probeStatus == nil || controller.isProbing {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        #expect(controller.currentEntries.count == 12)
        #expect(controller.slotGroups.count == 6)
        #expect(controller.originalBackupCount == 12)
        #expect(controller.activeRoute == .direct)

        let firstEntry = try #require(controller.currentEntries.first)
        #expect(controller.entries(for: .singleEntry, primary: firstEntry).count == 1)
        #expect(controller.entries(for: .sameSlotPair, primary: firstEntry).count == 2)
        #expect(controller.entries(for: .allMatchingAppearance, primary: firstEntry).count == 6)
        #expect(controller.entries(for: .allCachedEntries, primary: firstEntry).count == 12)

        // 使用内置示例图对同槽位亮/暗成对编码并暂存
        let sampleImage = try WallpaperImageCodec.loadBundledSamplePhoto(maxDimension: 640)
        var stageOutcome: Result<Int, Error>?
        controller.stageReplacement(
            sourceImage: sampleImage,
            primaryEntry: firstEntry,
            scope: .sameSlotPair,
            framing: Framing(x: 0.4, y: 0.6, zoom: 1.5),
            nightDimming: 0.3
        ) { res in
            stageOutcome = res
        }
        for _ in 0..<100 where stageOutcome == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(try stageOutcome?.get() == 2)
        #expect(controller.stagedFileNames.count == 2)

        // 取消其中一张暂存，保留另一张并应用写入
        let sortedStaged = controller.stagedFileNames.sorted()
        controller.cancelStagedEdit(for: sortedStaged[0])
        #expect(controller.stagedFileNames.count == 1)

        _ = await controller.applyAllStagedChangesAsync()
        #expect(controller.lastTransactionReport?.succeeded == true)
        #expect(controller.stagedFileNames.isEmpty)

        // 一键恢复全部原图
        _ = await controller.restoreAllOriginalsAsync()
        #expect(controller.lastTransactionReport?.succeeded == true)
    }

    @MainActor
    @Test func demoAndNormalModesNeverShareBackupsStagedFilesPreferencesOrStudioDrafts() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mode-isolation-\(UUID().uuidString)", isDirectory: true)
        let normalSupport = tempRoot.appendingPathComponent("NormalAppSupport", isDirectory: true)
        let normalSuite = "normal-suite-\(UUID().uuidString)"
        let demoSuite = "demo-suite-\(UUID().uuidString)"
        let normalDefaults = try #require(UserDefaults(suiteName: normalSuite))
        let demoDefaults = try #require(UserDefaults(suiteName: demoSuite))
        defer {
            normalDefaults.removePersistentDomain(forName: normalSuite)
            demoDefaults.removePersistentDomain(forName: demoSuite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let demoRegistry = WallpaperRuntimeBootstrap.makeDemoFixtureRegistry(
            in: tempRoot.appendingPathComponent("DemoFixture"),
            defaults: demoDefaults
        )
        let demoController = CarPlayWallpaperController(
            registry: demoRegistry,
            storageDirectory: tempRoot.appendingPathComponent("DemoStore"),
            studioDirectory: tempRoot.appendingPathComponent("DemoStudio"),
            isDemoMode: true,
            defaults: demoDefaults
        )
        let normalController = CarPlayWallpaperController(
            registry: WallpaperProviderRegistry(),
            storageDirectory: normalSupport.appendingPathComponent("CarPlayWallpaper"),
            studioDirectory: normalSupport.appendingPathComponent("WallpaperStudio"),
            isDemoMode: false,
            defaults: normalDefaults
        )

        demoController.runProbe()
        for _ in 0..<100 where demoController.probeStatus == nil || demoController.isProbing {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        demoController.lockAfterWrite = false
        demoController.channelOrder = .rgba
        let sample = try WallpaperImageCodec.loadBundledSamplePhoto(maxDimension: 320)
        let demoFirst = try #require(demoController.currentEntries.first)
        var stagedDone = false
        demoController.stageReplacement(
            sourceImage: sample,
            primaryEntry: demoFirst,
            scope: .singleEntry,
            framing: Framing(),
            nightDimming: 0
        ) { _ in stagedDone = true }
        for _ in 0..<100 where !stagedDone {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // 正常模式完全不受演示模式的探测原图、暂存文件、偏好与草稿目录影响
        normalController.refreshLocalStoreState()
        #expect(normalController.originalBackupCount == 0)
        #expect(normalController.stagedFileNames.isEmpty)
        #expect(normalController.lockAfterWrite == true)
        #expect(normalController.channelOrder == .bgra)
        #expect(normalController.studioDirectory != demoController.studioDirectory)
    }

    @MainActor
    @Test func fastPhotoSelectionAndSampleSwitchNeverLetSlowEarlierPickOverwriteNewerChoice()
        async throws
    {
        let session = CropPhotoSession()
        let slowRedJPEG = try solidColorJPEG(width: 120, height: 80, red: 1, green: 0, blue: 0)
        let fastBlueJPEG = try solidColorJPEG(width: 240, height: 120, red: 0, green: 0, blue: 1)

        // 先选慢图 A（120ms），紧接着选快图 B（5ms）：最终必须保留 B（240×120）
        session.importPhoto {
            try await Task.sleep(nanoseconds: 120_000_000)
            return slowRedJPEG
        }
        session.importPhoto {
            try await Task.sleep(nanoseconds: 5_000_000)
            return fastBlueJPEG
        }
        try await Task.sleep(nanoseconds: 220_000_000)
        #expect(session.sourceImage?.width == 240)
        #expect(!session.isImporting)

        // 先选慢图 A（120ms），紧接着切换示例图：迟到的 A 绝不能覆盖示例图
        session.importPhoto {
            try await Task.sleep(nanoseconds: 120_000_000)
            return slowRedJPEG
        }
        session.selectSample()
        let sampleWidth = session.sourceImage?.width
        #expect((sampleWidth ?? 0) > 240)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(session.sourceImage?.width == sampleWidth)
    }

    @MainActor
    @Test func multiVariantSlotsAreAllVisibleAndBatchFailureKeepsPreviousStagedPairIntact()
        async throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("variants-batch-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 同一 Aurora 槽位下同时存在无后缀 Light 与 -16 后缀 Light/Dark 共 3 张文件
        let plainLight = "CARWallpaperAurora-Light.cpbitmap"
        let v16Light = "CARWallpaperAurora-Light-16.cpbitmap"
        let v16Dark = "CARWallpaperAurora-Dark-16.cpbitmap"
        for name in [plainLight, v16Light, v16Dark] {
            let cpb = try CPBitmapTemplate.makeValidCPBitmap(width: 64, height: 36, fillByte: 0x40)
            try cpb.write(to: cacheDir.appendingPathComponent(name))
        }

        let provider = DirectPOSIXWallpaperProvider(
            cacheDirectoryPath: cacheDir.path, enforcesCanonicalContainerRoot: false)
        let controller = CarPlayWallpaperController(
            registry: WallpaperProviderRegistry(initial: [provider]),
            storageDirectory: storeDir
        )
        controller.runProbe()
        for _ in 0..<100 where controller.probeStatus == nil || controller.isProbing {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // 界面必须展示 2 个分组、共 3 张可见卡片（不隐藏任何一张）
        #expect(controller.slotGroups.count == 2)
        #expect(controller.slotGroups.flatMap(\.entries).count == 3)

        // 对 -16 日间选择「同槽位成对」只选中 -16 的 2 张，绝不把无后缀第 3 张暗中卷入
        let entry16Light = try #require(
            controller.currentEntries.first { $0.descriptor.fileName == v16Light })
        let pair16 = controller.entries(for: .sameSlotPair, primary: entry16Light)
        #expect(Set(pair16.map(\.descriptor.fileName)) == [v16Light, v16Dark])

        let entryPlain = try #require(
            controller.currentEntries.first { $0.descriptor.fileName == plainLight })
        #expect(controller.entries(for: .sameSlotPair, primary: entryPlain).count == 1)

        // 先成功暂存一批旧成对图片
        let sample = try WallpaperImageCodec.loadBundledSamplePhoto(maxDimension: 320)
        var firstBatch: Result<Int, Error>?
        controller.stageReplacement(
            sourceImage: sample,
            primaryEntry: entry16Light,
            scope: .sameSlotPair,
            framing: Framing(),
            nightDimming: 0.2
        ) { firstBatch = $0 }
        for _ in 0..<100 where firstBatch == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(try firstBatch?.get() == 2)
        let prevLightBytes = try controller.engine.backupStore.readStagedData(fileName: v16Light)
        let prevDarkBytes = try controller.engine.backupStore.readStagedData(fileName: v16Dark)

        // 模拟清空首次原图且磁盘夜间参考文件损坏，触发第 2 张（夜间）编码失败：旧日间+旧夜间必须整批保留
        try FileManager.default.removeItem(at: controller.engine.backupStore.originalsDirectory)
        try Data("broken".utf8).write(to: cacheDir.appendingPathComponent(v16Dark))

        var failedBatch: Result<Int, Error>?
        controller.stageReplacement(
            sourceImage: sample,
            primaryEntry: entry16Light,
            scope: .sameSlotPair,
            framing: Framing(zoom: 2.5),
            nightDimming: 0.5
        ) { failedBatch = $0 }
        for _ in 0..<100 where failedBatch == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if case .success = failedBatch {
            Issue.record("夜间文件损坏时整批编码应失败并保留旧暂存")
        }
        #expect(try controller.engine.backupStore.readStagedData(fileName: v16Light) == prevLightBytes)
        #expect(try controller.engine.backupStore.readStagedData(fileName: v16Dark) == prevDarkBytes)
    }

    @MainActor
    @Test func savingStudioDraftThenImmediatelyClosingPreservesUpdatedCanvasSize() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio-close-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DraftStore(directory: dir)

        let first = WallpaperViewModel(size: .standard, language: .chinese, store: store) { _ in }
        first.open()
        await first.work?.value
        first.save()
        await first.work?.value

        // 修改尺寸为宽屏后立即点「保存草稿」并紧接着触发页面关闭收尾
        first.changeSize(.panoramic)
        first.save()
        first.handleDisappear()
        let savedCleanly = await first.completePendingSaveBeforeDismiss()
        #expect(savedCleanly)

        let reopened = WallpaperViewModel(size: .standard, language: .chinese, store: store) { _ in }
        reopened.open()
        await reopened.work?.value
        #expect(reopened.project.size == .panoramic)
    }

    // MARK: - 新一轮 Review 复现测试（问题 2、3、5、8、10）

    @Test func issue2_xpcReplySingleSettlementAndTimeoutInvalidateConcurrencySafety() throws {
        defer { CLKWallpaperHotd0gSetConnectionFactoryForTesting(nil) }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue2-bm-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }
        var bmErr: NSString?
        let bookmark = try #require(CLKWallpaperCreateBookmark(tempFile, false, &bmErr) as Data?)

        // 1. 单次结算契约：当 completion 已成功送达有效 scope 后，连接收尾紧接着触发的迟到 errorHandler 绝不能篡改结果
        let settledConn = MockHotd0gXPCConnection(mode: .replyThenLateErrorOnSameTurn)
        CLKWallpaperHotd0gSetConnectionFactoryForTesting { settledConn }
        let firstReply = CLKWallpaperHotd0gResolveBookmark(bookmark, 1.0)
        #expect((firstReply["ok"] as? Bool) == true, "已成功结算的 XPC 回复不得被随后的迟到 errorHandler 覆盖为失败")
        #expect((firstReply["scope"] as? Data) == Data("settled-scope".utf8))

        // 2. 超时销毁连接并发压测：timeout 触发 [conn invalidate] 的同时后台队列回调 errorHandler，不得发生竞态或崩溃
        for _ in 0..<25 {
            let timeoutConn = MockHotd0gXPCConnection(mode: .connectOKThenTimeoutWithConcurrentInvalidateError)
            CLKWallpaperHotd0gSetConnectionFactoryForTesting { timeoutConn }
            let timedOutReply = CLKWallpaperHotd0gResolveBookmark(bookmark, 0.015)
            #expect((timedOutReply["ok"] as? Bool) == false)
        }
    }

    @MainActor
    @Test func issue3_switchingRouteOrSavingCarrierDuringSlowInFlightProbeReprobesAndNeverShowsStaleRoute()
        async throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue3-probe-race-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        let suiteName = "issue3-suite-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let fileName = "CARWallpaperAurora-Light.cpbitmap"
        let cpb = try CPBitmapTemplate.makeValidCPBitmap(width: 64, height: 36, fillByte: 0x55)
        try cpb.write(to: cacheDir.appendingPathComponent(fileName))

        final class BoolFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false
            func set() {
                lock.lock()
                flag = true
                lock.unlock()
            }
            var isSet: Bool {
                lock.lock()
                defer { lock.unlock() }
                return flag
            }
        }
        let wqEntered = BoolFlag()
        let releaseWQ = DispatchSemaphore(value: 0)
        let slowFailingWQ = DelayedRouteTestProvider(
            route: .worseQuery,
            delaySeconds: 0.0,
            cacheDir: nil,
            onLocate: {
                wqEntered.set()
                _ = releaseWQ.wait(timeout: .now() + 5.0)
            }
        )
        let fastWorkingHD = DelayedRouteTestProvider(
            route: .hotd0g,
            delaySeconds: 0.0,
            cacheDir: cacheDir.path
        )
        let registry = WallpaperProviderRegistry(initial: [slowFailingWQ, fastWorkingHD])
        defaults.set(WallpaperRoutePreference.worseQueryOnly.rawValue, forKey: "CastLink.Wallpaper.RoutePreference.v1")

        let controller = CarPlayWallpaperController(
            registry: registry,
            storageDirectory: storeDir,
            defaults: defaults,
            environmentProvider: {
                WallpaperRouteEnvironment(
                    osVersion: OSBuildVersion(major: 27, minor: 1, patch: 0, build: "24B80"),
                    hasAppGroup: true,
                    hasFileProviderCarrier: true,
                    hasRegisteredWorseQueryProvider: true,
                    hasRegisteredHotd0gProvider: true
                )
            }
        )

        // 先启动 worseQueryOnly 探测并确定性停在后台定位阶段
        controller.runProbe()
        for _ in 0..<200 where !wqEntered.isSet {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(controller.isProbing)

        // 在首次探测尚未结束时切换为 preferHotd0g，随后放行旧探测：必须作废旧结果并自动衔接完成新通道探测
        controller.routePreference = .preferHotd0g
        releaseWQ.signal()

        for _ in 0..<200 where controller.isProbing || controller.activeRoute != .hotd0g {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 30_000_000)

        #expect(controller.activeRoute == .hotd0g, "探测中切换通道后绝不能被旧 worse_query 失败结果覆盖")
        #expect(controller.currentEntries.count == 1)
    }

    @MainActor
    @Test func issue5_portraitAndUltraWideCarPlaySlotsPreserveExactAspectInCropSheetAndCodec() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue5-aspect-\(UUID().uuidString)", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let controller = CarPlayWallpaperController(
            registry: WallpaperProviderRegistry(),
            storageDirectory: storeDir
        )

        let portraitEntry = WallpaperCacheEntry(
            descriptor: try #require(WallpaperWhitelist.parseFileName("CARWallpaperPortrait-Dark.cpbitmap")),
            fullPath: "/tmp/CARWallpaperPortrait-Dark.cpbitmap",
            byteCount: 4096,
            pixelSize: WallpaperPixelSize(width: 800, height: 1280),
            isLocked: false,
            sha256: "00"
        )
        let ultraWideEntry = WallpaperCacheEntry(
            descriptor: try #require(WallpaperWhitelist.parseFileName("CARWallpaperWide-Light.cpbitmap")),
            fullPath: "/tmp/CARWallpaperWide-Light.cpbitmap",
            byteCount: 4096,
            pixelSize: WallpaperPixelSize(width: 3840, height: 720),
            isLocked: false,
            sha256: "11"
        )

        let portraitSheet = WallpaperSlotCropSheet(
            model: controller,
            request: WallpaperCropRequest(primaryEntry: portraitEntry)
        )
        let ultraWideSheet = WallpaperSlotCropSheet(
            model: controller,
            request: WallpaperCropRequest(primaryEntry: ultraWideEntry)
        )

        #expect(portraitSheet.canvasSize.width == 800 && portraitSheet.canvasSize.height == 1280)
        #expect(ultraWideSheet.canvasSize.width == 3840 && ultraWideSheet.canvasSize.height == 720)

        // 在 1600×1600 正方形图（左半纯红、右半纯蓝）上针对 800×1280 竖屏槽位向左拖动（展示右半蓝色区）
        let halfRedHalfBlue = try makeLeftRedRightBlueImage(width: 1600, height: 1600)
        let panned = portraitSheet.computeFraming(
            base: Framing(),
            drag: CGSize(width: -160, height: 0),
            scale: 1.0,
            viewport: CGSize(width: 200, height: 320),
            image: halfRedHalfBlue
        )
        #expect(panned.x > 0.65, "竖屏画布在正方形原图上应允许水平平移构图")

        let portraitTemplate = try CPBitmapTemplate.makeValidCPBitmap(width: 80, height: 128, fillByte: 0)
        let encoded = try WallpaperImageCodec.encodeReplacement(
            sourceImage: halfRedHalfBlue,
            originalCPBitmapData: portraitTemplate,
            centerX: panned.x,
            centerY: panned.y,
            zoom: panned.zoom,
            dimming: 0.0,
            order: .rgba
        )
        let decoded = try #require(
            WallpaperImageCodec.decodePreviewThumbnail(
                from: encoded.cpbitmapData, order: .rgba, maxDimension: 128))
        #expect(decoded.width == 80 && decoded.height == 128)
    }

    @MainActor
    @Test func issue8_slowThumbnailReloadNeverWipesOutFreshlyStagedPreviewThumbnail() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue8-thumb-race-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileName = "CARWallpaperNebula-Light.cpbitmap"
        let cpb = try CPBitmapTemplate.makeValidCPBitmap(width: 64, height: 36, fillByte: 0x60)
        try cpb.write(to: cacheDir.appendingPathComponent(fileName))

        let slowProvider = DelayedRouteTestProvider(
            route: .direct,
            delaySeconds: 0.0,
            cacheDir: cacheDir.path
        )
        let controller = CarPlayWallpaperController(
            registry: WallpaperProviderRegistry(initial: [slowProvider]),
            storageDirectory: storeDir,
            environmentProvider: {
                WallpaperRouteEnvironment(
                    osVersion: OSBuildVersion(major: 27, minor: 0),
                    hasDirectAccess: true
                )
            }
        )

        controller.runProbe()
        for _ in 0..<100 where controller.probeStatus == nil || controller.isProbing {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let entry = try #require(controller.currentEntries.first)

        // 开启缓存文件慢读取（150ms），触发一次后台 reloadThumbnails（此时 stagedFileNames 为空）
        slowProvider.readDelaySeconds = 0.15
        controller.reloadThumbnails()
        try await Task.sleep(nanoseconds: 15_000_000)

        // 在慢速 reloadThumbnails 尚未完成时，立即暂存一张新壁纸（走本地 originals，毫秒级完成并写入 stagedThumbnails）
        let sample = try WallpaperImageCodec.loadBundledSamplePhoto(maxDimension: 240)
        var stageDone = false
        controller.stageReplacement(
            sourceImage: sample,
            primaryEntry: entry,
            scope: .singleEntry,
            framing: Framing(),
            nightDimming: 0
        ) { _ in stageDone = true }
        for _ in 0..<100 where !stageDone {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(controller.stagedThumbnails[fileName] != nil)

        // 等待早先启动的慢速 reloadThumbnails 跑完：绝不能把刚生成的 stagedThumbnails 抹掉
        try await Task.sleep(nanoseconds: 220_000_000)
        #expect(
            controller.stagedThumbnails[fileName] != nil,
            "早先发起的慢速 reloadThumbnails 完成后不得整表覆盖后续新生成的暂存缩略图"
        )
    }

    @MainActor
    @Test func issue10_englishLanguageModeContainsNoChineseInCarrierSummaryStatusHeadlineOrReport()
        async throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue10-en-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        let suiteName = "issue10-suite-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        // 1. 英文模式下未配置载体时，statusHeadline 副标题不得混入中文
        let emptyController = CarPlayWallpaperController(
            registry: WallpaperRuntimeBootstrap.makeDefaultRegistry(defaults: defaults),
            storageDirectory: storeDir,
            language: .english,
            defaults: defaults,
            environmentProvider: {
                WallpaperRouteEnvironment(
                    osVersion: OSBuildVersion(major: 18, minor: 5),
                    hasAppGroup: false,
                    hasFileProviderCarrier: false,
                    hasRegisteredWorseQueryProvider: true,
                    hasRegisteredHotd0gProvider: true
                )
            }
        )
        emptyController.runProbe()
        for _ in 0..<100 where emptyController.probeStatus == nil || emptyController.isProbing {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let view = WallpaperManagement(model: emptyController, recentDisplay: nil, previewOverride: nil)
        let headline = view.statusHeadline(WallpaperPalette(scheme: .dark))
        #expect(!Self.containsHanCharacters(headline.title), "英文标题不应含中文：\(headline.title)")
        #expect(!Self.containsHanCharacters(headline.subtitle), "英文副标题不应含中文：\(headline.subtitle)")

        // 2. 英文模式下默认载体来源描述不得混入中文
        let validFPID = "fp:/BlobEn/com.apple.FileProvider.LocalStorage/d/item"
        let carrierBM = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: Hotd0gBookmarkCodec.fileProviderItemKey, type: 0x0101, payload: Data(validFPID.utf8))
        ])
        defaults.set(carrierBM, forKey: Hotd0gCarrierStore.bookmarkDefaultsKey)
        let carrierSummary = emptyController.hotd0gCarrierSummary()
        #expect(!Self.containsHanCharacters(carrierSummary), "英文载体状态不应含中文：\(carrierSummary)")

        // 3. 英文模式下通道名称、策略名称与完整事务执行报告步骤均不应混入中文
        for route in WallpaperAccessRoute.allCases {
            #expect(!Self.containsHanCharacters(emptyController.localizedRouteName(route)))
        }
        for pref in WallpaperRoutePreference.allCases {
            #expect(!Self.containsHanCharacters(emptyController.localizedPreferenceName(pref)))
        }

        let demoReg = WallpaperRuntimeBootstrap.makeDemoFixtureRegistry(in: root, defaults: defaults)
        let enDemoController = CarPlayWallpaperController(
            registry: demoReg,
            storageDirectory: storeDir.appendingPathComponent("en-demo"),
            language: .english,
            defaults: defaults
        )
        enDemoController.runProbe()
        for _ in 0..<100 where enDemoController.probeStatus == nil || enDemoController.isProbing {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let sample = try WallpaperImageCodec.loadBundledSamplePhoto(maxDimension: 240)
        let first = try #require(enDemoController.currentEntries.first)
        var staged = false
        enDemoController.stageReplacement(
            sourceImage: sample,
            primaryEntry: first,
            scope: .singleEntry,
            framing: Framing(),
            nightDimming: 0
        ) { _ in staged = true }
        for _ in 0..<100 where !staged {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let report = try #require(await enDemoController.applyAllStagedChangesAsync())
        #expect(report.succeeded)
        for step in report.steps {
            let localized = enDemoController.localizedStep(step)
            #expect(!Self.containsHanCharacters(localized.title), "英文步骤标题不应含中文：\(localized.title)")
            #expect(!Self.containsHanCharacters(localized.detail), "英文步骤详情不应含中文：\(localized.detail)")
        }
    }

    private static func containsHanCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private func makeLeftRedRightBlueImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try #require(ctx.makeImage())
    }

    private func solidColorJPEG(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat)
        throws -> Data
    {
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        try #require(CGImageDestinationFinalize(dest))
        return out as Data
    }
}

// MARK: - 测试辅助类型（XPC 并发模拟与延迟路由提供者）

private final class DelayedRouteTestProvider: WallpaperAccessProvider, @unchecked Sendable {
    let route: WallpaperAccessRoute
    let enforcesCanonicalContainerRoot = false
    private let delaySeconds: TimeInterval
    private let delegate: DirectPOSIXWallpaperProvider?
    private let onLocate: (@Sendable () -> Void)?
    var readDelaySeconds: TimeInterval = 0

    init(
        route: WallpaperAccessRoute,
        delaySeconds: TimeInterval,
        cacheDir: String?,
        onLocate: (@Sendable () -> Void)? = nil
    ) {
        self.route = route
        self.delaySeconds = delaySeconds
        self.onLocate = onLocate
        self.delegate = cacheDir.map {
            DirectPOSIXWallpaperProvider(cacheDirectoryPath: $0, enforcesCanonicalContainerRoot: false)
        }
    }

    func locateCacheDirectory() throws -> String {
        onLocate?()
        if delaySeconds > 0 {
            Thread.sleep(forTimeInterval: delaySeconds)
        }
        guard let delegate else {
            throw WallpaperAccessError.containerNotFound
        }
        return try delegate.locateCacheDirectory()
    }

    func cacheDirectoryExists(at directoryPath: String) throws -> Bool {
        guard let delegate else { throw WallpaperAccessError.containerNotFound }
        return try delegate.cacheDirectoryExists(at: directoryPath)
    }

    func listFileNames(in directoryPath: String) throws -> [String] {
        guard let delegate else { throw WallpaperAccessError.containerNotFound }
        return try delegate.listFileNames(in: directoryPath)
    }

    func readFile(at filePath: String) throws -> Data {
        if readDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: readDelaySeconds)
        }
        guard let delegate else { throw WallpaperAccessError.containerNotFound }
        return try delegate.readFile(at: filePath)
    }

    func replaceFile(at filePath: String, with data: Data) throws {
        try delegate?.replaceFile(at: filePath, with: data)
    }

    func deleteFile(at filePath: String) throws {
        try delegate?.deleteFile(at: filePath)
    }

    func isFileLocked(at filePath: String) throws -> Bool {
        try delegate?.isFileLocked(at: filePath) ?? false
    }

    func setFileLocked(_ locked: Bool, at filePath: String) throws {
        try delegate?.setFileLocked(locked, at: filePath)
    }
}

private final class MockSandboxWrapper: NSObject {
    @objc let scope: NSData
    @objc let url: NSURL
    private let onLateTeardownDuringCompletion: (() -> Void)?

    init(
        scope: Data,
        path: String = "/tmp",
        onLateTeardownDuringCompletion: (() -> Void)? = nil
    ) {
        self.scope = scope as NSData
        self.url = NSURL(fileURLWithPath: path)
        self.onLateTeardownDuringCompletion = onLateTeardownDuringCompletion
    }

    @objc var promiseScope: NSData? { nil }

    @objc var originalDocumentURLWrapper: Any? {
        onLateTeardownDuringCompletion?()
        return nil
    }
}

private final class MockHotd0gXPCProxy: NSObject, @unchecked Sendable {
    weak var owner: MockHotd0gXPCConnection?
    let errorHandler: @Sendable (NSError) -> Void

    init(owner: MockHotd0gXPCConnection, errorHandler: @escaping @Sendable (NSError) -> Void) {
        self.owner = owner
        self.errorHandler = errorHandler
    }

    @objc(resolveBookmarkData:completion:)
    func resolveBookmarkData(
        _ data: Data,
        completion: @escaping @Sendable (Any?, Data?, NSError?) -> Void
    ) {
        owner?.handleResolve(data: data, errorHandler: errorHandler, completion: completion)
    }
}

private final class MockHotd0gXPCConnection: NSObject, @unchecked Sendable {
    enum Mode {
        case replyThenLateErrorOnSameTurn
        case connectOKThenTimeoutWithConcurrentInvalidateError
    }

    private let lock = NSLock()
    private let mode: Mode
    private var callIndex = 0
    private var invalidationHandler: (@Sendable () -> Void)?
    private var pendingErrorHandlers: [@Sendable (NSError) -> Void] = []

    init(mode: Mode) {
        self.mode = mode
    }

    @objc(setRemoteObjectInterface:)
    func setRemoteObjectInterface(_ iface: Any?) {}

    @objc(setInterruptionHandler:)
    func setInterruptionHandler(_ handler: @escaping @Sendable () -> Void) {}

    @objc(setInvalidationHandler:)
    func setInvalidationHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        invalidationHandler = handler
        lock.unlock()
    }

    @objc func resume() {}

    @objc(remoteObjectProxyWithErrorHandler:)
    func remoteObjectProxyWithErrorHandler(_ handler: @escaping @Sendable (NSError) -> Void) -> Any {
        lock.lock()
        pendingErrorHandlers.append(handler)
        lock.unlock()
        return MockHotd0gXPCProxy(owner: self, errorHandler: handler)
    }

    func handleResolve(
        data: Data,
        errorHandler: @escaping @Sendable (NSError) -> Void,
        completion: @escaping @Sendable (Any?, Data?, NSError?) -> Void
    ) {
        lock.lock()
        callIndex += 1
        let idx = callIndex
        let currentMode = mode
        lock.unlock()

        // 第 1 次调用来自 CLKWallpaperHotd0gConnect 自检探针，立即放行
        if idx == 1 {
            completion(MockSandboxWrapper(scope: Data("probe-ok".utf8)), nil, nil)
            return
        }

        switch currentMode {
        case .replyThenLateErrorOnSameTurn:
            DispatchQueue.global(qos: .userInteractive).async {
                // completion 已先到达并交付有效 wrapper，模拟连接紧接着断开并在另一队列触发迟到的 errorHandler
                let wrapper = MockSandboxWrapper(scope: Data("settled-scope".utf8)) {
                    let g = DispatchGroup()
                    g.enter()
                    DispatchQueue.global(qos: .userInteractive).async {
                        errorHandler(NSError(domain: NSCocoaErrorDomain, code: 4099))
                        g.leave()
                    }
                    _ = g.wait(timeout: .now() + 1.0)
                }
                completion(wrapper, nil, nil)
            }

        case .connectOKThenTimeoutWithConcurrentInvalidateError:
            // 不立即回调，等待主调方超时调用 invalidate() 时并发触发 errorHandler
            break
        }
    }

    @objc func invalidate() {
        lock.lock()
        let handlers = pendingErrorHandlers
        pendingErrorHandlers.removeAll()
        let inv = invalidationHandler
        invalidationHandler = nil
        lock.unlock()

        DispatchQueue.global(qos: .userInteractive).async {
            let err = NSError(domain: NSCocoaErrorDomain, code: 4097)
            for h in handlers {
                h(err)
            }
            inv?()
        }
    }
}
#endif

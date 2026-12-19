import CarPlayWallpaperCore
import Foundation
import XCTest

/// 面向新手的「下一步该做什么」引导逻辑（纯函数，去术语、单一主操作），先按用例固定行为再实现。
final class WallpaperGuidanceTests: XCTestCase {
    private func entries(_ count: Int) -> [WallpaperCacheEntry] {
        (0..<count).map { index in
            WallpaperCacheEntry(
                descriptor: WallpaperSlotDescriptor(
                    fileName: "CARWallpaperSolidDynamic-Light-\(index).cpbitmap",
                    slotKey: "CARWallpaperSolidDynamic",
                    appearance: .light
                ),
                fullPath: "/tmp/slot-\(index).cpbitmap",
                byteCount: 1,
                pixelSize: nil,
                isLocked: false,
                sha256: ""
            )
        }
    }

    func testDetectingWhenNoStatusOrProbing() {
        XCTAssertEqual(WallpaperGuidance.evaluate(status: nil).stage, .detecting)
        XCTAssertEqual(
            WallpaperGuidance.evaluate(
                status: .emptyCache(route: .hotd0g, cacheDirectory: "/tmp"), isProbing: true
            ).stage,
            .detecting
        )
        XCTAssertEqual(WallpaperGuidance.evaluate(status: nil).primaryAction, WallpaperGuidanceAction.none)
    }

    func testCompleteSetIsChangeableAndOffersPickPhoto() {
        let g = WallpaperGuidance.evaluate(
            status: .probePass(route: .worseQuery, cacheDirectory: "/tmp", entries: entries(12)))
        XCTAssertEqual(g.stage, .changeable(count: 12, isComplete: true))
        XCTAssertEqual(g.primaryAction, .pickPhoto)
        XCTAssertFalse(g.showsHelp)
    }

    func testPartialSetIsStillChangeable() {
        // 关键点：只发现 2 张也能精准替换这 2 张，不是错误态，主操作仍是选图。
        let g = WallpaperGuidance.evaluate(
            status: .partialSet(route: .hotd0g, cacheDirectory: "/tmp", entries: entries(2)))
        XCTAssertEqual(g.stage, .changeable(count: 2, isComplete: false))
        XCTAssertEqual(g.primaryAction, .pickPhoto)
    }

    func testStagedChangesTakePriorityAsApply() {
        let g = WallpaperGuidance.evaluate(
            status: .partialSet(route: .hotd0g, cacheDirectory: "/tmp", entries: entries(2)),
            stagedCount: 1)
        XCTAssertTrue(g.hasStagedChanges)
        XCTAssertEqual(g.primaryAction, .applyStaged)
    }

    func testEmptyCacheGuidesToGenerateInCar() {
        let g = WallpaperGuidance.evaluate(
            status: .emptyCache(route: .hotd0g, cacheDirectory: "/tmp"))
        XCTAssertEqual(g.stage, .needsCacheInCar)
        XCTAssertEqual(g.primaryAction, .generateCacheInCar)
        XCTAssertTrue(g.showsHelp)
    }

    func testMissingCarrierGuidesToCarrierSetup() {
        let g = WallpaperGuidance.evaluate(
            status: .unavailable(reason: .missingFileProviderCarrier))
        XCTAssertEqual(g.stage, .needsCarrierSetup)
        XCTAssertEqual(g.primaryAction, .setUpCarrier)
        XCTAssertTrue(g.showsHelp)
    }

    func testUnsupportedGuidesToHelp() {
        let g = WallpaperGuidance.evaluate(status: .unavailable(reason: .missingAppGroup))
        XCTAssertEqual(g.stage, .unsupported(.missingAppGroup))
        XCTAssertEqual(g.primaryAction, .openHelp)
        XCTAssertTrue(g.showsHelp)
    }

    func testProbeFailedGuidesToRetry() {
        let g = WallpaperGuidance.evaluate(
            status: .accessFailed(route: .hotd0g, detail: "boom"))
        XCTAssertEqual(g.stage, .probeFailed(detail: "boom"))
        XCTAssertEqual(g.primaryAction, .retryDetect)
        XCTAssertTrue(g.showsHelp)
    }

    func testCanRestoreReflectsBackupCount() {
        let none = WallpaperGuidance.evaluate(
            status: .probePass(route: .direct, cacheDirectory: "/tmp", entries: entries(12)),
            backupCount: 0)
        XCTAssertFalse(none.canRestore)
        let some = WallpaperGuidance.evaluate(
            status: .probePass(route: .direct, cacheDirectory: "/tmp", entries: entries(12)),
            backupCount: 3)
        XCTAssertTrue(some.canRestore)
    }
}

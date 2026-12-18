import CarPlayWallpaperCore
import Foundation
import XCTest

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class CarPlayWallpaperCoreTests: XCTestCase {
    // MARK: - SHA-256（含 NIST 标准向量）

    func testSHA256MatchesNISTVectors() {
        XCTAssertEqual(
            WallpaperSHA256.hexDigest(of: Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            WallpaperSHA256.hexDigest(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            WallpaperSHA256.hexDigest(
                of: Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
    }

    // MARK: - 白名单与路径校验

    func testWhitelistCanonicalizesAndRejectsTraversal() {
        let uuid = "12345678-1234-5678-9ABC-1234567890AB"
        let validApp = "/private/var/mobile/Containers/Data/Application/\(uuid)"
        XCTAssertEqual(
            WallpaperWhitelist.canonicalContainerPath(validApp),
            "/var/mobile/Containers/Data/Application/\(uuid)"
        )
        XCTAssertTrue(
            WallpaperWhitelist.isAllowedContainer(
                validApp, identifier: WallpaperWhitelist.targetContainerIdentifier)
        )
        XCTAssertFalse(
            WallpaperWhitelist.isAllowedContainer(validApp, identifier: "com.apple.mobilesafari")
        )
        // 拒绝路径穿越与非 UUID
        XCTAssertNil(
            WallpaperWhitelist.canonicalContainerPath(
                "/var/mobile/Containers/Data/Application/\(uuid)/../other"))
        XCTAssertNil(
            WallpaperWhitelist.canonicalContainerPath(
                "/var/mobile/Containers/Data/Application/not-a-uuid"))
        XCTAssertNil(
            WallpaperWhitelist.canonicalContainerPath("/var/mobile/Library/Caches/\(uuid)"))

        let cacheDir = WallpaperWhitelist.cacheDirectory(forContainer: validApp)!
        XCTAssertTrue(WallpaperWhitelist.isAllowedCacheDirectory(cacheDir))
        XCTAssertTrue(
            WallpaperWhitelist.isAllowedCacheFile(
                cacheDir + "/CARWallpaperSolidDynamic-Light.cpbitmap", in: cacheDir))
        XCTAssertTrue(
            WallpaperWhitelist.isAllowedCacheFile(
                cacheDir + "/CARWallpaperSolidDynamic-Dark-14.cpbitmap", in: cacheDir))
        XCTAssertFalse(
            WallpaperWhitelist.isAllowedCacheFile(cacheDir + "/../evil.cpbitmap", in: cacheDir))
        XCTAssertFalse(
            WallpaperWhitelist.isAllowedCacheFile(cacheDir + "/arbitrary.png", in: cacheDir))
    }

    func testCompleteTwelveFileSetDetection() {
        let slots = ["Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta"]
        let full = slots.flatMap { name in
            [
                WallpaperWhitelist.parseFileName("CARWallpaper\(name)-Light.cpbitmap")!,
                WallpaperWhitelist.parseFileName("CARWallpaper\(name)-Dark.cpbitmap")!,
            ]
        }
        XCTAssertEqual(full.count, 12)
        XCTAssertTrue(WallpaperWhitelist.isCompleteTwelveFileSet(full))
        XCTAssertFalse(WallpaperWhitelist.isCompleteTwelveFileSet(Array(full.dropLast())))
    }

    // MARK: - Fail-Closed 版本与通道门禁（worse_query + hotd0g，不含 3106）

    func testRoutePolicyMatrix() {
        // iOS 15 低于 CastLink 最低部署目标 iOS 16 -> 拒绝
        let ios15 = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 15, minor: 8, patch: 8),
            hasRegisteredHotd0gProvider: true
        )
        if case .unavailable(.unsupportedOS) = WallpaperRoutePolicy.decide(environment: ios15) {
            // ok
        } else {
            XCTFail("iOS 15 应被 Fail-Closed 拦截")
        }

        // iOS 17.7 -> hotd0g 无需载体
        let ios17 = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 17, minor: 7, patch: 1),
            hasFileProviderCarrier: false,
            hasRegisteredHotd0gProvider: true
        )
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: ios17),
            .use(primary: .hotd0g, fallback: nil, note: "自动选择 hotd0g")
        )

        // iOS 18.5 缺少载体 -> 明确报 missingFileProviderCarrier
        let ios18NoCarrier = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 18, minor: 5, patch: 0),
            hasFileProviderCarrier: false,
            hasRegisteredHotd0gProvider: true
        )
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: ios18NoCarrier),
            .unavailable(reason: .missingFileProviderCarrier)
        )

        // iOS 27.0.1 有 App Group + 双提供者 -> 优先 worse_query，可回退 hotd0g
        let ios2701 = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 0, patch: 1, build: "24A348"),
            hasAppGroup: true,
            hasFileProviderCarrier: true,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: true
        )
        if case .use(let primary, let fallback, _) = WallpaperRoutePolicy.decide(environment: ios2701) {
            XCTAssertEqual(primary, .worseQuery)
            XCTAssertEqual(fallback, .hotd0g)
        } else {
            XCTFail("iOS 27.0.1 应优先选 worse_query")
        }

        // iOS 27.0.1 无 App Group -> 自动降级 hotd0g
        let ios2701NoGroup = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 0, patch: 1),
            hasAppGroup: false,
            hasFileProviderCarrier: true,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: true
        )
        if case .use(let primary, let fallback, _) = WallpaperRoutePolicy.decide(environment: ios2701NoGroup)
        {
            XCTAssertEqual(primary, .hotd0g)
            XCTAssertNil(fallback)
        } else {
            XCTFail("无 App Group 应降级 hotd0g")
        }

        // iOS 27.3 beta 2 (24C5049d) 修补 worse_query -> 强制跳过，仅走 hotd0g
        let ios273b2 = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 3, patch: 0, build: "24C5049d"),
            hasAppGroup: true,
            hasFileProviderCarrier: true,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: true
        )
        XCTAssertFalse(WallpaperRoutePolicy.supportsWorseQueryOS(ios273b2.osVersion))
        if case .use(let primary, _, _) = WallpaperRoutePolicy.decide(environment: ios273b2) {
            XCTAssertEqual(primary, .hotd0g)
        } else {
            XCTFail("27.3 beta 2 应自动切换 hotd0g")
        }
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: ios273b2, preference: .worseQueryOnly),
            .unavailable(reason: .worseQueryPatched)
        )

        // iOS 26.7.1 带字母后缀 beta 构建 -> 排除 worse_query
        XCTAssertFalse(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 26, minor: 7, patch: 1, build: "23G5012a")))
        XCTAssertTrue(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 26, minor: 7, patch: 1, build: "23G80")))
    }

    // MARK: - CPBitmapTemplate 解析、校验与替换

    func testCPBitmapTemplateParsesValidAndPreservesTrailer() throws {
        // 非 16 倍数宽度（19 像素），按 16 对齐为 32 像素
        let original = try CPBitmapTemplate.makeValidCPBitmap(
            width: 19,
            height: 10,
            alignment: 16,
            format: 1,
            metadata: ["CPBitmapScale": 2, "Slot": "Dark"],
            fillByte: 0x11
        )
        XCTAssertTrue(CPBitmapTemplate.hasCPBitmapSignature(original))
        let template = try CPBitmapTemplate.parse(original)
        XCTAssertEqual(template.width, 19)
        XCTAssertEqual(template.height, 10)
        XCTAssertEqual(template.alignedWidth, 32)
        XCTAssertGreaterThan(template.metadataLength, 0)

        let replacementPixels = Data(repeating: 0xAA, count: template.pixelRegionLength)
        let replaced = try template.replacingPixels(with: replacementPixels)
        XCTAssertEqual(replaced.count, original.count)
        XCTAssertEqual(replaced.suffix(template.trailerLength), original.suffix(template.trailerLength))
        XCTAssertEqual(replaced.prefix(template.pixelRegionLength), replacementPixels)
        XCTAssertTrue(CPBitmapTemplate.hasCPBitmapSignature(replaced))
    }

    func testCPBitmapTemplateRejectsCorruptMagicAndBadPlist() throws {
        var badMagic = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16)
        badMagic[badMagic.count - 1] ^= 0xFF
        XCTAssertFalse(CPBitmapTemplate.hasCPBitmapSignature(badMagic))
        XCTAssertThrowsError(try CPBitmapTemplate.parse(badMagic))

        var badPlist = try CPBitmapTemplate.makeValidCPBitmap(
            width: 16, height: 16, metadata: ["key": "value"])
        let pixelLength = 16 * 16 * 4
        badPlist[pixelLength] = 0x00
        XCTAssertThrowsError(try CPBitmapTemplate.parse(badPlist))
    }

    // MARK: - 事务引擎：探测、备份、写入校验、失败自动回滚、恢复与投屏互斥

    @MainActor
    func testTransactionApplyVerifyAndRestoreWithDirectPOSIXProvider() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cw-test-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tmpRoot.appendingPathComponent("cache", isDirectory: true)
        let storageDir = tmpRoot.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let origLight = try CPBitmapTemplate.makeValidCPBitmap(width: 32, height: 32, fillByte: 0x10)
        let origDark = try CPBitmapTemplate.makeValidCPBitmap(width: 32, height: 32, fillByte: 0x20)
        let lightName = "CARWallpaperDynamic-Light.cpbitmap"
        let darkName = "CARWallpaperDynamic-Dark.cpbitmap"
        try origLight.write(to: cacheDir.appendingPathComponent(lightName))
        try origDark.write(to: cacheDir.appendingPathComponent(darkName))

        let provider = DirectPOSIXWallpaperProvider(cacheDirectoryPath: cacheDir.path)
        let registry = WallpaperProviderRegistry(initial: [provider])
        let store = WallpaperBackupStore(rootDirectory: storageDir)
        @MainActor final class BusyBox { var isBusy = false }
        let busyBox = BusyBox()
        let hooks = WallpaperHostHooks(isHostBusy: { busyBox.isBusy }, hostBusyMessage: "正在投屏，禁止修改")
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store, hooks: hooks)

        let env = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 0, patch: 1),
            hasDirectAccess: true
        )
        let probe = engine.probe(environment: env)
        guard case .partialSet(.direct, _, let entries) = probe else {
            return XCTFail("预期为 partialSet（2 张），实际：\(probe)")
        }
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(store.listOriginals().count, 2)

        // 暂存替换图
        let newDark = try CPBitmapTemplate.makeValidCPBitmap(width: 32, height: 32, fillByte: 0xEE)
        _ = try store.stageReplacement(fileName: darkName, data: newDark)

        // 投屏忙碌时必须拦截且不动磁盘
        busyBox.isBusy = true
        let blocked = engine.applyStagedChanges(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertFalse(blocked.succeeded)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent(darkName)), origDark)

        // 空闲后应用成功并读回一致
        busyBox.isBusy = false
        let applied = engine.applyStagedChanges(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertTrue(applied.succeeded)
        XCTAssertEqual(applied.processedFileNames, [darkName])
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent(darkName)), newDark)
        XCTAssertTrue(store.stagedFileNames().isEmpty)

        // 首次原样备份绝不被覆盖
        let verifiedOriginals = try store.loadVerifiedOriginals(fileNames: [darkName])
        XCTAssertEqual(verifiedOriginals.first?.1, origDark)

        // 恢复原图
        let restored = engine.restoreOriginals(
            route: .direct, cacheDirectory: cacheDir.path, fileNames: [darkName])
        XCTAssertTrue(restored.succeeded)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent(darkName)), origDark)
    }

    @MainActor
    func testTransactionRollsBackCompletelyWhenSecondWriteFails() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cw-rb-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tmpRoot.appendingPathComponent("storage", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let fileA = "CARWallpaperAlpha-Light.cpbitmap"
        let fileB = "CARWallpaperAlpha-Dark.cpbitmap"
        let origA = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x01)
        let origB = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x02)
        let newA = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xA1)
        let newB = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xB2)

        let fake = FaultInjectingProvider(
            cacheDirectory: "/fake/cache",
            files: [fileA: origA, fileB: origB],
            failReplaceOnFileName: fileB
        )
        let registry = WallpaperProviderRegistry(initial: [fake])
        let store = WallpaperBackupStore(rootDirectory: storageDir)
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store)

        _ = try store.stageReplacement(fileName: fileA, data: newA)
        _ = try store.stageReplacement(fileName: fileB, data: newB)

        let report = engine.applyStagedChanges(route: .direct, cacheDirectory: "/fake/cache")
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.rolledBack)
        XCTAssertTrue(report.rollbackVerified)
        // fileA 必须已从快照还原回 origA，fileB 仍为 origB
        XCTAssertEqual(fake.snapshotFiles()[fileA], origA)
        XCTAssertEqual(fake.snapshotFiles()[fileB], origB)
    }

    @MainActor
    func testTransactionRollsBackWhenReadbackHashMismatches() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cw-rb2-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tmpRoot.appendingPathComponent("storage", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let fileA = "CARWallpaperBeta-Dark.cpbitmap"
        let origA = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x33)
        let newA = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xCC)

        let fake = FaultInjectingProvider(
            cacheDirectory: "/fake/cache",
            files: [fileA: origA],
            corruptFirstWriteForFileName: fileA
        )
        let registry = WallpaperProviderRegistry(initial: [fake])
        let store = WallpaperBackupStore(rootDirectory: storageDir)
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store)

        _ = try store.stageReplacement(fileName: fileA, data: newA)
        let report = engine.applyStagedChanges(route: .direct, cacheDirectory: "/fake/cache")
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.rolledBack)
        XCTAssertTrue(report.rollbackVerified)
        XCTAssertEqual(fake.snapshotFiles()[fileA], origA)
    }

    func testDirectPOSIXProviderRejectsSymlink() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cw-sym-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tmpRoot.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let decoy = tmpRoot.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: decoy)
        let linkPath = cacheDir.appendingPathComponent("CARWallpaperEvil-Light.cpbitmap").path
        XCTAssertEqual(symlink(decoy.path, linkPath), 0)

        let provider = DirectPOSIXWallpaperProvider(cacheDirectoryPath: cacheDir.path)
        XCTAssertThrowsError(try provider.readFile(at: linkPath)) { error in
            XCTAssertEqual(error as? WallpaperAccessError, .symlinkRejected(linkPath))
        }
        let payload = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16)
        XCTAssertThrowsError(try provider.replaceFile(at: linkPath, with: payload)) { error in
            XCTAssertEqual(error as? WallpaperAccessError, .symlinkRejected(linkPath))
        }
    }

    // MARK: - hotd0g 书签重编码、扩展剥离与相对路径遍历测试

    func testHotd0gBookmarkCodecPreservesSlashInBase64BlobAndStripsExtensions() throws {
        // Base64 签名段自身包含 `/` 时，按 `/com.` 切分必须完整保留
        let trickyBlob = "AbCdEf/GhIjKlMn+OpQrStUvWxYz0123=="
        let originalFPID =
            "fp:/\(trickyBlob)/com.apple.CloudDocs.iCloudDriveFileProvider/11111111-2222-3333-4444-555555555555/__fp/fs/fileID(42)"
        let carrier = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: 0x1004, type: 0x0101, payload: Data("keep-me".utf8)),
            (key: Hotd0gBookmarkCodec.fileProviderItemKey, type: 0x0101, payload: Data(originalFPID.utf8)),
            (
                key: Hotd0gBookmarkCodec.sandboxExtensionReadWriteKey, type: 0x0201,
                payload: Data("rw-token".utf8)
            ),
            (
                key: Hotd0gBookmarkCodec.sandboxExtensionReadOnlyKey, type: 0x0201,
                payload: Data("ro-token".utf8)
            ),
        ])

        XCTAssertEqual(Hotd0gBookmarkCodec.extractCarrierBlob(from: carrier), trickyBlob)

        let targetContainer =
            "/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB"
        let item = try XCTUnwrap(Hotd0gBookmarkCodec.photosRelativeItem(forPath: targetContainer))
        XCTAssertEqual(item, "../../../../Data/Application/12345678-1234-1234-1234-1234567890AB")
        XCTAssertNil(
            Hotd0gBookmarkCodec.photosRelativeItem(forPath: "/private/var/containers/Bundle/Application"))

        let forged = try XCTUnwrap(
            Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                carrierBookmark: carrier,
                blob: trickyBlob,
                provider: Hotd0gBookmarkCodec.photosProviderIdentifier,
                domain: "",
                item: item
            ))
        let newFPIDData = try XCTUnwrap(
            Hotd0gBookmarkCodec.recordData(in: forged, forKey: Hotd0gBookmarkCodec.fileProviderItemKey))
        XCTAssertEqual(
            String(data: newFPIDData, encoding: .utf8),
            "fp:/\(trickyBlob)/com.apple.mobileslideshow.PhotosFileProvider//\(item)"
        )
        // 其他记录完好保留，而内嵌沙盒扩展 0xF080 / 0xF081 已被剥离
        XCTAssertEqual(
            Hotd0gBookmarkCodec.recordData(in: forged, forKey: 0x1004),
            Data("keep-me".utf8)
        )
        XCTAssertNil(
            Hotd0gBookmarkCodec.recordData(
                in: forged, forKey: Hotd0gBookmarkCodec.sandboxExtensionReadWriteKey))
        XCTAssertNil(
            Hotd0gBookmarkCodec.recordData(
                in: forged, forKey: Hotd0gBookmarkCodec.sandboxExtensionReadOnlyKey))
    }

    // MARK: - LaunchServices CSStore2 容器查表测试

    func testLaunchServicesStoreParserResolvesCarPlayWallpaperAcrossLayouts() throws {
        let targetUUID = "AABBCCDD-1111-2222-3333-444455556666"
        let otherUUID = "EEFF0011-2222-3333-4444-555566667777"
        let targetPath = "/private/var/mobile/Containers/Data/Application/\(targetUUID)/"
        let otherPath = "/private/var/mobile/Containers/Data/Application/\(otherUUID)"

        for label in ["27.3s", "27.2", "26", "18.5", "16.4"] {
            let layout = try XCTUnwrap(
                LaunchServicesStoreParser.knownLayouts.first { $0.label == label })
            let store = LaunchServicesStoreParser.makeSyntheticStore(
                layout: layout,
                appEntries: [
                    ("com.apple.mobilesafari", otherPath),
                    ("com.apple.CarPlayWallpaper", targetPath),
                ]
            )
            let paths = LaunchServicesStoreParser.containerPaths(
                forBundleIdentifier: "com.apple.CarPlayWallpaper", in: store)
            XCTAssertEqual(
                paths,
                ["/var/mobile/Containers/Data/Application/\(targetUUID)"],
                "布局 \(label) 应精确命中目标容器并剥除 /private 与尾斜杠"
            )
        }
    }

    // MARK: - worse_query Caches 崩溃安全交换与异常残留修复测试

    func testWorseQueryCacheSwapPreservesOriginalFilesAndRepairsStaleSymlink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cw-swap-\(UUID().uuidString)", isDirectory: true)
        let libraryDir = root.appendingPathComponent("Library", isDirectory: true)
        let cachesDir = libraryDir.appendingPathComponent("Caches", isDirectory: true)
        let targetDir = root.appendingPathComponent("TargetContainer", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let keepFile = cachesDir.appendingPathComponent("important.dat")
        let keepData = Data("do-not-lose-me".utf8)
        try keepData.write(to: keepFile)

        var observedSymlinkDestination: String?
        let tokenHandle: Int64 = try WorseQueryCacheSwap.withSwappedCaches(
            libraryPath: libraryDir.path,
            targetPath: targetDir.path
        ) {
            observedSymlinkDestination = try FileManager.default.destinationOfSymbolicLink(
                atPath: cachesDir.path)
            return 77
        }
        XCTAssertEqual(tokenHandle, 77)
        XCTAssertEqual(observedSymlinkDestination, targetDir.path)
        // 退出后原 Caches 必须已恢复为普通文件夹，且内部文件丝毫无损
        XCTAssertEqual(try Data(contentsOf: keepFile), keepData)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: libraryDir.appendingPathComponent(WorseQueryCacheSwap.markerFileName).path))

        // 模拟外部残留符号链接状态并验证 resetAccessCache 无损修复
        let preserved = libraryDir.appendingPathComponent(WorseQueryCacheSwap.preservedCachesName)
        try FileManager.default.moveItem(at: cachesDir, to: preserved)
        XCTAssertEqual(symlink(targetDir.path, cachesDir.path), 0)

        let steps = try WorseQueryCacheSwap.resetAccessCache(atLibraryPath: libraryDir.path)
        XCTAssertFalse(steps.isEmpty)
        XCTAssertEqual(try Data(contentsOf: keepFile), keepData)
    }

    // MARK: - 沙盒句柄有界 LRU 池与多级容器定位器测试

    func testSandboxHandleLimiterEvictsLeastRecentlyUsedHandles() {
        final class ReleasedBox: @unchecked Sendable {
            let lock = NSLock()
            var handles: [Int64] = []
            func append(_ h: Int64) {
                lock.lock()
                handles.append(h)
                lock.unlock()
            }
        }
        let released = ReleasedBox()
        let limiter = SandboxHandleLimiter(maxPrimaryHandles: 2, maxExtraHandles: 2) { h in
            released.append(h)
        }
        limiter.insert(10, for: "/a")
        limiter.insert(20, for: "/b")
        XCTAssertTrue(limiter.touch("/a"))  // /b 变为最久未用
        limiter.insert(30, for: "/c")  // 应淘汰 /b (20)
        XCTAssertEqual(released.handles, [20])

        limiter.holdExtra(101)
        limiter.holdExtra(102)
        limiter.holdExtra(103)
        XCTAssertEqual(released.handles, [20, 101])

        limiter.releaseAll()
        XCTAssertEqual(Set(released.handles), [20, 101, 10, 30, 102, 103])
    }

    func testContainerLocatorVerifiesTargetAndRejectsSpoofedContainers() throws {
        let suiteName = "cw-locator-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let decoyUUID = "11111111-1111-1111-1111-111111111111"
        let realUUID = "22222222-2222-2222-2222-222222222222"
        let decoyContainer = "/var/mobile/Containers/Data/Application/\(decoyUUID)"
        let realContainer = "/var/mobile/Containers/Data/Application/\(realUUID)"

        let syntheticStore = LaunchServicesStoreParser.makeSyntheticStore(appEntries: [
            ("com.apple.mobilesafari", decoyContainer),
            ("com.apple.CarPlayWallpaper", realContainer),
        ])

        let locator = CarPlayContainerLocator(defaults: defaults, scanBudgetSeconds: 3.0)
        let callbacks = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: nil,
            enumerateContainerManager: { [] },
            readContainerIdentifier: { path in
                if path == decoyContainer { return "com.apple.mobilesafari" }
                if path == realContainer { return "com.apple.CarPlayWallpaper" }
                return nil
            },
            fastVolumeScan: { _ in
                (
                    directContainers: [],
                    launchServicesStores: [
                        "/private/var/mobile/Containers/Data/InternalDaemon/lsd/Library/Caches/com.apple.LaunchServices-1.csstore"
                    ],
                    candidateContainers: [decoyContainer, realContainer]
                )
            },
            statDirectoryIdentity: { path in
                if path == decoyContainer { return .init(device: 1, inode: 100) }
                if path == realContainer { return .init(device: 1, inode: 200) }
                return nil
            },
            hasWallpaperCacheSubdirectory: { path in path == realContainer },
            readLaunchServicesStore: { _ in syntheticStore }
        )

        let resolved = try locator.resolve(using: callbacks)
        XCTAssertEqual(resolved.containerPath, realContainer)
        XCTAssertEqual(
            resolved.cacheDirectoryPath,
            "\(realContainer)/\(WallpaperWhitelist.cacheRelativePath)"
        )
        XCTAssertEqual(resolved.discoverySource, "launchservices-csstore")
    }

    func testAdditional273BuildGatesAndDemoFixtureBootstrap() throws {
        // 27.3 beta 1 (24C5037i) 仍放行 worse_query；27.3 RC/正式版 (24C69) 与 27.4 (24D5012a) 均拦截
        XCTAssertTrue(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 27, minor: 3, patch: 0, build: "24C5037i")))
        XCTAssertFalse(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 27, minor: 3, patch: 0, build: "24C69")))
        XCTAssertFalse(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 27, minor: 4, patch: 0, build: "24D5012a")))
        XCTAssertEqual(
            WallpaperRoutePolicy.normalizedUIPreference(
                .worseQueryOnly, for: OSBuildVersion(major: 17, minor: 7)),
            .automatic
        )

        let demoDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cw-demo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: demoDir) }
        let registry = WallpaperRuntimeBootstrap.makeDemoFixtureRegistry(in: demoDir)
        let store = WallpaperBackupStore(rootDirectory: demoDir.appendingPathComponent("store"))
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store)
        let env = WallpaperRuntimeBootstrap.currentEnvironment(registry: registry)
        guard case .probePass(.direct, _, let entries) = engine.probe(environment: env) else {
            XCTFail("演示夹具注册表应返回完整 12 文件 probePass")
            return
        }
        XCTAssertEqual(entries.count, 12)
    }
}

/// 可注入写入失败 / 静默损坏的内存仿真提供者（用于验证回滚 100% 生效）。
private final class FaultInjectingProvider: WallpaperAccessProvider, @unchecked Sendable {
    let route: WallpaperAccessRoute = .direct
    let enforcesCanonicalContainerRoot = false
    private let cacheDirectory: String
    private let lock = NSLock()
    private var files: [String: Data]
    private var lockedFiles: Set<String> = []
    private var failReplaceOnFileName: String?
    private var corruptFirstWriteForFileName: String?

    init(
        cacheDirectory: String,
        files: [String: Data],
        failReplaceOnFileName: String? = nil,
        corruptFirstWriteForFileName: String? = nil
    ) {
        self.cacheDirectory = cacheDirectory
        self.files = files
        self.failReplaceOnFileName = failReplaceOnFileName
        self.corruptFirstWriteForFileName = corruptFirstWriteForFileName
    }

    func snapshotFiles() -> [String: Data] {
        lock.lock()
        defer { lock.unlock() }
        return files
    }

    func locateCacheDirectory() throws -> String { cacheDirectory }
    func cacheDirectoryExists(at directoryPath: String) throws -> Bool { directoryPath == cacheDirectory }

    func listFileNames(in directoryPath: String) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(files.keys).sorted()
    }

    func readFile(at filePath: String) throws -> Data {
        let name = (filePath as NSString).lastPathComponent
        lock.lock()
        defer { lock.unlock() }
        guard let data = files[name] else {
            throw WallpaperAccessError.ioFailed(stage: "read", detail: "ENOENT")
        }
        return data
    }

    func replaceFile(at filePath: String, with data: Data) throws {
        let name = (filePath as NSString).lastPathComponent
        lock.lock()
        defer { lock.unlock() }
        if failReplaceOnFileName == name {
            failReplaceOnFileName = nil
            throw WallpaperAccessError.ioFailed(stage: "write", detail: "injected ENOSPC")
        }
        var stored = data
        if corruptFirstWriteForFileName == name, !stored.isEmpty {
            corruptFirstWriteForFileName = nil
            stored[0] ^= 0xFF
        }
        files[name] = stored
    }

    func deleteFile(at filePath: String) throws {
        let name = (filePath as NSString).lastPathComponent
        lock.lock()
        defer { lock.unlock() }
        files.removeValue(forKey: name)
    }

    func isFileLocked(at filePath: String) throws -> Bool {
        let name = (filePath as NSString).lastPathComponent
        lock.lock()
        defer { lock.unlock() }
        return lockedFiles.contains(name)
    }

    func setFileLocked(_ locked: Bool, at filePath: String) throws {
        let name = (filePath as NSString).lastPathComponent
        lock.lock()
        defer { lock.unlock() }
        if locked { lockedFiles.insert(name) } else { lockedFiles.remove(name) }
    }
}

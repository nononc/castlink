import CarPlayWallpaperCore
import Foundation
import XCTest

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class SandboxProvidersAndEdgeCasesTests: XCTestCase {

    // MARK: - 1. WorseQueryWallpaperProvider 全链路（旗标协商、自动修复、事务读写恢复）

    @MainActor
    func testWorseQueryProviderFlagNegotiationAutoRepairAndFullTransaction() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wq-e2e-\(UUID().uuidString)", isDirectory: true)
        let groupRoot = root.appendingPathComponent("AppGroup", isDirectory: true)
        let groupCaches = groupRoot.appendingPathComponent("Library/Caches", isDirectory: true)
        let containerRoot = root.appendingPathComponent("CarPlayContainer", isDirectory: true)
        let cacheDir = containerRoot.appendingPathComponent(
            WallpaperWhitelist.cacheRelativePath, isDirectory: true)
        let storageDir = root.appendingPathComponent("BackupStore", isDirectory: true)
        try FileManager.default.createDirectory(at: groupCaches, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 在 App Group 原 Caches 中放入哨兵文件，验证无数次 worse_query 交换后依然完好
        let sentinelURL = groupCaches.appendingPathComponent("user-cache.bin")
        let sentinelBytes = Data("preserve-group-cache".utf8)
        try sentinelBytes.write(to: sentinelURL)

        let lightName = "CARWallpaperDynamic-Light-16.cpbitmap"
        let darkName = "CARWallpaperDynamic-Dark-16.cpbitmap"
        let origLight = try CPBitmapTemplate.makeValidCPBitmap(width: 24, height: 16, fillByte: 0x22)
        let origDark = try CPBitmapTemplate.makeValidCPBitmap(width: 24, height: 16, fillByte: 0x44)
        try origLight.write(to: cacheDir.appendingPathComponent(lightName))
        try origDark.write(to: cacheDir.appendingPathComponent(darkName))

        // 故意先在 App Group Library 下制造一次异常残留符号链接，验证 issueOnce 自动修复
        let preserved = groupRoot.appendingPathComponent("Library/" + WorseQueryCacheSwap.preservedCachesName)
        try FileManager.default.moveItem(at: groupCaches, to: preserved)
        XCTAssertEqual(symlink(containerRoot.path, groupCaches.path), 0)

        final class WQSimState: @unchecked Sendable {
            let lock = NSLock()
            var nextHandle: Int64 = 100
            var openableWithStandardFlags = false
            var grantedPaths = Set<String>()
            var releasedHandles: [Int64] = []

            func issue(altFlags: Bool, targetFromSymlink: String?) -> Int64 {
                lock.lock()
                defer { lock.unlock() }
                let h = nextHandle
                nextHandle += 1
                // 模拟 iOS 27 下首次标准旗标签出的令牌打不开目标，切换到备用旗标才真正解锁
                if altFlags || openableWithStandardFlags, let target = targetFromSymlink {
                    grantedPaths.insert(target)
                }
                return h
            }

            func isOpenable(_ path: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return grantedPaths.contains(path)
            }

            func release(_ h: Int64) {
                lock.lock()
                releasedHandles.append(h)
                lock.unlock()
            }
        }

        let state = WQSimState()
        let groupCachesSymlinkPath = groupCaches.path
        let backend = WorseQueryRuntimeBackend(
            osMajorVersion: { 27 },
            entitledAppGroups: { ["group.org.castlink.test"] },
            resolveAppGroupRoot: { id in id == "group.org.castlink.test" ? groupRoot.path : nil },
            issueToken: { _, alt, _ in
                let linkTarget = try? FileManager.default.destinationOfSymbolicLink(
                    atPath: groupCachesSymlinkPath)
                return state.issue(altFlags: alt, targetFromSymlink: linkTarget)
            },
            releaseHandle: { h in state.release(h) },
            pathExists: { path in FileManager.default.fileExists(atPath: path) },
            isPathOpenable: { path in
                let canonical = Hotd0gBookmarkCodec.canonicalMobilePath(path)
                return state.isOpenable(canonical) && POSIXSafeFileOps.isPathOpenable(path)
            },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in WallpaperWhitelist.targetContainerIdentifier },
            fastVolumeScan: { _ in ([], [], []) }
        )

        let locator = CarPlayContainerLocator()
        let customCallbacks = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: nil,
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in WallpaperWhitelist.targetContainerIdentifier },
            fastVolumeScan: { _ in ([], [], []) },
            statDirectoryIdentity: { p in CarPlayContainerLocator.defaultStatDirectoryIdentity(p) },
            hasWallpaperCacheSubdirectory: { _ in true },
            readLaunchServicesStore: { _ in nil }
        )
        // 为测试本地临时目录，使用自定义回调返回临时 cacheDir
        let provider = WorseQueryWallpaperProvider(
            locator: locator,
            backend: backend,
            enforcesCanonicalContainerRoot: false,
            customLocatorCallbacks: customCallbacks,
            maxHandles: 8
        )

        XCTAssertEqual(provider.entitledAppGroups(), ["group.org.castlink.test"])
        XCTAssertTrue(provider.grantDirectory(cacheDir.path))
        // 原 App Group Caches 必须已自动修复还原，哨兵文件完好无损
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinelBytes)
        // 首次标准旗标失败后其句柄必须已被及时释放
        XCTAssertFalse(state.releasedHandles.isEmpty)

        // 手动执行 resetAccessCache 同样正常
        let resetSteps = try provider.resetAccessCache()
        XCTAssertFalse(resetSteps.isEmpty)

        // 验证 Provider 读写、锁定、替换、删除及越界拒绝
        XCTAssertTrue(try provider.cacheDirectoryExists(at: cacheDir.path))
        let listed = try provider.listFileNames(in: cacheDir.path)
        XCTAssertEqual(Set(listed), [lightName, darkName])
        XCTAssertEqual(try provider.readFile(at: cacheDir.appendingPathComponent(lightName).path), origLight)
        XCTAssertFalse(try provider.isFileLocked(at: cacheDir.appendingPathComponent(lightName).path))
        try provider.setFileLocked(false, at: cacheDir.appendingPathComponent(lightName).path)

        XCTAssertThrowsError(try provider.readFile(at: cacheDir.path + "/../evil.cpbitmap"))

        // 接入事务引擎跑完整替换与恢复
        let registry = WallpaperProviderRegistry(initial: [provider])
        let store = WallpaperBackupStore(rootDirectory: storageDir)
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store)

        let newLight = try CPBitmapTemplate.makeValidCPBitmap(width: 24, height: 16, fillByte: 0x99)
        _ = try store.stageReplacement(fileName: lightName, data: newLight)

        let applyReport = engine.applyStagedChanges(
            route: .worseQuery,
            cacheDirectory: cacheDir.path,
            lockAfterWrite: true
        )
        XCTAssertTrue(applyReport.succeeded)
        XCTAssertEqual(
            try Data(contentsOf: cacheDir.appendingPathComponent(lightName)),
            newLight
        )

        let restoreReport = engine.restoreOriginals(
            route: .worseQuery,
            cacheDirectory: cacheDir.path,
            fileNames: [lightName]
        )
        XCTAssertTrue(restoreReport.succeeded)
        XCTAssertEqual(
            try Data(contentsOf: cacheDir.appendingPathComponent(lightName)),
            origLight
        )

        try provider.deleteFile(at: cacheDir.appendingPathComponent(darkName).path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent(darkName).path))
        provider.invalidateState()
    }

    // MARK: - 2. Hotd0gCarrierStore 与 Hotd0gWallpaperProvider 三级回退（Photos -> LocalStorage fid 步进 -> Plain）

    @MainActor
    func testHotd0gCarrierStoreAndThreeStageFallbackIncludingInodeWalk() throws {
        let suiteName = "hd-e2e-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hd-fs-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("Documents", isDirectory: true)
        let mobileRoot = root.appendingPathComponent("mobile", isDirectory: true)
        let containersDir = mobileRoot.appendingPathComponent(
            "Containers/Data/Application", isDirectory: true)
        let targetContainer = containersDir.appendingPathComponent(
            "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", isDirectory: true)
        let cacheDir = targetContainer.appendingPathComponent(
            WallpaperWhitelist.cacheRelativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sampleName = "CARWallpaperOcean-Dark.cpbitmap"
        let sampleCPB = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x5A)
        try sampleCPB.write(to: cacheDir.appendingPathComponent(sampleName))

        let validFPID = "fp:/TestCarrierBlob+Slash/Here==/com.apple.FileProvider.LocalStorage/dom/item1"
        let validCarrierBM = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: Hotd0gBookmarkCodec.fileProviderItemKey, type: 0x0101, payload: Data(validFPID.utf8)),
            (key: Hotd0gBookmarkCodec.sandboxExtensionReadWriteKey, type: 0x0201, payload: Data("ext".utf8)),
        ])
        let nonFPBookmark = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: 0x1004, type: 0x0101, payload: Data("plain-file-bookmark".utf8)),
            (key: Hotd0gBookmarkCodec.sandboxExtensionReadWriteKey, type: 0x0201, payload: Data("ext".utf8)),
        ])

        final class HDSimState: @unchecked Sendable {
            enum Mode {
                case photosWorks
                case fidInodeWalkWorks
                case plainBookmarkWorks
                case allFail
            }
            let lock = NSLock()
            var mode: Mode = .photosWorks
            var connectionOK = true
            var nextHandle: Int64 = 10
            var openablePaths = Set<String>()
            var extraReleased: [Int64] = []

            func consume() -> Int64 {
                lock.lock()
                defer { lock.unlock() }
                let h = nextHandle
                nextHandle += 1
                return h
            }
        }

        let state = HDSimState()
        let canonicalMobileRoot = Hotd0gBookmarkCodec.canonicalMobilePath(mobileRoot.path)
        let canonicalCacheDir = Hotd0gBookmarkCodec.canonicalMobilePath(cacheDir.path)

        // 构建虚拟目录树 inode 映射（用于验证 stat 被沙盒拒绝时的自顶向下 fid=<inode> 步进！）
        var virtualInodeOfPath: [String: UInt64] = [canonicalMobileRoot: 7]
        var virtualChildrenOfDir: [String: [(name: String, inode: UInt64)]] = [:]
        let relComps = (canonicalCacheDir as NSString).pathComponents.dropFirst(
            (canonicalMobileRoot as NSString).pathComponents.count)
        var cursorPath = canonicalMobileRoot
        var nextIno: UInt64 = 500
        for comp in relComps {
            let childPath = (cursorPath as NSString).appendingPathComponent(comp)
            let ino = nextIno
            nextIno += 1
            virtualInodeOfPath[childPath] = ino
            virtualChildrenOfDir[cursorPath, default: []].append((comp, ino))
            cursorPath = childPath
        }
        let targetCacheInode = try XCTUnwrap(virtualInodeOfPath[canonicalCacheDir])
        virtualChildrenOfDir[Hotd0gBookmarkCodec.canonicalMobilePath(containersDir.path)] = [
            ("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", 999)
        ]
        let immutableChildren = virtualChildrenOfDir

        let backend = Hotd0gRuntimeBackend(
            connect: {
                state.lock.lock()
                let ok = state.connectionOK
                state.lock.unlock()
                return ok ? (true, nil, false, nil) : (false, "NSCocoaErrorDomain (4097)", true, "签名包名不一致")
            },
            resetConnection: {},
            createBookmark: { url, _ in
                if url.path.contains("PlainOnly") || url.path == canonicalCacheDir {
                    return .success(nonFPBookmark)
                }
                return .success(validCarrierBM)
            },
            resolveBookmark: { bm, _ in
                let fpid = Hotd0gBookmarkCodec.recordData(
                    in: bm, forKey: Hotd0gBookmarkCodec.fileProviderItemKey
                ).flatMap { String(data: $0, encoding: .utf8) }

                state.lock.lock()
                let currentMode = state.mode
                state.lock.unlock()

                switch currentMode {
                case .photosWorks:
                    if let fpid,
                        fpid.contains(Hotd0gBookmarkCodec.photosProviderIdentifier)
                            || fpid.contains("fid=")
                    {
                        return Hotd0gBookmarkResolution(
                            ok: true,
                            scope: Data("rw-scope".utf8),
                            resolvedPath: canonicalCacheDir,
                            promiseScope: Data("p-scope".utf8),
                            originalScope: Data("o-scope".utf8)
                        )
                    }
                    return Hotd0gBookmarkResolution(ok: true, scope: Data("dir-scope".utf8))

                case .fidInodeWalkWorks:
                    guard let fpid else {
                        return Hotd0gBookmarkResolution(ok: false, error: "not fp")
                    }
                    if fpid.contains(Hotd0gBookmarkCodec.photosProviderIdentifier) {
                        return Hotd0gBookmarkResolution(ok: false, error: "Photos refused")
                    }
                    if fpid.hasSuffix("/fid=7") {
                        return Hotd0gBookmarkResolution(
                            ok: true, scope: Data("boot-scope".utf8), resolvedPath: canonicalMobileRoot)
                    }
                    if fpid.hasSuffix("/fid=\(targetCacheInode)") {
                        state.lock.lock()
                        state.openablePaths.insert(canonicalCacheDir)
                        state.lock.unlock()
                        return Hotd0gBookmarkResolution(
                            ok: true, scope: Data("target-fid-scope".utf8), resolvedPath: canonicalCacheDir)
                    }
                    if fpid.contains("/fid=") {
                        return Hotd0gBookmarkResolution(ok: true, scope: Data("step-scope".utf8))
                    }
                    return Hotd0gBookmarkResolution(ok: false, error: "unknown fid")

                case .plainBookmarkWorks:
                    if fpid == nil {
                        // 验证发出的普通书签确实已剥离 0xF080 内嵌扩展
                        let leakedExt = Hotd0gBookmarkCodec.recordData(
                            in: bm, forKey: Hotd0gBookmarkCodec.sandboxExtensionReadWriteKey)
                        if leakedExt != nil {
                            return Hotd0gBookmarkResolution(ok: false, error: "extension was not stripped!")
                        }
                        state.lock.lock()
                        state.openablePaths.insert(canonicalCacheDir)
                        state.lock.unlock()
                        return Hotd0gBookmarkResolution(
                            ok: true,
                            scope: Data("plain-scope".utf8),
                            promiseScope: Data("promise".utf8)
                        )
                    }
                    return Hotd0gBookmarkResolution(ok: false, error: "no carrier in plain mode")

                case .allFail:
                    return Hotd0gBookmarkResolution(ok: false, error: "all routes denied")
                }
            },
            consumeScope: { _ in state.consume() },
            releaseHandle: { h in
                state.lock.lock()
                state.extraReleased.append(h)
                state.lock.unlock()
            },
            signingDiagnostics: { ["siriClientBundleID": "org.castlink.test"] },
            hasUbiquityToken: { false },
            documentsDirectoryURL: { docsDir },
            mobileRootPath: canonicalMobileRoot,
            statInode: { _ in nil },  // 强制模拟沙盒拒绝直接 lstat，触发 fid=1..512 探测与逐级目录步进！
            readDirectoryEntriesWithInodes: { dir in immutableChildren[dir] },
            isPathOpenable: { path in
                state.lock.lock()
                let explicit = state.openablePaths.contains(path)
                state.lock.unlock()
                return explicit || POSIXSafeFileOps.isPathOpenable(path)
            },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in WallpaperWhitelist.targetContainerIdentifier },
            fastVolumeScan: { _ in ([], [], []) }
        )

        let carrierStore = Hotd0gCarrierStore(
            defaults: defaults, backend: backend, autoSearchCooldownSeconds: 0)

        // 非 FileProvider 书签应被拒绝
        let badPick = carrierStore.savePickedFolderURL(URL(fileURLWithPath: "/tmp/PlainOnly"))
        if case .success = badPick {
            XCTFail("缺少 0x2070 标识的书签必须被拒绝")
        }

        // 自动从应用自身 Documents 锚点发现载体
        XCTAssertTrue(carrierStore.hasCarrier())
        XCTAssertNotNil(carrierStore.carrierSourceDescription())

        // 手选目录覆盖保存
        let goodPick = carrierStore.savePickedFolderURL(URL(fileURLWithPath: "/tmp/OnMyiPhoneFolder"))
        XCTAssertEqual(try goodPick.get(), "OnMyiPhoneFolder")

        let provider = Hotd0gWallpaperProvider(
            carrierStore: carrierStore,
            backend: backend,
            enforcesCanonicalContainerRoot: false,
            failureCooldownSeconds: 0.2,
            maxHandles: 8
        )
        XCTAssertEqual(provider.signingDiagnostics()["siriClientBundleID"], "org.castlink.test")

        // 阶段 2 验证：Photos 被拒时自动通过 fid=7 根探测 + 多级目录步进拿到 fid=<targetCacheInode>
        state.mode = .fidInodeWalkWorks
        state.openablePaths.removeAll()
        XCTAssertTrue(provider.grantPath(cacheDir.path))
        XCTAssertTrue(provider.statusSummary().contains("LocalStorage fid=\(targetCacheInode)"))

        // 阶段 3 验证：清除载体且禁用自动载体时，iOS 16/17 普通书签直解成功且自动剥离扩展
        provider.invalidateState()
        carrierStore.clearSavedCarrier()
        var noCarrierBackend = backend
        noCarrierBackend.documentsDirectoryURL = { nil }
        let plainCarrierStore = Hotd0gCarrierStore(
            defaults: defaults, backend: noCarrierBackend, autoSearchCooldownSeconds: 600)
        let plainProvider = Hotd0gWallpaperProvider(
            carrierStore: plainCarrierStore,
            backend: noCarrierBackend,
            enforcesCanonicalContainerRoot: false,
            failureCooldownSeconds: 0.5
        )
        state.mode = .plainBookmarkWorks
        state.openablePaths.removeAll()
        XCTAssertTrue(plainProvider.grantPath(cacheDir.path))
        XCTAssertTrue(plainProvider.statusSummary().contains("普通书签"))

        // 验证连接实测与失败冷却
        state.mode = .photosWorks
        let testRes = provider.testConnectionAndListing(targetDirectory: containersDir.path)
        XCTAssertTrue(testRes.ok)
        XCTAssertEqual(testRes.containerCount, 1)

        state.connectionOK = false
        let failConn = provider.testConnectionAndListing(targetDirectory: containersDir.path)
        XCTAssertFalse(failConn.ok)
        XCTAssertTrue(failConn.detail.contains("签名包名不一致"))

        // 读写文件接口验证
        state.connectionOK = true
        state.mode = .fidInodeWalkWorks
        XCTAssertTrue(try provider.cacheDirectoryExists(at: cacheDir.path))
        XCTAssertEqual(try provider.listFileNames(in: cacheDir.path), [sampleName])
        XCTAssertEqual(
            try provider.readFile(at: cacheDir.appendingPathComponent(sampleName).path), sampleCPB)
    }

    // MARK: - 3. 主备通道自动故障切换（worse_query 探测失败自动回退 hotd0g 成功）

    func testEngineAutomaticallyFallsBackFromWorseQueryToHotd0gOnProbeFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fallback-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cpb = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x77)
        try cpb.write(to: cacheDir.appendingPathComponent("CARWallpaperFallback-Light.cpbitmap"))

        // worse_query 未拿到任何容器（抛出 containerNotFound），hotd0g 指向有效夹具
        let fastFailLocator = CarPlayContainerLocator(scanBudgetSeconds: 0.05)
        let emptyCallbacks = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in false },
            listContainerParent: nil,
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) },
            statDirectoryIdentity: { _ in nil },
            hasWallpaperCacheSubdirectory: { _ in false },
            readLaunchServicesStore: { _ in nil }
        )
        let failingWQ = WorseQueryWallpaperProvider(
            locator: fastFailLocator, customLocatorCallbacks: emptyCallbacks)
        let workingHotd0g = StubRouteProvider(route: .hotd0g, cacheDir: cacheDir.path)
        let registry = WallpaperProviderRegistry(initial: [failingWQ, workingHotd0g])
        let store = WallpaperBackupStore(rootDirectory: root.appendingPathComponent("store"))

        final class EventCollector: @unchecked Sendable {
            let lock = NSLock()
            var events: [WallpaperDiagnosticEvent] = []
            func append(_ e: WallpaperDiagnosticEvent) {
                lock.lock()
                events.append(e)
                lock.unlock()
            }
        }
        let collector = EventCollector()
        let hooks = WallpaperHostHooks(onDiagnostic: { collector.append($0) })
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store, hooks: hooks)

        let env = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 0, patch: 1, build: "24A340"),
            hasAppGroup: true,
            hasFileProviderCarrier: true,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: true
        )
        let status = engine.probe(environment: env, preference: .automatic)
        guard case .partialSet(let usedRoute, _, let entries) = status else {
            XCTFail("主通道失败后应自动回退 hotd0g 并拿到 partialSet，实际：\(status)")
            return
        }
        XCTAssertEqual(usedRoute, .hotd0g)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(collector.events.contains { $0.message.contains("回退") })
    }

    // MARK: - 4. CarPlayContainerLocator 全层级（缓存命中、TOCTOU 拦截、containermanagerd、父目录直列、fsgetpath 直中）

    func testContainerLocatorAllTiersAndTOCTOUGuards() throws {
        let suite = "locator-tiers-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let uuid1 = "11111111-AAAA-BBBB-CCCC-111111111111"
        let uuid2 = "22222222-AAAA-BBBB-CCCC-222222222222"
        let cont1 = "/var/mobile/Containers/Data/Application/\(uuid1)"
        let cont2 = "/var/mobile/Containers/Data/PluginKitPlugin/\(uuid2)"

        final class CounterBox: @unchecked Sendable {
            var value: UInt64
            init(_ initial: UInt64) { self.value = initial }
            func next() -> UInt64 {
                value += 1
                return value
            }
        }

        // Tier 1: containermanagerd 枚举命中 + 冲突路径剔除
        let locator1 = CarPlayContainerLocator(defaults: defaults)
        let dynamicInode = CounterBox(1001)
        let cb1 = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: nil,
            enumerateContainerManager: {
                [
                    (path: cont1, identifier: "com.apple.CarPlayWallpaper", hasConflict: true),
                    (path: cont2, identifier: "com.apple.CarPlayWallpaper", hasConflict: false),
                ]
            },
            readContainerIdentifier: { p in p == cont2 ? "com.apple.CarPlayWallpaper" : nil },
            fastVolumeScan: { _ in ([], [], []) },
            statDirectoryIdentity: { _ in .init(device: 1, inode: dynamicInode.value) },
            hasWallpaperCacheSubdirectory: { _ in true },
            readLaunchServicesStore: { _ in nil }
        )
        let res1 = try locator1.resolve(using: cb1)
        XCTAssertEqual(res1.containerPath, cont2)
        XCTAssertEqual(res1.discoverySource, "containermanagerd")

        // 会话内缓存复用与 inode 变化后失效重探
        let cachedRes = try locator1.resolve(using: cb1)
        XCTAssertEqual(cachedRes, res1)
        dynamicInode.value = 2002
        let refreshedRes = try locator1.resolve(using: cb1)
        XCTAssertEqual(refreshedRes.containerPath, cont2)

        // Tier 0: 新实例直接从 UserDefaults 记忆路径命中
        let locator0 = CarPlayContainerLocator(defaults: defaults)
        let res0 = try locator0.resolve(using: cb1)
        XCTAssertEqual(res0.discoverySource, "cached-container")

        // Tier 2: hotd0g 父目录直接列举 + 缓存子目录证明（当 xattr 不可读且无冲突时）
        defaults.removePersistentDomain(forName: suite)
        let locator2 = CarPlayContainerLocator(defaults: defaults)
        let cb2 = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: { parent in
                if parent.hasSuffix("/Application") {
                    return ["/private" + cont1]
                }
                return nil
            },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) },
            statDirectoryIdentity: { _ in .init(device: 2, inode: 300) },
            hasWallpaperCacheSubdirectory: { p in p == cont1 },
            readLaunchServicesStore: { _ in nil }
        )
        let res2 = try locator2.resolve(using: cb2)
        XCTAssertEqual(res2.containerPath, cont1)
        XCTAssertEqual(res2.discoverySource, "direct-parent-cache-hit")

        // Tier 4a: fsgetpath 直接命中 wallpaper-images + TOCTOU 设备/inode 篡改拒绝
        defaults.removePersistentDomain(forName: suite)
        let locator4 = CarPlayContainerLocator(defaults: defaults)
        let statCounter = CounterBox(0)
        let cbTOCTOU = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: nil,
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in "com.apple.CarPlayWallpaper" },
            fastVolumeScan: { _ in ([cont1], [], [cont2]) },
            statDirectoryIdentity: { p in
                if p == cont1 {
                    // 模拟授权前后目录 inode 发生替换（TOCTOU 攻击）
                    return .init(device: 1, inode: statCounter.next())
                }
                return .init(device: 1, inode: 888)
            },
            hasWallpaperCacheSubdirectory: { _ in true },
            readLaunchServicesStore: { _ in nil }
        )
        let res4 = try locator4.resolve(using: cbTOCTOU)
        // cont1 因 TOCTOU 被拒绝，自动落到候选 cont2 验身通过
        XCTAssertEqual(res4.containerPath, cont2)
        XCTAssertEqual(res4.discoverySource, "fsgetpath-candidate")

        // defaultReadStableStore 真实磁盘读取校验
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ls-stable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeFile = tempDir.appendingPathComponent("com.apple.LaunchServices-1.csstore")
        let validStore = LaunchServicesStoreParser.makeSyntheticStore(appEntries: [
            ("com.apple.CarPlayWallpaper", cont1)
        ])
        try validStore.write(to: storeFile)
        XCTAssertNotNil(CarPlayContainerLocator.defaultStatDirectoryIdentity(tempDir.path))
        XCTAssertEqual(
            CarPlayContainerLocator.defaultReadStableStore(at: storeFile.path, grantParent: { _ in true }),
            validStore
        )
    }

    // MARK: - 5. 书签嵌套数组重定位、环路防御、POSIX 安全原语与并发备份压力测试

    func testBookmarkNestedArrayAndCyclicTOCHardening() {
        // 构造包含 0x0601 子偏移数组的书签以及自指环路损坏书签
        var baseBM = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: 0x1001, type: 0x0101, payload: Data("child-str".utf8)),
            (
                key: Hotd0gBookmarkCodec.fileProviderItemKey,
                type: 0x0101,
                payload: Data("fp:/Blob123/com.apple.FileProvider.LocalStorage/d/old".utf8)
            ),
        ])
        // 路径穿越必须被直接拦截
        XCTAssertFalse(
            Hotd0gBookmarkCodec.isReachableByHotd0g(
                "/private/var/mobile/Containers/../../../../etc/passwd"))
        XCTAssertNil(
            Hotd0gBookmarkCodec.photosRelativeItem(
                forPath: "/private/var/mobile/Containers/../Library"))
        XCTAssertEqual(
            Hotd0gBookmarkCodec.photosRelativeItem(forPath: "/private/var/mobile"),
            "../../../../.."
        )
        XCTAssertEqual(
            Hotd0gBookmarkCodec.photosRelativeItem(forPath: "/private/var/mobile/Containers"),
            "../../../.."
        )
        XCTAssertEqual(
            Hotd0gBookmarkCodec.photosRelativeItem(forPath: "/private/var/mobile/Media/DCIM"),
            "../../../../../Media/DCIM"
        )
        XCTAssertEqual(
            Hotd0gBookmarkCodec.photosRelativeItem(forPath: "/private/var/mobile/Library/Caches"),
            "../../../../../Library/Caches"
        )

        // 将 TOC 的 next 指针篡改为指向自身（自环路），验证不会死循环且安全拒绝
        let hdr = 48
        let firstTOC = Int(baseBM[hdr]) | (Int(baseBM[hdr + 1]) << 8)
        let nextFieldPos = hdr + firstTOC + 12
        baseBM[nextFieldPos] = UInt8(firstTOC & 0xFF)
        baseBM[nextFieldPos + 1] = UInt8((firstTOC >> 8) & 0xFF)
        XCTAssertNil(
            Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                carrierBookmark: baseBM,
                blob: "Blob123",
                provider: Hotd0gBookmarkCodec.photosProviderIdentifier,
                item: "../../../../Data"
            ))
    }

    func testPOSIXSafeFileOpsAndCPBitmapDiskTrailerEdgeCases() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("posix-edge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 不存在的目录返回 false 而非抛异常
        let missingDir = dir.appendingPathComponent("nope").path
        XCTAssertFalse(try POSIXSafeFileOps.directoryExistsNoFollow(at: missingDir))
        XCTAssertThrowsError(try POSIXSafeFileOps.listFileNamesNoFollow(in: missingDir))

        // 符号链接目录必须被拒绝
        let symDir = dir.appendingPathComponent("symdir").path
        XCTAssertEqual(symlink(dir.path, symDir), 0)
        XCTAssertThrowsError(try POSIXSafeFileOps.directoryExistsNoFollow(at: symDir)) { err in
            XCTAssertEqual(err as? WallpaperAccessError, .symlinkRejected(symDir))
        }

        // 文件体积上限检查与幂等删除
        let validURL = dir.appendingPathComponent("CARWallpaperTest-Light.cpbitmap")
        let validData = try CPBitmapTemplate.makeValidCPBitmap(width: 40, height: 24, alignment: 8, format: 0)
        try POSIXSafeFileOps.replaceFileNoFollow(at: validURL.path, with: validData)
        XCTAssertThrowsError(try POSIXSafeFileOps.readFileNoFollow(at: validURL.path, maxBytes: 16))
        XCTAssertEqual(
            CPBitmapTemplate.pixelSize(at: validURL, expectedByteCount: validData.count),
            WallpaperPixelSize(width: 40, height: 24)
        )
        XCTAssertNil(CPBitmapTemplate.pixelSize(at: validURL, expectedByteCount: validData.count + 1))

        // AspectFill 缩放与偏移边界钳制
        let crop = CPBitmapTemplate.aspectFillRect(
            imageSize: WallpaperPixelSize(width: 1000, height: 2000),
            targetSize: WallpaperPixelSize(width: 1920, height: 1080),
            center: NormalizedCropPoint(x: 0.0, y: 1.0),
            zoom: 2.0
        )
        XCTAssertLessThanOrEqual(crop.x, 0.0)
        XCTAssertGreaterThanOrEqual(crop.x + crop.width, 1920.0)

        try POSIXSafeFileOps.deleteFileNoFollow(at: validURL.path)
        // 对已不存在文件的二次删除幂等返回
        XCTAssertNoThrow(try POSIXSafeFileOps.deleteFileNoFollow(at: validURL.path))
    }

    @MainActor
    func testBackupStoreConcurrencyAndMissingTargetRestoreRollback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("concurrent-store-\(UUID().uuidString)", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = WallpaperBackupStore(rootDirectory: storeDir)
        let slots = ["Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta"]

        // 12 个并发任务同时向同一个 WallpaperBackupStore 写入首次原图与暂存数据，验证无数据竞争且 12 条完整落盘
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (idx, slot) in slots.enumerated() {
                for appearance in ["Light", "Dark"] {
                    let name = "CARWallpaper\(slot)-\(appearance).cpbitmap"
                    let payload = try CPBitmapTemplate.makeValidCPBitmap(
                        width: 16, height: 16, fillByte: UInt8(idx * 10 + (appearance == "Light" ? 1 : 2)))
                    group.addTask {
                        _ = try store.recordOriginalIfMissing(
                            fileName: name, data: payload, wasLocked: false)
                        _ = try store.stageReplacement(fileName: name, data: payload)
                    }
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(store.listOriginals().count, 12)
        XCTAssertEqual(store.stagedFileNames().count, 12)
        store.clearAllStaged()
        XCTAssertTrue(store.stagedFileNames().isEmpty)

        // 非法文件名与非 cpbitmap 数据必须被拒绝
        XCTAssertThrowsError(
            try store.recordOriginalIfMissing(
                fileName: "../bad.cpbitmap", data: Data([1, 2]), wasLocked: false))
        XCTAssertThrowsError(
            try store.stageReplacement(
                fileName: "CARWallpaperAlpha-Light.cpbitmap", data: Data("not-cpbitmap".utf8)))

        // 验证系统删除了原缓存文件后的恢复回滚：第 1 个原本不存在的文件写完后第 2 个写入失败，回滚必须将新创建的第 1 个文件一并清理
        let file1 = "CARWallpaperAlpha-Light.cpbitmap"
        let file2 = "CARWallpaperAlpha-Dark.cpbitmap"
        let failingRestoreProvider = RestoreFaultProvider(
            cacheDir: cacheDir.path,
            failOnFileName: file2
        )
        let registry = WallpaperProviderRegistry(initial: [failingRestoreProvider])
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store)
        let report = engine.restoreOriginals(
            route: .direct,
            cacheDirectory: cacheDir.path,
            fileNames: [file1, file2]
        )
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.rolledBack)
        XCTAssertTrue(failingRestoreProvider.files.isEmpty)
    }

    func testRoutePolicyExhaustivePreferencesAndUnavailableReasons() {
        // preferHotd0g 在双通道可用时主选 hotd0g、回退 worse_query
        let dualEnv = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 1, patch: 0, build: "24B80"),
            hasAppGroup: true,
            hasFileProviderCarrier: true,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: true
        )
        if case .use(let primary, let fallback, _) = WallpaperRoutePolicy.decide(
            environment: dualEnv, preference: .preferHotd0g)
        {
            XCTAssertEqual(primary, .hotd0g)
            XCTAssertEqual(fallback, .worseQuery)
        } else {
            XCTFail("preferHotd0g 应返回主 hotd0g + 备 worse_query")
        }

        // preferHotd0g 在无载体但有 App Group 时自动退回 worse_query
        let noCarrierButWQ = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 1, patch: 0, build: "24B80"),
            hasAppGroup: true,
            hasFileProviderCarrier: false,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: true
        )
        if case .use(let primary, let fallback, _) = WallpaperRoutePolicy.decide(
            environment: noCarrierButWQ, preference: .preferHotd0g)
        {
            XCTAssertEqual(primary, .worseQuery)
            XCTAssertNil(fallback)
        } else {
            XCTFail("hotd0g 缺载体时应退回可用的 worse_query")
        }

        // worseQueryOnly 在缺少 App Group 或未注册时分别返回对应原因
        let missingGroup = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 26, minor: 5),
            hasAppGroup: false,
            hasRegisteredWorseQueryProvider: true
        )
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: missingGroup, preference: .worseQueryOnly),
            .unavailable(reason: .missingAppGroup)
        )
        let unregisteredWQ = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 26, minor: 5),
            hasAppGroup: true,
            hasRegisteredWorseQueryProvider: false
        )
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: unregisteredWQ, preference: .worseQueryOnly),
            .unavailable(reason: .providerNotRegistered(.worseQuery))
        )
        XCTAssertFalse(WallpaperRouteUnavailableReason.missingAppGroup.summary.isEmpty)
        XCTAssertFalse(WallpaperRouteUnavailableReason.worseQueryPatched.summary.isEmpty)
        XCTAssertFalse(
            WallpaperRouteUnavailableReason.providerNotRegistered(.hotd0g).summary.isEmpty)
    }

    // MARK: - 6. 事务引擎异常分支、缓存交换灾难恢复、嵌套数组书签与自动载体全分支测试

    @MainActor
    func testTransactionEngineExhaustiveErrorAndEdgeBranches() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-edges-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let direct = DirectPOSIXWallpaperProvider(
            cacheDirectoryPath: cacheDir.path, enforcesCanonicalContainerRoot: false)
        let registry = WallpaperProviderRegistry(initial: [direct])
        let store = WallpaperBackupStore(rootDirectory: storeDir)

        final class BusyFlag: @unchecked Sendable {
            var busy = false
        }
        let flag = BusyFlag()
        let engine = WallpaperTransactionEngine(
            registry: registry,
            backupStore: store,
            hooks: WallpaperHostHooks(isHostBusy: { flag.busy }, hostBusyMessage: "忙碌拦截")
        )
        let directEnv = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 0),
            hasDirectAccess: true
        )

        // 1. 缓存目录尚未创建 -> emptyCache
        XCTAssertEqual(
            engine.probe(environment: directEnv),
            .emptyCache(route: .direct, cacheDirectory: cacheDir.path)
        )

        // 2. 目录已创建但仅含损坏文件与非白名单文件 -> 跳过损坏并报 emptyCache
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try Data("bad".utf8).write(
            to: cacheDir.appendingPathComponent("CARWallpaperBad-Light.cpbitmap"))
        try Data("ignore".utf8).write(to: cacheDir.appendingPathComponent("notes.txt"))
        XCTAssertEqual(
            engine.probe(environment: directEnv),
            .emptyCache(route: .direct, cacheDirectory: cacheDir.path)
        )
        try FileManager.default.removeItem(
            at: cacheDir.appendingPathComponent("CARWallpaperBad-Light.cpbitmap"))

        // 3. 无暂存修改时调用 applyStagedChanges -> 失败并提示 noChangesStaged
        let noStaged = engine.applyStagedChanges(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertFalse(noStaged.succeeded)

        // 4. 未注册的路由 -> providerNotRegistered
        let missingRouteReport = engine.applyStagedChanges(
            route: .worseQuery, cacheDirectory: cacheDir.path)
        XCTAssertFalse(missingRouteReport.succeeded)
        let missingRestoreReport = engine.restoreOriginals(
            route: .worseQuery, cacheDirectory: cacheDir.path)
        XCTAssertFalse(missingRestoreReport.succeeded)

        // 5. 尚无首次原图备份时恢复 -> 失败并记录 manifestMissing
        let emptyRestore = engine.restoreOriginals(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertFalse(emptyRestore.succeeded)

        // 6. 投屏忙碌时拦截恢复
        flag.busy = true
        let busyRestore = engine.restoreOriginals(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertFalse(busyRestore.succeeded)
        flag.busy = false

        // 7. 暂存后目标文件在应用前已被移除 -> targetFileMissing；以及 lockAfterWrite = false 正常完成
        let name = "CARWallpaperSolo-Light.cpbitmap"
        let valid = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x66)
        _ = try store.stageReplacement(fileName: name, data: valid)
        let missingTarget = engine.applyStagedChanges(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertFalse(missingTarget.succeeded)

        try valid.write(to: cacheDir.appendingPathComponent(name))
        let unlockedApply = engine.applyStagedChanges(
            route: .direct, cacheDirectory: cacheDir.path, lockAfterWrite: false)
        XCTAssertTrue(unlockedApply.succeeded)

        // 注销提供者分支覆盖
        registry.unregister(.direct)
        XCTAssertFalse(registry.registeredRoutes().contains(.direct))
    }

    func testWorseQueryCacheSwapCrashRecoveryQuarantineAndThrownOperation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swap-crash-\(UUID().uuidString)", isDirectory: true)
        let libDir = root.appendingPathComponent("Library", isDirectory: true)
        let cachesDir = libDir.appendingPathComponent("Caches", isDirectory: true)
        let targetDir = root.appendingPathComponent("Target", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 不存在的目录调用 recoverIfNeeded 返回 true
        XCTAssertTrue(WorseQueryCacheSwap.recoverIfNeeded(atLibraryPath: libDir.path))

        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let markerDataFile = cachesDir.appendingPathComponent("cached.db")
        try Data("sqlite-bytes".utf8).write(to: markerDataFile)

        // 干净目录调用 recoverIfNeeded 返回 true
        XCTAssertTrue(WorseQueryCacheSwap.recoverIfNeeded(atLibraryPath: libDir.path))

        // 闭包内抛出异常时，原 Caches 依然必须被完整恢复，且错误原样向外抛出
        struct CustomQueryFailure: Error {}
        XCTAssertThrowsError(
            try WorseQueryCacheSwap.withSwappedCaches(
                libraryPath: libDir.path, targetPath: targetDir.path
            ) {
                throw CustomQueryFailure()
            }
        )
        XCTAssertEqual(try Data(contentsOf: markerDataFile), Data("sqlite-bytes".utf8))

        // 模拟写入了损坏的交换标记但 Caches 仍是正常目录：recoverIfNeeded 自动丢弃无效标记
        try Data("corrupt-plist".utf8).write(
            to: libDir.appendingPathComponent(WorseQueryCacheSwap.markerFileName))
        XCTAssertTrue(WorseQueryCacheSwap.recoverIfNeeded(atLibraryPath: libDir.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: libDir.appendingPathComponent(WorseQueryCacheSwap.markerFileName).path))

        // 模拟非普通文件（目录）占据了 .wq-caches-lock 且 Caches 被替换成了普通文件：resetAccessCache 隔离并重建
        let lockPath = libDir.appendingPathComponent(WorseQueryCacheSwap.lockFileName)
        try? FileManager.default.removeItem(at: lockPath)
        try FileManager.default.createDirectory(at: lockPath, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: cachesDir)
        try Data("rogue-file".utf8).write(to: cachesDir)

        let repairActions = try WorseQueryCacheSwap.resetAccessCache(atLibraryPath: libDir.path)
        XCTAssertTrue(repairActions.contains { $0.contains("隔离") })
        var isDir: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cachesDir.path, isDirectory: &isDir)
                && isDir.boolValue)

        for err in [
            WorseQueryCacheSwap.SwapError.invalidLibraryPath("a"),
            .lockBusyOrMalformed("b"),
            .swapSetupFailed("c"),
            .recoveryFailed("d"),
        ] {
            XCTAssertNotNil(err.errorDescription)
        }
    }

    func testBookmarkArrayRecordRemappingAndCloudDocsAutoCarrierDiscovery() throws {
        // 构造带嵌套 0x0601 数组记录的书签，验证重编码后子记录偏移仍然正确可读
        let headerLength: UInt32 = 48
        var bm = Data("book".utf8)
        bm.append(contentsOf: [0, 0, 0, 0])  // size placeholder
        bm.append(contentsOf: [0, 0, 4, 0x10])
        bm.append(contentsOf: [48, 0, 0, 0])
        bm.append(Data(repeating: 0, count: Int(headerLength) - bm.count))

        var body = Data([0, 0, 0, 0])  // first TOC offset placeholder
        // child string record at offset 4 in body
        let childBytes = Data("nested-element".utf8)
        let childOff = UInt32(body.count)
        var cLen = UInt32(childBytes.count).littleEndian
        var cType = Hotd0gBookmarkCodec.utf8StringRecordType.littleEndian
        withUnsafeBytes(of: &cLen) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &cType) { body.append(contentsOf: $0) }
        body.append(childBytes)
        while body.count % 4 != 0 { body.append(0) }

        // array record (0x0601) pointing to childOff
        let arrayOff = UInt32(body.count)
        var aLen = UInt32(4).littleEndian
        var aType = Hotd0gBookmarkCodec.arrayRecordType.littleEndian
        var cOffLE = childOff.littleEndian
        withUnsafeBytes(of: &aLen) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &aType) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &cOffLE) { body.append(contentsOf: $0) }

        // 0x2070 record with non-com provider ID (testing fallback slash split)
        let fpidBytes = Data("fp:/FallbackBlob99/org.example.Provider/d1/itemA".utf8)
        let fpidOff = UInt32(body.count)
        var fLen = UInt32(fpidBytes.count).littleEndian
        withUnsafeBytes(of: &fLen) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &cType) { body.append(contentsOf: $0) }
        body.append(fpidBytes)
        while body.count % 4 != 0 { body.append(0) }

        let tocOff = UInt32(body.count)
        let words: [UInt32] = [
            20 + 2 * 12 - 8, 0xFFFF_FFFE, 1, 0, 2,
            0x2005, arrayOff, 0,
            Hotd0gBookmarkCodec.fileProviderItemKey, fpidOff, 0,
        ]
        for w in words {
            var le = w.littleEndian
            withUnsafeBytes(of: &le) { body.append(contentsOf: $0) }
        }
        var tocLE = tocOff.littleEndian
        withUnsafeBytes(of: &tocLE) { body.replaceSubrange(0..<4, with: $0) }
        bm.append(body)
        var totalLE = UInt32(bm.count).littleEndian
        withUnsafeBytes(of: &totalLE) { bm.replaceSubrange(4..<8, with: $0) }

        XCTAssertEqual(Hotd0gBookmarkCodec.extractCarrierBlob(from: bm), "FallbackBlob99")
        // 无扩展书签调用 strippingSandboxExtensions 原样快速返回
        XCTAssertEqual(Hotd0gBookmarkCodec.strippingSandboxExtensions(from: bm), bm)

        let rebuilt = try XCTUnwrap(
            Hotd0gBookmarkCodec.forgingFileProviderBookmark(
                carrierBookmark: bm,
                blob: "FallbackBlob99",
                provider: Hotd0gBookmarkCodec.photosProviderIdentifier,
                item: "../../../../Data"
            ))
        var outType: UInt32?
        let arrayPayload = try XCTUnwrap(
            Hotd0gBookmarkCodec.recordData(in: rebuilt, forKey: 0x2005, recordTypeOut: &outType))
        XCTAssertEqual(outType, Hotd0gBookmarkCodec.arrayRecordType)
        XCTAssertEqual(arrayPayload.count, 4)

        // 验证 Mobile Documents XPC 引导发现与 File Provider Storage 发现分支
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("hd-autodisc-\(UUID().uuidString)", isDirectory: true)
        let mobileDocs = tmp.appendingPathComponent("Mobile Documents", isDirectory: true)
        let cloudChild = mobileDocs.appendingPathComponent("iCloud~com~apple~Pages", isDirectory: true)
        let sharedGroups = tmp.appendingPathComponent("SharedAppGroup", isDirectory: true)
        let fpStorage = sharedGroups.appendingPathComponent("G1/File Provider Storage", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudChild, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fpStorage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let plainBM = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: 0x1004, type: 0x0101, payload: Data("plain".utf8))
        ])
        let suite = "hd-auto-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fpStoragePath = fpStorage.path
        let immutableBM = bm
        let backend = Hotd0gRuntimeBackend(
            connect: { (true, nil, false, nil) },
            resetConnection: {},
            createBookmark: { url, _ in
                if url.path == fpStoragePath {
                    return .success(immutableBM)
                }
                return .success(plainBM)
            },
            resolveBookmark: { _, _ in
                Hotd0gBookmarkResolution(ok: true, scope: Data("boot".utf8))
            },
            consumeScope: { _ in 55 },
            releaseHandle: { _ in },
            signingDiagnostics: { [:] },
            hasUbiquityToken: { false },
            documentsDirectoryURL: { nil },
            mobileDocumentsPath: mobileDocs.path,
            sharedAppGroupsPath: sharedGroups.path,
            statInode: { p in FileManager.default.fileExists(atPath: p) ? 1 : nil },
            readDirectoryEntriesWithInodes: { _ in nil },
            isPathOpenable: { _ in true },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) }
        )
        let store = Hotd0gCarrierStore(
            defaults: defaults, backend: backend, autoSearchCooldownSeconds: 0)
        let resolved = try XCTUnwrap(store.resolveCarrier())
        XCTAssertEqual(resolved.source, "File Provider Storage")
        XCTAssertEqual(resolved.blob, "FallbackBlob99")

        // 触达默认 live 后端静态属性，验证跨平台初始化无崩溃
        _ = Hotd0gRuntimeBackend.live.signingDiagnostics()
        _ = WorseQueryRuntimeBackend.live.entitledAppGroups()
    }

    func testRoutePolicyRemainingOSMatrixAndDisplayStrings() {
        for r in WallpaperAccessRoute.allCases { XCTAssertFalse(r.displayName.isEmpty) }
        for p in WallpaperRoutePreference.allCases { XCTAssertFalse(p.displayName.isEmpty) }

        XCTAssertEqual(OSBuildVersion(major: 27, minor: 0).versionString, "27.0")
        XCTAssertEqual(OSBuildVersion(major: 27, minor: 2, patch: 1).versionString, "27.2.1")
        XCTAssertTrue(OSBuildVersion(major: 26, minor: 7, patch: 2, build: "23H20").hasNumericBuildSuffix)
        XCTAssertFalse(OSBuildVersion(major: 26, minor: 7, patch: 2, build: "23H5010a").hasNumericBuildSuffix)

        XCTAssertTrue(WallpaperRoutePolicy.supportsWorseQueryOS(OSBuildVersion(major: 26, minor: 2)))
        XCTAssertFalse(WallpaperRoutePolicy.supportsWorseQueryOS(OSBuildVersion(major: 26, minor: 8)))
        XCTAssertTrue(
            WallpaperRoutePolicy.supportsWorseQueryOS(OSBuildVersion(major: 27, minor: 2, patch: 0)))
        XCTAssertTrue(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 27, minor: 2, patch: 1, build: "24B91")))
        XCTAssertFalse(
            WallpaperRoutePolicy.supportsWorseQueryOS(
                OSBuildVersion(major: 27, minor: 2, patch: 1, build: "24B5010b")))
        XCTAssertFalse(
            WallpaperRoutePolicy.supportsWorseQueryOS(OSBuildVersion(major: 27, minor: 2, patch: 2)))

        // failureReason 分支：iOS 26 有 App Group 且注册了 worse_query，但缺少 hotd0g 提供者
        let noProvidersEnv = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 18, minor: 5),
            hasRegisteredHotd0gProvider: false
        )
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: noProvidersEnv, preference: .automatic),
            .unavailable(reason: .providerNotRegistered(.hotd0g))
        )
        let ios26NoGroupNoHD = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 26, minor: 5),
            hasAppGroup: false,
            hasRegisteredWorseQueryProvider: true,
            hasRegisteredHotd0gProvider: false
        )
        XCTAssertEqual(
            WallpaperRoutePolicy.decide(environment: ios26NoGroupNoHD, preference: .automatic),
            .unavailable(reason: .providerNotRegistered(.hotd0g))
        )
    }

    // MARK: - 7. 针对性回归：跨实例 50 轮并发原图备份、清单丢失防覆盖自愈、原子批量暂存与快照清理上限

    func testTwoStoreInstances50RoundsConcurrentBackupAndManifestLossNeverOverwritesOriginal()
        async throws
    {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("two-instances-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let fileA = "CARWallpaperAurora-Light.cpbitmap"
        let fileB = "CARWallpaperAurora-Dark.cpbitmap"
        let dataA = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x11)
        let dataB = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x22)

        // 连续 50 轮：每轮两个独立 WallpaperBackupStore 实例同时写同一个目录，绝不能漏掉任何一条恢复记录
        for round in 0..<50 {
            let dir = base.appendingPathComponent("round-\(round)", isDirectory: true)
            let store1 = WallpaperBackupStore(rootDirectory: dir)
            let store2 = WallpaperBackupStore(rootDirectory: dir)

            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try store1.recordOriginalIfMissing(
                        fileName: fileA, data: dataA, wasLocked: false)
                }
                group.addTask {
                    try store2.recordOriginalIfMissing(
                        fileName: fileB, data: dataB, wasLocked: true)
                }
                for try await _ in group {}
            }

            let observer = WallpaperBackupStore(rootDirectory: dir)
            XCTAssertEqual(
                observer.listVerifiedOriginals().count, 2,
                "第 \(round) 轮双实例并发写入后可恢复原图数量必须为 2"
            )
            let loaded = try observer.loadVerifiedOriginals()
            XCTAssertEqual(loaded.count, 2)
        }

        // 清单丢失或损坏后，再次备份同名图片绝不能覆盖首次原图，且自动自愈重建清单
        let healDir = base.appendingPathComponent("heal", isDirectory: true)
        let store = WallpaperBackupStore(rootDirectory: healDir)
        XCTAssertTrue(
            try store.recordOriginalIfMissing(fileName: fileA, data: dataA, wasLocked: false))
        XCTAssertTrue(
            try store.recordOriginalIfMissing(fileName: fileB, data: dataB, wasLocked: false))

        let manifestURL = store.originalsDirectory.appendingPathComponent("manifest.json")
        try Data("corrupted-json{{{".utf8).write(to: manifestURL, options: .atomic)

        let modifiedA = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xEE)
        let recordedAgain = try store.recordOriginalIfMissing(
            fileName: fileA, data: modifiedA, wasLocked: false)
        XCTAssertFalse(recordedAgain, "清单损坏时也不得覆盖已落盘的首次原图")

        let restored = try store.loadVerifiedOriginals(fileNames: [fileA])
        XCTAssertEqual(restored.first?.1, dataA, "读回的必须是最初备份的 0x11 原图而非 0xEE 修改图")
        XCTAssertEqual(store.listVerifiedOriginals().count, 2)

        // 若磁盘上某个原图文件缺失，界面备份数必须只反映真正可恢复的数量（1 张而非 2 张）
        try FileManager.default.removeItem(
            at: store.originalsDirectory.appendingPathComponent(fileB))
        XCTAssertEqual(store.listVerifiedOriginals().count, 1)
        let allRestorable = try store.loadVerifiedOriginals()
        XCTAssertEqual(allRestorable.map(\.0.fileName), [fileA])
    }

    func testAtomicBatchStagingRollsBackWholeBatchAndSnapshotPruningCapsDiskUsage() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batch-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = WallpaperBackupStore(rootDirectory: dir, maxRetainedSnapshots: 2)
        let dayName = "CARWallpaperDune-Light.cpbitmap"
        let nightName = "CARWallpaperDune-Dark.cpbitmap"
        let oldDay = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x10)
        let oldNight = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x20)
        let newDay = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xAA)

        try store.stageReplacementsAtomically([
            (fileName: dayName, data: oldDay),
            (fileName: nightName, data: oldNight),
        ])
        XCTAssertEqual(try store.readStagedData(fileName: dayName), oldDay)
        XCTAssertEqual(try store.readStagedData(fileName: nightName), oldNight)

        // 新批次中日间合法、夜间数据非法 -> 整批必须拒绝且保留旧日间 + 旧夜间
        XCTAssertThrowsError(
            try store.stageReplacementsAtomically([
                (fileName: dayName, data: newDay),
                (fileName: nightName, data: Data("corrupt-night".utf8)),
            ])
        )
        XCTAssertEqual(try store.readStagedData(fileName: dayName), oldDay)
        XCTAssertEqual(try store.readStagedData(fileName: nightName), oldNight)

        // 植入残留半成品快照目录 + 连续创建 5 个快照 + 1 次中途失败快照，验证自动清理后最多只留 2 个目录
        try store.ensureDirectories()
        let orphanDir = store.snapshotsDirectory.appendingPathComponent("orphan-incomplete")
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: orphanDir.appendingPathComponent(dayName))

        XCTAssertThrowsError(
            try store.createSnapshot(
                kind: .preApplySnapshot,
                files: [
                    (fileName: dayName, data: oldDay, wasLocked: false),
                    (fileName: "../invalid.cpbitmap", data: oldNight, wasLocked: false),
                ]
            )
        )

        for i in 0..<5 {
            let sample = try CPBitmapTemplate.makeValidCPBitmap(
                width: 16, height: 16, fillByte: UInt8(0x30 + i))
            _ = try store.createSnapshot(
                kind: .preApplySnapshot,
                files: [(fileName: dayName, data: sample, wasLocked: false)]
            )
        }
        store.pruneSnapshots()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanDir.path))
        XCTAssertLessThanOrEqual(store.snapshotDirectoryCount(), 2)
    }

    // MARK: - 8. 新一轮 Review 复现测试（问题 1、4、6、7）

    func testIssue1_UbiquityTokenWithoutCloudDocsBookmarkDoesNotFalselyReportCarrierOrWriteAnchor()
        throws
    {
        let suite = "issue1-ubiq-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue1-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let plainBM = Hotd0gBookmarkCodec.makeSyntheticBookmark(records: [
            (key: 0x1004, type: 0x0101, payload: Data("plain-non-fp".utf8))
        ])

        final class BookmarkCounter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func increment() {
                lock.lock()
                count += 1
                lock.unlock()
            }
            var value: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }
        }
        let bmCounter = BookmarkCounter()

        // 模拟手机已登录 Apple ID（hasUbiquityToken == true），但关闭了 iCloud 云盘（无 0x2070 书签）
        let backend = Hotd0gRuntimeBackend(
            connect: { (true, nil, false, nil) },
            resetConnection: {},
            createBookmark: { _, _ in
                bmCounter.increment()
                return .success(plainBM)
            },
            resolveBookmark: { _, _ in Hotd0gBookmarkResolution(ok: false, error: "no fp") },
            consumeScope: { _ in -1 },
            releaseHandle: { _ in },
            signingDiagnostics: { [:] },
            hasUbiquityToken: { true },
            documentsDirectoryURL: { docsDir },
            mobileDocumentsPath: root.appendingPathComponent("MissingMobileDocs").path,
            sharedAppGroupsPath: root.appendingPathComponent("MissingGroups").path,
            statInode: { p in FileManager.default.fileExists(atPath: p) ? 1 : nil },
            readDirectoryEntriesWithInodes: { _ in nil },
            isPathOpenable: { _ in false },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) }
        )

        let carrierStore = Hotd0gCarrierStore(
            defaults: defaults, backend: backend, autoSearchCooldownSeconds: 120)

        XCTAssertFalse(
            carrierStore.hasCarrier(),
            "仅登录 Apple ID 但无真实 0x2070 书签时，hasCarrier 必须为 false"
        )
        XCTAssertNil(
            carrierStore.carrierSourceDescription(),
            "无有效载体书签时不得误报 iCloud Drive"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: docsDir.appendingPathComponent(".castlink-wallpaper-anchor").path),
            "不得在用户 Documents 下写入无用的 .castlink-wallpaper-anchor 文件"
        )

        // 冷却期内界面反复重绘调用 hasCarrier() 不得重复执行磁盘/书签探测
        let afterFirstCheck = bmCounter.value
        for _ in 0..<5 {
            XCTAssertFalse(carrierStore.hasCarrier())
        }
        XCTAssertEqual(bmCounter.value, afterFirstCheck, "冷却期内重复查询必须零书签 I/O")

        // iOS 18.5 无 App Group 探测时应精确返回 .unavailable(.missingFileProviderCarrier) 以弹出引导卡
        let hdProvider = Hotd0gWallpaperProvider(carrierStore: carrierStore, backend: backend)
        let registry = WallpaperProviderRegistry(initial: [hdProvider])
        let store = WallpaperBackupStore(rootDirectory: root.appendingPathComponent("store"))
        let engine = WallpaperTransactionEngine(registry: registry, backupStore: store)
        let env = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 18, minor: 5),
            hasAppGroup: false,
            hasFileProviderCarrier: carrierStore.hasCarrier(),
            hasRegisteredWorseQueryProvider: false,
            hasRegisteredHotd0gProvider: true
        )
        XCTAssertEqual(
            engine.probe(environment: env, preference: .automatic),
            .unavailable(reason: .missingFileProviderCarrier)
        )

        // 当未登录 iCloud（hasUbiquityToken == false）且无 0x2070 书签时，同样不得写入 .castlink-wallpaper-anchor，且冷却期内零重复 I/O
        var noUbiqBackend = backend
        noUbiqBackend.hasUbiquityToken = { false }
        let noUbiqStore = Hotd0gCarrierStore(
            defaults: defaults, backend: noUbiqBackend, autoSearchCooldownSeconds: 120)
        XCTAssertFalse(noUbiqStore.hasCarrier())
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: docsDir.appendingPathComponent(".castlink-wallpaper-anchor").path),
            "hasUbiquityToken 为 false 时也不得在 Documents 下创建 .castlink-wallpaper-anchor"
        )
        let afterNoUbiqFirst = bmCounter.value
        for _ in 0..<5 {
            XCTAssertFalse(noUbiqStore.hasCarrier())
        }
        XCTAssertEqual(bmCounter.value, afterNoUbiqFirst, "冷却期内重复查询必须零书签 I/O")
    }

    @MainActor
    func testIssue4_AsyncTransactionsRecheckHostBusyAfterWaitingForInFlightProbeLock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue4-toctou-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileName = "CARWallpaperAurora-Light.cpbitmap"
        let origData = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x21)
        let newData = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x99)
        try origData.write(to: cacheDir.appendingPathComponent(fileName))

        let probeEntered = DispatchSemaphore(value: 0)
        let slowProvider = SlowLocateDelegateProvider(
            cacheDir: cacheDir.path,
            locateDelaySeconds: 0.14,
            onLocateEntered: { probeEntered.signal() }
        )
        let registry = WallpaperProviderRegistry(initial: [slowProvider])
        let store = WallpaperBackupStore(rootDirectory: storeDir)
        _ = try store.recordOriginalIfMissing(fileName: fileName, data: origData, wasLocked: false)
        _ = try store.stageReplacement(fileName: fileName, data: newData)

        @MainActor final class CastingFlagBox: @unchecked Sendable {
            var active = false
        }
        let castingState = CastingFlagBox()
        let engine = WallpaperTransactionEngine(
            registry: registry,
            backupStore: store,
            hooks: WallpaperHostHooks(
                isHostBusy: { castingState.active },
                hostBusyMessage: "正在投屏中，禁止改写壁纸"
            )
        )
        let env = WallpaperRouteEnvironment(
            osVersion: OSBuildVersion(major: 27, minor: 0),
            hasDirectAccess: true
        )

        // 1. 后台慢探测先拿到 transactionLock
        slowProvider.slowLocateEnabled = true
        let bgProbe = Task.detached {
            engine.probe(environment: env)
        }
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)

        // 2. 此时尚未投屏（castingState.active == false），发起异步 apply；等其进入锁等待后开始投屏
        let applyTask = Task {
            await engine.applyStagedChangesAsync(route: .direct, cacheDirectory: cacheDir.path)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        castingState.active = true

        let applyReport = await applyTask.value
        _ = await bgProbe.value

        XCTAssertFalse(applyReport.succeeded, "锁等待期间进入投屏状态后必须拦截写入")
        XCTAssertEqual(applyReport.steps.first?.stage, .hostGuard)
        XCTAssertEqual(
            try Data(contentsOf: cacheDir.appendingPathComponent(fileName)),
            origData,
            "投屏进行中绝不能改写磁盘上的缓存文件"
        )

        // 3. 同样验证 restoreOriginalsAsync 在锁等待期间进入投屏时的实时拦截
        castingState.active = false
        try newData.write(to: cacheDir.appendingPathComponent(fileName))
        let probeEntered2 = DispatchSemaphore(value: 0)
        slowProvider.onLocateEntered = { probeEntered2.signal() }
        let bgProbe2 = Task.detached {
            engine.probe(environment: env)
        }
        XCTAssertEqual(probeEntered2.wait(timeout: .now() + 2.0), .success)

        let restoreTask = Task {
            await engine.restoreOriginalsAsync(route: .direct, cacheDirectory: cacheDir.path)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        castingState.active = true

        let restoreReport = await restoreTask.value
        _ = await bgProbe2.value

        XCTAssertFalse(restoreReport.succeeded, "锁等待期间进入投屏状态后必须拦截恢复")
        XCTAssertEqual(
            try Data(contentsOf: cacheDir.appendingPathComponent(fileName)),
            newData
        )
    }

    @MainActor
    func testIssue6_CorruptedOriginalFileDoesNotBlockApplyAndRestoreReportsSkippedCorruptedEntry()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue6-corrupt-orig-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let lightName = "CARWallpaperRibbon-Light.cpbitmap"
        let darkName = "CARWallpaperRibbon-Dark.cpbitmap"
        let origLight = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x31)
        let origDark = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0x32)
        let modifiedLight = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xA1)
        let newDark = try CPBitmapTemplate.makeValidCPBitmap(width: 16, height: 16, fillByte: 0xB2)
        try origLight.write(to: cacheDir.appendingPathComponent(lightName))
        try origDark.write(to: cacheDir.appendingPathComponent(darkName))

        let direct = DirectPOSIXWallpaperProvider(
            cacheDirectoryPath: cacheDir.path, enforcesCanonicalContainerRoot: false)
        let registry = WallpaperProviderRegistry(initial: [direct])
        let store = WallpaperBackupStore(rootDirectory: storeDir)

        final class DiagBox: @unchecked Sendable {
            let lock = NSLock()
            var events: [WallpaperDiagnosticEvent] = []
            func append(_ e: WallpaperDiagnosticEvent) {
                lock.lock()
                events.append(e)
                lock.unlock()
            }
        }
        let diag = DiagBox()
        let engine = WallpaperTransactionEngine(
            registry: registry,
            backupStore: store,
            hooks: WallpaperHostHooks(onDiagnostic: { diag.append($0) })
        )

        _ = engine.probe(
            environment: WallpaperRouteEnvironment(
                osVersion: OSBuildVersion(major: 27, minor: 0), hasDirectAccess: true))
        XCTAssertEqual(store.listVerifiedOriginals().count, 2)

        // 模拟 originals/ 下的深色历史原图文件意外截断损坏，而缓存里的浅色已被改过
        let corruptBytes = Data("truncated-corrupt-original".utf8)
        try corruptBytes.write(
            to: store.originalsDirectory.appendingPathComponent(darkName), options: .atomic)
        try modifiedLight.write(to: cacheDir.appendingPathComponent(lightName), options: .atomic)

        // 为深色暂存新壁纸并执行 apply：不应因历史原图损坏而永久卡死写入
        _ = try store.stageReplacement(fileName: darkName, data: newDark)
        let applyReport = engine.applyStagedChanges(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertTrue(
            applyReport.succeeded,
            "单张历史首次原图损坏不应永久阻塞新壁纸写入（实际错误：\(applyReport.errorDescription ?? "nil")）"
        )
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent(darkName)), newDark)
        XCTAssertEqual(
            try Data(contentsOf: store.originalsDirectory.appendingPathComponent(darkName)),
            corruptBytes,
            "不得静默覆盖已存在的 originals 文件"
        )
        XCTAssertTrue(
            diag.events.contains { $0.level == .warning && $0.message.contains(darkName) },
            "应记录原图损坏告警"
        )

        // 执行全量恢复原图：应恢复完好的 Light，并在步骤详情中明确告知跳过了损坏的 Dark
        let restoreReport = engine.restoreOriginals(route: .direct, cacheDirectory: cacheDir.path)
        XCTAssertTrue(restoreReport.succeeded)
        XCTAssertEqual(restoreReport.processedFileNames, [lightName])
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent(lightName)), origLight)
        XCTAssertTrue(
            restoreReport.steps.contains { $0.detail.contains(darkName) },
            "恢复报告步骤详情必须明确列出跳过的损坏原图文件名：\(restoreReport.steps)"
        )
    }

    func testIssue7_ContainerLocatorRejectsSpoofedDirectCacheBeforeCSStoreAndAmbiguousUnidentifiedContainers()
        throws
    {
        let suite = "issue7-locator-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let spoofCont = "/var/mobile/Containers/Data/Application/00000000-1111-2222-3333-444444444444"
        let realCont = "/var/mobile/Containers/Data/PluginKitPlugin/FFFFFFFF-EEEE-DDDD-CCCC-BBBBBBBBBBBB"
        let storePath =
            "/private/var/mobile/Containers/Data/InternalDaemon/99999999-8888-7777-6666-555555555555/Library/Caches/com.apple.LaunchServices-1.csstore"
        let lsStoreData = LaunchServicesStoreParser.makeSyntheticStore(appEntries: [
            ("com.evil.spoof", spoofCont),
            (WallpaperWhitelist.targetContainerIdentifier, realCont),
        ])

        // 场景 A：Tier 4 fastVolumeScan 同时返回了伪造 directContainers 与真实 LaunchServices CSStore2
        let locatorA = CarPlayContainerLocator(defaults: defaults)
        let cbA = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: nil,
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([spoofCont], [storePath], []) },
            statDirectoryIdentity: { p in .init(device: 1, inode: p == realCont ? 200 : 100) },
            hasWallpaperCacheSubdirectory: { p in p == spoofCont || p == realCont },
            readLaunchServicesStore: { p in p == storePath ? lsStoreData : nil }
        )
        let resolvedA = try locatorA.resolve(using: cbA)
        XCTAssertEqual(
            resolvedA.containerPath, realCont,
            "Tier 4 必须先解析 LaunchServices CSStore2 排除伪造容器，绝不能盲信排在前面的 directContainers"
        )

        // 场景 B：Tier 2 父目录列举中伪造容器排在前面（xattr 不可读），但靠后的真实容器 xattr 可读
        defaults.removePersistentDomain(forName: suite)
        let locatorB = CarPlayContainerLocator(defaults: defaults)
        let cbB = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: { parent in
                if parent.hasSuffix("/Application") { return [spoofCont] }
                if parent.hasSuffix("/PluginKitPlugin") { return [realCont] }
                return nil
            },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { p in
                p == realCont ? WallpaperWhitelist.targetContainerIdentifier : nil
            },
            fastVolumeScan: { _ in ([], [], []) },
            statDirectoryIdentity: { p in .init(device: 1, inode: p == realCont ? 202 : 101) },
            hasWallpaperCacheSubdirectory: { p in p == spoofCont || p == realCont },
            readLaunchServicesStore: { _ in nil }
        )
        let resolvedB = try locatorB.resolve(using: cbB)
        XCTAssertEqual(
            resolvedB.containerPath, realCont,
            "当存在可明确读取目标身份的真实容器时，绝不能被排在前面的无身份同名子目录容器抢先命中"
        )

        // 场景 C：多个未知身份容器同时拥有同名子目录（疑似伪造/歧义）-> 必须 Fail-Closed 拒绝
        defaults.removePersistentDomain(forName: suite)
        let locatorC = CarPlayContainerLocator(defaults: defaults)
        let cbC = CarPlayContainerLocator.EnvironmentCallbacks(
            grantDirectory: { _ in true },
            listContainerParent: { parent in
                if parent.hasSuffix("/Application") { return [spoofCont, realCont.replacingOccurrences(of: "PluginKitPlugin", with: "Application")] }
                return nil
            },
            enumerateContainerManager: { [] },
            readContainerIdentifier: { _ in nil },
            fastVolumeScan: { _ in ([], [], []) },
            statDirectoryIdentity: { p in .init(device: 1, inode: UInt64(abs(p.hashValue) % 10000 + 1)) },
            hasWallpaperCacheSubdirectory: { _ in true },
            readLaunchServicesStore: { _ in nil }
        )
        XCTAssertThrowsError(
            try locatorC.resolve(using: cbC),
            "出现多个无身份容器同时含同名缓存子目录时必须 Fail-Closed 抛出 containerNotFound"
        ) { err in
            XCTAssertEqual(err as? WallpaperAccessError, .containerNotFound)
        }
    }
}

// MARK: - 测试桩

private final class SlowLocateDelegateProvider: WallpaperAccessProvider, @unchecked Sendable {
    let route: WallpaperAccessRoute = .direct
    let enforcesCanonicalContainerRoot = false
    private let delegate: DirectPOSIXWallpaperProvider
    private let locateDelaySeconds: TimeInterval
    var slowLocateEnabled = false
    var onLocateEntered: (@Sendable () -> Void)?

    init(
        cacheDir: String,
        locateDelaySeconds: TimeInterval,
        onLocateEntered: (@Sendable () -> Void)? = nil
    ) {
        self.delegate = DirectPOSIXWallpaperProvider(
            cacheDirectoryPath: cacheDir, enforcesCanonicalContainerRoot: false)
        self.locateDelaySeconds = locateDelaySeconds
        self.onLocateEntered = onLocateEntered
    }

    func locateCacheDirectory() throws -> String {
        if slowLocateEnabled {
            onLocateEntered?()
            Thread.sleep(forTimeInterval: locateDelaySeconds)
        }
        return try delegate.locateCacheDirectory()
    }
    func cacheDirectoryExists(at directoryPath: String) throws -> Bool {
        try delegate.cacheDirectoryExists(at: directoryPath)
    }
    func listFileNames(in directoryPath: String) throws -> [String] {
        try delegate.listFileNames(in: directoryPath)
    }
    func readFile(at filePath: String) throws -> Data { try delegate.readFile(at: filePath) }
    func replaceFile(at filePath: String, with data: Data) throws {
        try delegate.replaceFile(at: filePath, with: data)
    }
    func deleteFile(at filePath: String) throws { try delegate.deleteFile(at: filePath) }
    func isFileLocked(at filePath: String) throws -> Bool { try delegate.isFileLocked(at: filePath) }
    func setFileLocked(_ locked: Bool, at filePath: String) throws {
        try delegate.setFileLocked(locked, at: filePath)
    }
}

private final class StubRouteProvider: WallpaperAccessProvider, @unchecked Sendable {
    let route: WallpaperAccessRoute
    let enforcesCanonicalContainerRoot = false
    private let delegate: DirectPOSIXWallpaperProvider

    init(route: WallpaperAccessRoute, cacheDir: String) {
        self.route = route
        self.delegate = DirectPOSIXWallpaperProvider(
            cacheDirectoryPath: cacheDir, enforcesCanonicalContainerRoot: false)
    }

    func locateCacheDirectory() throws -> String { try delegate.locateCacheDirectory() }
    func cacheDirectoryExists(at directoryPath: String) throws -> Bool {
        try delegate.cacheDirectoryExists(at: directoryPath)
    }
    func listFileNames(in directoryPath: String) throws -> [String] {
        try delegate.listFileNames(in: directoryPath)
    }
    func readFile(at filePath: String) throws -> Data { try delegate.readFile(at: filePath) }
    func replaceFile(at filePath: String, with data: Data) throws {
        try delegate.replaceFile(at: filePath, with: data)
    }
    func deleteFile(at filePath: String) throws { try delegate.deleteFile(at: filePath) }
    func isFileLocked(at filePath: String) throws -> Bool { try delegate.isFileLocked(at: filePath) }
    func setFileLocked(_ locked: Bool, at filePath: String) throws {
        try delegate.setFileLocked(locked, at: filePath)
    }
}

private final class RestoreFaultProvider: WallpaperAccessProvider, @unchecked Sendable {
    let route: WallpaperAccessRoute = .direct
    let enforcesCanonicalContainerRoot = false
    let cacheDir: String
    let failOnFileName: String
    var files: [String: Data] = [:]

    init(cacheDir: String, failOnFileName: String) {
        self.cacheDir = cacheDir
        self.failOnFileName = failOnFileName
    }

    func locateCacheDirectory() throws -> String { cacheDir }
    func cacheDirectoryExists(at directoryPath: String) throws -> Bool { true }
    func listFileNames(in directoryPath: String) throws -> [String] { Array(files.keys).sorted() }
    func readFile(at filePath: String) throws -> Data {
        let name = (filePath as NSString).lastPathComponent
        guard let d = files[name] else {
            throw WallpaperAccessError.ioFailed(stage: "read", detail: "ENOENT")
        }
        return d
    }
    func replaceFile(at filePath: String, with data: Data) throws {
        let name = (filePath as NSString).lastPathComponent
        if name == failOnFileName {
            throw WallpaperAccessError.ioFailed(stage: "write", detail: "disk full")
        }
        files[name] = data
    }
    func deleteFile(at filePath: String) throws {
        let name = (filePath as NSString).lastPathComponent
        files.removeValue(forKey: name)
    }
    func isFileLocked(at filePath: String) throws -> Bool { false }
    func setFileLocked(_ locked: Bool, at filePath: String) throws {}
}

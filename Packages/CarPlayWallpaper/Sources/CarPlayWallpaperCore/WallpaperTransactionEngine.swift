import Foundation

/// 事务执行流水线的单步记录（对应 UI 屏 04 的 5 步可追溯时间线）。
public struct WallpaperTransactionStep: Equatable, Sendable, Identifiable {
    public let id: String
    public let stage: WallpaperDiagnosticStage
    public let title: String
    public let detail: String
    public let durationSeconds: Double
    public let succeeded: Bool

    public init(
        id: String = UUID().uuidString,
        stage: WallpaperDiagnosticStage,
        title: String,
        detail: String,
        durationSeconds: Double,
        succeeded: Bool
    ) {
        self.id = id
        self.stage = stage
        self.title = title
        self.detail = detail
        self.durationSeconds = durationSeconds
        self.succeeded = succeeded
    }
}

/// 事务（应用修改 / 恢复原壁纸）的最终结构化报告。
public struct WallpaperTransactionReport: Equatable, Sendable {
    public let succeeded: Bool
    public let processedFileNames: [String]
    public let steps: [WallpaperTransactionStep]
    public let rolledBack: Bool
    public let rollbackVerified: Bool
    public let errorDescription: String?

    public init(
        succeeded: Bool,
        processedFileNames: [String],
        steps: [WallpaperTransactionStep],
        rolledBack: Bool,
        rollbackVerified: Bool,
        errorDescription: String?
    ) {
        self.succeeded = succeeded
        self.processedFileNames = processedFileNames
        self.steps = steps
        self.rolledBack = rolledBack
        self.rollbackVerified = rollbackVerified
        self.errorDescription = errorDescription
    }
}

/// 事务引擎的核心错误。
public enum WallpaperTransactionError: Error, Equatable, Sendable, LocalizedError {
    case hostBusy(String)
    case noChangesStaged
    case providerUnavailable(WallpaperRouteUnavailableReason)
    case targetFileMissing(String)
    case readbackMismatch(fileName: String, expectedSHA256: String, actualSHA256: String)

    public var errorDescription: String? {
        switch self {
        case .hostBusy(let reason):
            return reason
        case .noChangesStaged:
            return "当前没有待应用的暂存壁纸"
        case .providerUnavailable(let reason):
            return reason.summary
        case .targetFileMissing(let name):
            return "目标缓存目录中已不存在原文件：\(name)"
        case .readbackMismatch(let name, let expected, let actual):
            return "写入后读回校验失败：\(name)（预期 \(expected.prefix(12))，实际 \(actual.prefix(12))）"
        }
    }
}

/// 壁纸探测、备份、事务写入、读回校验与自动回滚引擎（纯 Swift，跨平台可测）。
public final class WallpaperTransactionEngine: @unchecked Sendable {
    public let registry: WallpaperProviderRegistry
    public let backupStore: WallpaperBackupStore
    public let hooks: WallpaperHostHooks
    private let transactionLock = NSLock()

    public init(
        registry: WallpaperProviderRegistry,
        backupStore: WallpaperBackupStore,
        hooks: WallpaperHostHooks = .standalone
    ) {
        self.registry = registry
        self.backupStore = backupStore
        self.hooks = hooks
    }

    // MARK: - 探测与首次原图备份

    /// 执行 Fail-Closed 路由决策、容器定位、白名单列举与首次原样备份。
    public func probe(
        environment: WallpaperRouteEnvironment,
        preference: WallpaperRoutePreference = .automatic
    ) -> WallpaperProbeStatus {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        let decision = WallpaperRoutePolicy.decide(environment: environment, preference: preference)
        switch decision {
        case .unavailable(let reason):
            emit(.probe, level: .warning, "探测被版本或通道门禁拦截：\(reason.summary)")
            return .unavailable(reason: reason)

        case .use(let primary, let fallback, let note):
            emit(.probe, level: .info, "通道决策：主路 \(primary.displayName)（\(note)）")
            let firstAttempt = probeWithRoute(primary)
            if case .accessFailed = firstAttempt, let fallback {
                emit(.probe, level: .warning, "主路 \(primary.displayName) 失败，自动回退 \(fallback.displayName)")
                return probeWithRoute(fallback)
            }
            return firstAttempt
        }
    }

    private func probeWithRoute(_ route: WallpaperAccessRoute) -> WallpaperProbeStatus {
        guard let provider = registry.provider(for: route) else {
            return .unavailable(reason: .providerNotRegistered(route))
        }
        do {
            let cacheDir = try provider.locateCacheDirectory()
            if provider.enforcesCanonicalContainerRoot {
                guard WallpaperWhitelist.isAllowedCacheDirectory(cacheDir) else {
                    throw WallpaperAccessError.outsideWhitelist(cacheDir)
                }
            }
            let exists = try provider.cacheDirectoryExists(at: cacheDir)
            guard exists else {
                emit(.probe, level: .info, "容器可达，但壁纸缓存目录尚未生成", fields: ["route": route.rawValue])
                return .emptyCache(route: route, cacheDirectory: cacheDir)
            }

            let rawNames = try provider.listFileNames(in: cacheDir)
            var entries: [WallpaperCacheEntry] = []
            for name in rawNames {
                guard let descriptor = WallpaperWhitelist.parseFileName(name) else { continue }
                let fullPath = cacheDir + "/" + name
                let data = try provider.readFile(at: fullPath)
                guard CPBitmapTemplate.hasCPBitmapSignature(data) else {
                    emit(.probe, level: .warning, "跳过未通过 .cpbitmap 签名的文件：\(name)")
                    continue
                }
                let locked = (try? provider.isFileLocked(at: fullPath)) ?? false
                let digest = WallpaperSHA256.hexDigest(of: data)
                let size = CPBitmapTemplate.pixelSize(from: data)
                _ = try? backupStore.recordOriginalIfMissing(
                    fileName: name, data: data, wasLocked: locked)

                entries.append(
                    WallpaperCacheEntry(
                        descriptor: descriptor,
                        fullPath: fullPath,
                        byteCount: data.count,
                        pixelSize: size,
                        isLocked: locked,
                        sha256: digest
                    )
                )
            }

            entries.sort { $0.descriptor.fileName < $1.descriptor.fileName }
            if entries.isEmpty {
                emit(.probe, level: .info, "缓存目录存在但尚未包含合法 .cpbitmap 文件")
                return .emptyCache(route: route, cacheDirectory: cacheDir)
            }
            if WallpaperWhitelist.isCompleteTwelveFileSet(entries.map(\.descriptor)) {
                emit(
                    .probe, level: .info, "PROBE PASS：完整 12 个壁纸缓存文件校验通过",
                    fields: ["route": route.rawValue, "count": "\(entries.count)"])
                return .probePass(route: route, cacheDirectory: cacheDir, entries: entries)
            } else {
                emit(
                    .probe, level: .info, "PARTIAL_SET：发现 \(entries.count) / 12 个合法壁纸缓存文件",
                    fields: ["route": route.rawValue, "count": "\(entries.count)"])
                return .partialSet(route: route, cacheDirectory: cacheDir, entries: entries)
            }
        } catch {
            emit(
                .probe, level: .error, "探测失败：\(error.localizedDescription)", fields: ["route": route.rawValue]
            )
            return .accessFailed(route: route, detail: error.localizedDescription)
        }
    }

    // MARK: - 事务化应用修改（备份 → 解锁写入 → SHA-256 读回校验 → 失败自动回滚）

    @MainActor
    public func applyStagedChanges(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]? = nil,
        lockAfterWrite: Bool = true
    ) -> WallpaperTransactionReport {
        transactionLock.lock()
        defer {
            backupStore.pruneSnapshots()
            transactionLock.unlock()
        }
        return executeApplyStagedChangesLocked(
            route: route,
            cacheDirectory: cacheDirectory,
            fileNames: fileNames,
            lockAfterWrite: lockAfterWrite,
            hostIsBusy: hooks.isHostBusy()
        )
    }

    /// 脱离主线程异步执行备份、写入、读回校验与加锁，并在真正获得事务锁时复核投屏忙碌状态（消除排队等待期间的 TOCTOU 窗口）。
    public func applyStagedChangesAsync(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]? = nil,
        lockAfterWrite: Bool = true
    ) async -> WallpaperTransactionReport {
        await Task.detached(priority: .userInitiated) { [self] in
            while true {
                let busy = await MainActor.run { self.hooks.isHostBusy() }
                if let outcome = self.tryExecuteApplyIfLockFree(
                    route: route,
                    cacheDirectory: cacheDirectory,
                    fileNames: fileNames,
                    lockAfterWrite: lockAfterWrite,
                    hostIsBusy: busy
                ) {
                    return outcome
                }
                self.waitForTransactionLockRelease()
            }
        }.value
    }

    private func waitForTransactionLockRelease() {
        transactionLock.lock()
        transactionLock.unlock()
    }

    private func tryExecuteApplyIfLockFree(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]?,
        lockAfterWrite: Bool,
        hostIsBusy: Bool
    ) -> WallpaperTransactionReport? {
        if hostIsBusy {
            return makeHostBusyReport(
                title: "投屏状态与白名单验身",
                actionLabel: "写入"
            )
        }
        guard transactionLock.try() else { return nil }
        defer {
            backupStore.pruneSnapshots()
            transactionLock.unlock()
        }
        return executeApplyStagedChangesLocked(
            route: route,
            cacheDirectory: cacheDirectory,
            fileNames: fileNames,
            lockAfterWrite: lockAfterWrite,
            hostIsBusy: false
        )
    }

    private func makeHostBusyReport(title: String, actionLabel: String) -> WallpaperTransactionReport {
        let guardStart = Date()
        let msg = hooks.hostBusyMessage
        emit(.hostGuard, level: .warning, "拦截\(actionLabel)：\(msg)")
        let step = WallpaperTransactionStep(
            stage: .hostGuard,
            title: title,
            detail: msg,
            durationSeconds: Date().timeIntervalSince(guardStart),
            succeeded: false
        )
        return WallpaperTransactionReport(
            succeeded: false,
            processedFileNames: [],
            steps: [step],
            rolledBack: false,
            rollbackVerified: false,
            errorDescription: msg
        )
    }

    private func executeApplyStagedChangesLocked(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]?,
        lockAfterWrite: Bool,
        hostIsBusy: Bool
    ) -> WallpaperTransactionReport {
        var steps: [WallpaperTransactionStep] = []

        // 第 1 步：宿主忙碌拦截与白名单前置校验
        let guardStart = Date()
        if hostIsBusy {
            return makeHostBusyReport(title: "投屏状态与白名单验身", actionLabel: "写入")
        }

        guard let provider = registry.provider(for: route) else {
            let reason = WallpaperRouteUnavailableReason.providerNotRegistered(route)
            steps.append(
                WallpaperTransactionStep(
                    stage: .hostGuard,
                    title: "投屏状态与白名单验身",
                    detail: reason.summary,
                    durationSeconds: Date().timeIntervalSince(guardStart),
                    succeeded: false
                )
            )
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: reason.summary
            )
        }

        let targetNames = (fileNames ?? backupStore.stagedFileNames()).sorted()
        guard !targetNames.isEmpty else {
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: WallpaperTransactionError.noChangesStaged.localizedDescription
            )
        }

        do {
            for name in targetNames {
                let path = cacheDirectory + "/" + name
                guard
                    WallpaperWhitelist.isAllowedCacheFile(
                        path,
                        in: cacheDirectory,
                        enforceCanonicalContainerRoot: provider.enforcesCanonicalContainerRoot)
                else {
                    throw WallpaperAccessError.outsideWhitelist(path)
                }
            }
            let currentListing = Set(try provider.listFileNames(in: cacheDirectory))
            for name in targetNames where !currentListing.contains(name) {
                throw WallpaperTransactionError.targetFileMissing(name)
            }
            steps.append(
                WallpaperTransactionStep(
                    stage: .hostGuard,
                    title: "投屏状态与白名单验身",
                    detail: "当前空闲 · 目标容器与 \(targetNames.count) 个文件名均通过白名单",
                    durationSeconds: Date().timeIntervalSince(guardStart),
                    succeeded: true
                )
            )
        } catch {
            steps.append(
                WallpaperTransactionStep(
                    stage: .hostGuard,
                    title: "投屏状态与白名单验身",
                    detail: error.localizedDescription,
                    durationSeconds: Date().timeIntervalSince(guardStart),
                    succeeded: false
                )
            )
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: error.localizedDescription
            )
        }

        // 第 2 步：预读暂存包 + 备份目标当前状态到事务快照并校验 SHA-256
        let backupStart = Date()
        var stagedPayloads: [(fileName: String, data: Data, expectedSHA256: String)] = []
        var snapshotDirectory: URL?
        do {
            for name in targetNames {
                let stagedData = try backupStore.readStagedData(fileName: name)
                stagedPayloads.append(
                    (name, stagedData, WallpaperSHA256.hexDigest(of: stagedData)))
            }

            var snapshotItems: [(fileName: String, data: Data, wasLocked: Bool)] = []
            for name in targetNames {
                let fullPath = cacheDirectory + "/" + name
                let currentData = try provider.readFile(at: fullPath)
                let wasLocked = (try? provider.isFileLocked(at: fullPath)) ?? false
                do {
                    _ = try backupStore.recordOriginalIfMissing(
                        fileName: name, data: currentData, wasLocked: wasLocked)
                } catch let backupErr as WallpaperBackupError {
                    if case .backupCorrupted = backupErr {
                        emit(
                            .backup,
                            level: .warning,
                            "历史首次原图备份 \(name) 校验未通过，保留原文件不覆盖并继续通过事务快照保护本次写入：\(backupErr.localizedDescription)"
                        )
                    } else {
                        throw backupErr
                    }
                }
                snapshotItems.append((name, currentData, wasLocked))
            }
            let (dir, _) = try backupStore.createSnapshot(kind: .preApplySnapshot, files: snapshotItems)
            snapshotDirectory = dir
            emit(.backup, level: .info, "已落盘并核验 \(snapshotItems.count) 个目标文件的操作前快照")
            steps.append(
                WallpaperTransactionStep(
                    stage: .backup,
                    title: "备份原图与写入事务快照",
                    detail: "manifest.json 已落盘 · 失败可整套自动回滚",
                    durationSeconds: Date().timeIntervalSince(backupStart),
                    succeeded: true
                )
            )
        } catch {
            emit(.backup, level: .error, "写前备份或暂存校验失败：\(error.localizedDescription)")
            steps.append(
                WallpaperTransactionStep(
                    stage: .backup,
                    title: "备份原图与写入事务快照",
                    detail: error.localizedDescription,
                    durationSeconds: Date().timeIntervalSince(backupStart),
                    succeeded: false
                )
            )
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: error.localizedDescription
            )
        }

        // 第 3 步：解锁、删除并按原文件名写入新 .cpbitmap
        let writeStart = Date()
        do {
            for item in stagedPayloads {
                let fullPath = cacheDirectory + "/" + item.fileName
                if (try? provider.isFileLocked(at: fullPath)) == true {
                    try provider.setFileLocked(false, at: fullPath)
                }
                try provider.replaceFile(at: fullPath, with: item.data)
            }
            emit(.write, level: .info, "已完成 \(stagedPayloads.count) 个缓存文件替换")
            steps.append(
                WallpaperTransactionStep(
                    stage: .write,
                    title: "解锁、替换并写入新 .cpbitmap",
                    detail: "按原文件名重建 \(stagedPayloads.count) 个目标缓存，无符号链接穿透",
                    durationSeconds: Date().timeIntervalSince(writeStart),
                    succeeded: true
                )
            )
        } catch {
            emit(.write, level: .error, "写入阶段出错，立即触发整套回滚：\(error.localizedDescription)")
            steps.append(
                WallpaperTransactionStep(
                    stage: .write,
                    title: "解锁、替换并写入新 .cpbitmap",
                    detail: error.localizedDescription,
                    durationSeconds: Date().timeIntervalSince(writeStart),
                    succeeded: false
                )
            )
            return rollbackFromSnapshot(
                snapshotDirectory: snapshotDirectory,
                targetFileNames: targetNames,
                provider: provider,
                cacheDirectory: cacheDirectory,
                steps: steps,
                originalError: error.localizedDescription
            )
        }

        // 第 4 步：逐文件读回并核对 SHA-256 与 28B 尾签名
        let verifyStart = Date()
        do {
            for item in stagedPayloads {
                let fullPath = cacheDirectory + "/" + item.fileName
                let actualData = try provider.readFile(at: fullPath)
                let actualHash = WallpaperSHA256.hexDigest(of: actualData)
                guard actualHash == item.expectedSHA256,
                    CPBitmapTemplate.hasCPBitmapSignature(actualData)
                else {
                    throw WallpaperTransactionError.readbackMismatch(
                        fileName: item.fileName,
                        expectedSHA256: item.expectedSHA256,
                        actualSHA256: actualHash
                    )
                }
            }
            emit(.verify, level: .info, "全部 \(stagedPayloads.count) 个文件读回 SHA-256 校验一致")
            steps.append(
                WallpaperTransactionStep(
                    stage: .verify,
                    title: "读回 SHA-256 逐字节校验",
                    detail: "\(stagedPayloads.count) / \(stagedPayloads.count) 摘要完全匹配 · 28B 文件尾签名有效",
                    durationSeconds: Date().timeIntervalSince(verifyStart),
                    succeeded: true
                )
            )
        } catch {
            emit(.verify, level: .error, "读回校验失败，立即触发整套回滚：\(error.localizedDescription)")
            steps.append(
                WallpaperTransactionStep(
                    stage: .verify,
                    title: "读回 SHA-256 逐字节校验",
                    detail: error.localizedDescription,
                    durationSeconds: Date().timeIntervalSince(verifyStart),
                    succeeded: false
                )
            )
            return rollbackFromSnapshot(
                snapshotDirectory: snapshotDirectory,
                targetFileNames: targetNames,
                provider: provider,
                cacheDirectory: cacheDirectory,
                steps: steps,
                originalError: error.localizedDescription
            )
        }

        // 第 5 步：按偏好加锁并清理已应用的暂存项
        let lockStart = Date()
        var lockedCount = 0
        if lockAfterWrite {
            for item in stagedPayloads {
                let fullPath = cacheDirectory + "/" + item.fileName
                if (try? provider.setFileLocked(true, at: fullPath)) != nil {
                    lockedCount += 1
                }
            }
        }
        for item in stagedPayloads {
            backupStore.removeStaged(fileName: item.fileName)
        }
        steps.append(
            WallpaperTransactionStep(
                stage: .lock,
                title: lockAfterWrite ? "重新锁定防系统回收" : "落盘应用状态",
                detail: lockAfterWrite
                    ? (lockedCount == stagedPayloads.count
                        ? "已对 \(lockedCount) 个文件应用防回收标记并清理暂存"
                        : "已写入并清理暂存（当前沙盒令牌支持加锁 \(lockedCount)/\(stagedPayloads.count) 个）")
                    : "已持久化应用状态并清理暂存",
                durationSeconds: Date().timeIntervalSince(lockStart),
                succeeded: true
            )
        )

        return WallpaperTransactionReport(
            succeeded: true,
            processedFileNames: stagedPayloads.map(\.fileName),
            steps: steps,
            rolledBack: false,
            rollbackVerified: false,
            errorDescription: nil
        )
    }

    // MARK: - 恢复首次原样备份（带 pre-restore 快照与失败回退）

    @MainActor
    public func restoreOriginals(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]? = nil
    ) -> WallpaperTransactionReport {
        transactionLock.lock()
        defer {
            backupStore.pruneSnapshots()
            transactionLock.unlock()
        }
        return executeRestoreOriginalsLocked(
            route: route,
            cacheDirectory: cacheDirectory,
            fileNames: fileNames,
            hostIsBusy: hooks.isHostBusy()
        )
    }

    /// 脱离主线程异步执行首次原图核验、快照与写回恢复，并在真正获得事务锁时复核投屏忙碌状态。
    public func restoreOriginalsAsync(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]? = nil
    ) async -> WallpaperTransactionReport {
        await Task.detached(priority: .userInitiated) { [self] in
            while true {
                let busy = await MainActor.run { self.hooks.isHostBusy() }
                if let outcome = self.tryExecuteRestoreIfLockFree(
                    route: route,
                    cacheDirectory: cacheDirectory,
                    fileNames: fileNames,
                    hostIsBusy: busy
                ) {
                    return outcome
                }
                self.waitForTransactionLockRelease()
            }
        }.value
    }

    private func tryExecuteRestoreIfLockFree(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]?,
        hostIsBusy: Bool
    ) -> WallpaperTransactionReport? {
        if hostIsBusy {
            return makeHostBusyReport(
                title: "投屏状态与备份完整性核验",
                actionLabel: "恢复"
            )
        }
        guard transactionLock.try() else { return nil }
        defer {
            backupStore.pruneSnapshots()
            transactionLock.unlock()
        }
        return executeRestoreOriginalsLocked(
            route: route,
            cacheDirectory: cacheDirectory,
            fileNames: fileNames,
            hostIsBusy: false
        )
    }

    private func executeRestoreOriginalsLocked(
        route: WallpaperAccessRoute,
        cacheDirectory: String,
        fileNames: [String]?,
        hostIsBusy: Bool
    ) -> WallpaperTransactionReport {
        var steps: [WallpaperTransactionStep] = []
        let guardStart = Date()

        if hostIsBusy {
            return makeHostBusyReport(
                title: "投屏状态与备份完整性核验",
                actionLabel: "恢复"
            )
        }

        guard let provider = registry.provider(for: route) else {
            let reason = WallpaperRouteUnavailableReason.providerNotRegistered(route)
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: reason.summary
            )
        }

        let originals: [(WallpaperBackupEntry, Data)]
        let skippedCorrupt = (fileNames == nil) ? backupStore.corruptedOriginalFileNames() : []
        do {
            originals = try backupStore.loadVerifiedOriginals(fileNames: fileNames)
            guard !originals.isEmpty else {
                throw WallpaperBackupError.manifestMissing(backupStore.originalsDirectory.path)
            }
            if !skippedCorrupt.isEmpty {
                emit(
                    .restore,
                    level: .warning,
                    "恢复原图时已跳过 \(skippedCorrupt.count) 个损坏备份文件：\(skippedCorrupt.joined(separator: ", "))"
                )
            }
            let detailText =
                skippedCorrupt.isEmpty
                ? "\(originals.count) 个原图文件 SHA-256 校验通过"
                : "\(originals.count) 个原图文件校验通过（已跳过损坏备份：\(skippedCorrupt.joined(separator: ", "))）"
            steps.append(
                WallpaperTransactionStep(
                    stage: .restore,
                    title: "核验首次原样备份完整性",
                    detail: detailText,
                    durationSeconds: Date().timeIntervalSince(guardStart),
                    succeeded: true
                )
            )
        } catch {
            steps.append(
                WallpaperTransactionStep(
                    stage: .restore,
                    title: "核验首次原样备份完整性",
                    detail: error.localizedDescription,
                    durationSeconds: Date().timeIntervalSince(guardStart),
                    succeeded: false
                )
            )
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: error.localizedDescription
            )
        }

        // 先备份当前状态，便于恢复中途出错时回退
        let snapStart = Date()
        var preRestoreDir: URL?
        do {
            var currentFiles: [(fileName: String, data: Data, wasLocked: Bool)] = []
            for (entry, _) in originals {
                let path = cacheDirectory + "/" + entry.fileName
                if let current = try? provider.readFile(at: path) {
                    let locked = (try? provider.isFileLocked(at: path)) ?? false
                    currentFiles.append((entry.fileName, current, locked))
                }
            }
            if !currentFiles.isEmpty {
                let (dir, _) = try backupStore.createSnapshot(
                    kind: .preRestoreSnapshot, files: currentFiles)
                preRestoreDir = dir
            }
            steps.append(
                WallpaperTransactionStep(
                    stage: .backup,
                    title: "保存恢复前安全快照",
                    detail: "已备份当前 \(currentFiles.count) 个受管文件",
                    durationSeconds: Date().timeIntervalSince(snapStart),
                    succeeded: true
                )
            )
        } catch {
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: error.localizedDescription
            )
        }

        // 解锁写回原图并读回核对 SHA-256
        let writeStart = Date()
        do {
            for (entry, data) in originals {
                let path = cacheDirectory + "/" + entry.fileName
                if (try? provider.isFileLocked(at: path)) == true {
                    try provider.setFileLocked(false, at: path)
                }
                try provider.replaceFile(at: path, with: data)
                let readBack = try provider.readFile(at: path)
                let actualHash = WallpaperSHA256.hexDigest(of: readBack)
                guard actualHash == entry.sha256 else {
                    throw WallpaperTransactionError.readbackMismatch(
                        fileName: entry.fileName,
                        expectedSHA256: entry.sha256,
                        actualSHA256: actualHash
                    )
                }
                if entry.wasLocked {
                    _ = try? provider.setFileLocked(true, at: path)
                }
                backupStore.removeStaged(fileName: entry.fileName)
            }
            emit(.restore, level: .info, "已恢复 \(originals.count) 个原装壁纸并完成 SHA-256 校验")
            steps.append(
                WallpaperTransactionStep(
                    stage: .restore,
                    title: "写回原装壁纸并校验",
                    detail: "\(originals.count) / \(originals.count) 恢复并核对一致",
                    durationSeconds: Date().timeIntervalSince(writeStart),
                    succeeded: true
                )
            )
            return WallpaperTransactionReport(
                succeeded: true,
                processedFileNames: originals.map(\.0.fileName),
                steps: steps,
                rolledBack: false,
                rollbackVerified: false,
                errorDescription: nil
            )
        } catch {
            emit(.restore, level: .error, "恢复失败，尝试回退到恢复前状态：\(error.localizedDescription)")
            steps.append(
                WallpaperTransactionStep(
                    stage: .restore,
                    title: "写回原装壁纸并校验",
                    detail: error.localizedDescription,
                    durationSeconds: Date().timeIntervalSince(writeStart),
                    succeeded: false
                )
            )
            return rollbackFromSnapshot(
                snapshotDirectory: preRestoreDir,
                targetFileNames: originals.map(\.0.fileName),
                provider: provider,
                cacheDirectory: cacheDirectory,
                steps: steps,
                originalError: error.localizedDescription
            )
        }
    }

    // MARK: - 失败回滚与回滚后二次校验

    private func rollbackFromSnapshot(
        snapshotDirectory: URL?,
        targetFileNames: [String],
        provider: any WallpaperAccessProvider,
        cacheDirectory: String,
        steps: [WallpaperTransactionStep],
        originalError: String
    ) -> WallpaperTransactionReport {
        var mutableSteps = steps
        let start = Date()
        guard let snapshotDirectory else {
            // 恢复前目标目录原本无文件（未创建快照），回滚时清理中途新写入的残留文件
            if !targetFileNames.isEmpty {
                for name in targetFileNames {
                    let fullPath = cacheDirectory + "/" + name
                    if (try? provider.isFileLocked(at: fullPath)) == true {
                        _ = try? provider.setFileLocked(false, at: fullPath)
                    }
                    _ = try? provider.deleteFile(at: fullPath)
                }
            }
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: mutableSteps,
                rolledBack: !targetFileNames.isEmpty,
                rollbackVerified: !targetFileNames.isEmpty,
                errorDescription: originalError
            )
        }

        do {
            let items = try backupStore.loadVerifiedSnapshot(in: snapshotDirectory)
            let snapshotNames = Set(items.map(\.0.fileName))
            for (entry, data) in items {
                let fullPath = cacheDirectory + "/" + entry.fileName
                if (try? provider.isFileLocked(at: fullPath)) == true {
                    _ = try? provider.setFileLocked(false, at: fullPath)
                }
                try provider.replaceFile(at: fullPath, with: data)
                let readBack = try provider.readFile(at: fullPath)
                let actualHash = WallpaperSHA256.hexDigest(of: readBack)
                guard actualHash == entry.sha256 else {
                    throw WallpaperTransactionError.readbackMismatch(
                        fileName: entry.fileName,
                        expectedSHA256: entry.sha256,
                        actualSHA256: actualHash
                    )
                }
                if entry.wasLocked {
                    _ = try? provider.setFileLocked(true, at: fullPath)
                }
            }
            // 清理事务开始前不存在、中途新创建的目标文件
            for extraName in targetFileNames where !snapshotNames.contains(extraName) {
                let extraPath = cacheDirectory + "/" + extraName
                if (try? provider.isFileLocked(at: extraPath)) == true {
                    _ = try? provider.setFileLocked(false, at: extraPath)
                }
                try provider.deleteFile(at: extraPath)
            }
            emit(.rollback, level: .info, "自动回滚成功并逐文件核验 SHA-256 一致（\(items.count) 个文件）")
            mutableSteps.append(
                WallpaperTransactionStep(
                    stage: .rollback,
                    title: "失败自动回滚与复核",
                    detail: "已整套还原 \(items.count) 个原文件并通过 SHA-256 复核",
                    durationSeconds: Date().timeIntervalSince(start),
                    succeeded: true
                )
            )
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: mutableSteps,
                rolledBack: true,
                rollbackVerified: true,
                errorDescription: originalError
            )
        } catch {
            emit(.rollback, level: .error, "自动回滚未完全通过：\(error.localizedDescription)")
            mutableSteps.append(
                WallpaperTransactionStep(
                    stage: .rollback,
                    title: "失败自动回滚与复核",
                    detail: "回滚异常：\(error.localizedDescription)",
                    durationSeconds: Date().timeIntervalSince(start),
                    succeeded: false
                )
            )
            return WallpaperTransactionReport(
                succeeded: false,
                processedFileNames: [],
                steps: mutableSteps,
                rolledBack: true,
                rollbackVerified: false,
                errorDescription: "\(originalError)（回滚异常：\(error.localizedDescription)）"
            )
        }
    }

    private func emit(
        _ stage: WallpaperDiagnosticStage,
        level: WallpaperDiagnosticLevel,
        _ message: String,
        fields: [String: String] = [:]
    ) {
        hooks.onDiagnostic?(
            WallpaperDiagnosticEvent(stage: stage, level: level, message: message, fields: fields))
    }
}

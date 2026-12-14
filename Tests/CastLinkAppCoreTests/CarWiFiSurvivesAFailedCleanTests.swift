import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 钥匙串的替身：一小块字节，删除可以叫它失败几回。
private final class FlakyKeychain: @unchecked Sendable {
    struct Refused: Error {}

    private let lock = NSLock()
    private var blob: Data?
    private var deletesToFail = 0
    private var deletesTried = 0

    var data: Data? { lock.withLock { blob } }
    /// 被叫过几回删除（成没成都算）。
    var deletes: Int { lock.withLock { deletesTried } }
    /// 接下来的这么多回删除失败。
    func failDeletes(_ count: Int) { lock.withLock { deletesToFail = count } }

    var storage: CarWiFiSecretStorage {
        CarWiFiSecretStorage(
            read: { [self] in lock.withLock { blob } },
            write: { [self] data in lock.withLock { blob = data } },
            delete: { [self] in
                try lock.withLock {
                    deletesTried += 1
                    if deletesToFail > 0 {
                        deletesToFail -= 1
                        throw Refused()
                    }
                    blob = nil
                }
            })
    }
}

/// 启动时全清（数据格式号对不上、头一次装）要把钥匙串里存着的车机热点一起清掉。钥匙串那一下删不掉的时候：
///
/// - 旧的那一块当场就读不到了（记录带着「哪一代」的记号，全清换一代，不是这一代的读出来当空）；
/// - 之后新存的不受牵连——出过的事：头一回没删掉记成「待补清」，用户随后存了新的，下一次启动「补清」把整项
///   删了，新存的跟着没了；
/// - 没删掉的那一块，下次存的时候直接盖掉，或者之后哪次启动顺手删掉（只删不是这一代的）。
final class CarWiFiSurvivesAFailedCleanTests: XCTestCase {
    private static let keyA = "easyconn.reverse|HU-ALPHA"
    private static let keyB = "easyconn.reverse|HU-BRAVO"
    private static let old = CarWiFiCredentials(networkName: "Old-AP", password: "old-pass-123")
    private static let new = CarWiFiCredentials(networkName: "New-AP", password: "new-pass-123")
    private static let other = CarWiFiCredentials(networkName: "Other-AP", password: "other-pass-1")

    private func save(_ wifi: CarWiFiCredentials, for key: String, in vault: CarWiFiVault) throws {
        try vault.save(networkName: wifi.networkName, password: wifi.password, for: key)
    }

    /// 一次启动：照 App 入口的接法，新建一个库、核对数据格式。
    private func launch(
        _ store: InMemoryKeyValueStore, _ keychain: FlakyKeychain, notes: RecordingNotes = RecordingNotes(),
        targetVersion: Int = AppDataSchema.currentVersion
    ) async -> (vault: CarWiFiVault, outcome: AppDataSchema.ResetOutcome) {
        let vault = CarWiFiVault(storage: keychain.storage)
        let outcome = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: vault, clearDiagnostics: {}, notes: notes, targetVersion: targetVersion)
        return (vault, outcome)
    }

    /// 钥匙串里留着以前的一份（旧版本存的、卸载重装前存的），键值存储是空的（头一次启动）。
    private func leftoverFromBefore() throws -> (InMemoryKeyValueStore, FlakyKeychain) {
        let keychain = FlakyKeychain()
        try save(Self.old, for: Self.keyA, in: CarWiFiVault(storage: keychain.storage))
        return (InMemoryKeyValueStore(), keychain)
    }

    /// 头一回清理没删掉：旧的当场读不到；之后同一台重新存、另一台新存，下一次启动都还在。
    func testWhatIsSavedAfterAFailedCleanIsStillThereOnTheNextLaunch() async throws {
        let (store, keychain) = try leftoverFromBefore()
        keychain.failDeletes(1)
        let notes = RecordingNotes()
        let first = await launch(store, keychain, notes: notes)
        XCTAssertTrue(first.outcome.succeeded)
        XCTAssertEqual(first.outcome.left, [.carWiFi], "没删掉这件事写在结果里")
        XCTAssertEqual(notes.notes(about: "app.data_reset").last?["left"], "carWiFi", "也写在记录里")
        XCTAssertEqual(AppDataSchema.storedVersion(in: store), AppDataSchema.currentVersion)
        XCTAssertNil(try first.vault.credentials(for: Self.keyA), "没删掉的那一份也读不到了")
        XCTAssertEqual(first.vault.summaries(), [:])
        XCTAssertEqual(AppDataSchema.pendingRetries(in: store), [], "热点不记「待补清」")

        try save(Self.new, for: Self.keyA, in: first.vault)
        try save(Self.other, for: Self.keyB, in: first.vault)

        let second = await launch(store, keychain)
        XCTAssertEqual(try second.vault.credentials(for: Self.keyA), Self.new, "同一台重新存的还在")
        XCTAssertEqual(try second.vault.credentials(for: Self.keyB), Self.other, "新存的另一台还在")
        XCTAssertEqual(second.vault.summaries().count, 2)
        XCTAssertFalse(second.outcome.didReset)
    }

    /// 连着两次启动都删不掉：旧的一直读不到；这当中、这之后存的都留着。删得掉的那一次启动把没人要的那一块
    /// 顺手删了（那时还没存过新的）。
    func testTwoFailedCleansInARowNeverBringTheOldBackNorLoseTheNew() async throws {
        let (store, keychain) = try leftoverFromBefore()
        keychain.failDeletes(2)
        let first = await launch(store, keychain)
        XCTAssertNil(try first.vault.credentials(for: Self.keyA))
        let second = await launch(store, keychain)
        XCTAssertNil(try second.vault.credentials(for: Self.keyA), "第二次也没删掉：照旧读不到")
        XCTAssertNotNil(keychain.data, "前提：那一块还在钥匙串里")

        let third = await launch(store, keychain)
        XCTAssertNil(keychain.data, "删得掉了：没人要的那一块删掉")
        try save(Self.new, for: Self.keyA, in: third.vault)
        let fourth = await launch(store, keychain)
        XCTAssertEqual(try fourth.vault.credentials(for: Self.keyA), Self.new)

        // 没删掉、接着就存了新的：新的把那一块盖掉，旧的不跟着回来。
        let (store2, keychain2) = try leftoverFromBefore()
        keychain2.failDeletes(2)
        let again = await launch(store2, keychain2)
        try save(Self.other, for: Self.keyB, in: again.vault)
        let later = await launch(store2, keychain2)
        XCTAssertEqual(later.vault.summaries().keys.sorted(), [Self.keyB], "只有新存的那一台")
        XCTAssertEqual(try later.vault.credentials(for: Self.keyB), Self.other)
    }

    /// 以后数据格式再加号：那一次全清同样换一代，删不掉也读不到旧的，新存的留着。
    func testALaterFormatBumpHidesWhatWasSavedBeforeEvenIfItCannotBeDeleted() async throws {
        let (store, keychain) = (InMemoryKeyValueStore(), FlakyKeychain())
        let first = await launch(store, keychain)
        try save(Self.old, for: Self.keyA, in: first.vault)
        let same = await launch(store, keychain)
        XCTAssertEqual(try same.vault.credentials(for: Self.keyA), Self.old, "前提：平常的启动读得到")

        keychain.failDeletes(1)
        let next = AppDataSchema.currentVersion + 1
        let bumped = await launch(store, keychain, targetVersion: next)
        XCTAssertTrue(bumped.outcome.didReset)
        XCTAssertNil(try bumped.vault.credentials(for: Self.keyA))
        try save(Self.new, for: Self.keyB, in: bumped.vault)
        let after = await launch(store, keychain, targetVersion: next)
        XCTAssertEqual(after.vault.summaries().keys.sorted(), [Self.keyB])
    }

    /// 全清之后用户改的设置、留着不清的那几样（安装标识）在之后的启动里都不动；诊断也不再清第二遍。
    func testLaterLaunchesAfterAFailedCleanLeaveSettingsAndTheInstallIdentifierAlone() async throws {
        let (store, keychain) = try leftoverFromBefore()
        store.set(Data("install-1".utf8), forKey: AppDataSchema.installIdentifierKey)
        keychain.failDeletes(3)
        let notes = RecordingNotes()
        var diagnosticsCleared = 0
        let vault = CarWiFiVault(storage: keychain.storage)
        _ = await AppDataSchema.prepareStorageOnLaunch(
            store: store, carWiFi: vault, clearDiagnostics: { diagnosticsCleared += 1 }, notes: notes)
        SettingsStore(store: store).save(
            CastSettings(resolution: .hd720, maxFrameRate: 30, sendsAudio: false))

        for _ in 0..<2 {
            let outcome = await AppDataSchema.prepareStorageOnLaunch(
                store: store, carWiFi: CarWiFiVault(storage: keychain.storage),
                clearDiagnostics: { diagnosticsCleared += 1 }, notes: notes)
            XCTAssertFalse(outcome.didReset)
        }
        XCTAssertEqual(SettingsStore(store: store).load().maxFrameRate, 30, "用户改的设置还在")
        XCTAssertEqual(store.data(forKey: AppDataSchema.installIdentifierKey), Data("install-1".utf8))
        XCTAssertEqual(diagnosticsCleared, 1, "诊断只在全清那一次清")
        XCTAssertFalse(AppDataSchema.needsReset(in: store))
    }

    /// 旧版本留下的「热点待补清」那一格：不照它把整项删掉（这当中存的新热点分不出来，删了就是丢），那一格拿掉。
    func testAPendingCleanLeftByAnEarlierBuildDoesNotWipeTheVault() async throws {
        let (store, keychain) = (InMemoryKeyValueStore(), FlakyKeychain())
        store.set(Data("\(AppDataSchema.currentVersion)".utf8), forKey: AppDataSchema.versionKey)
        store.set(try JSONEncoder().encode(["carWiFi"]), forKey: AppDataSchema.pendingRetryKey)
        try save(Self.new, for: Self.keyA, in: CarWiFiVault(storage: keychain.storage))

        let launched = await launch(store, keychain)
        XCTAssertEqual(try launched.vault.credentials(for: Self.keyA), Self.new, "存着的不动")
        XCTAssertEqual(AppDataSchema.pendingRetries(in: store), [])
        XCTAssertFalse(AppDataSchema.needsReset(in: store))
        XCTAssertEqual(keychain.deletes, 0, "没去删钥匙串")
    }

    /// 库自己的规矩：不是这一代的那一块读出来当空；存的时候从头存、盖掉它；清一台的时候把那一块整项删掉。
    /// 没人说过是哪一代的库（没经过启动核对那一步）不挑：存着的都认，免得读不到。
    func testTheVaultTreatsARecordOfAnotherGenerationAsEmpty() throws {
        let keychain = FlakyKeychain()
        let before = CarWiFiVault(storage: keychain.storage)
        before.use(generation: "before")
        try save(Self.old, for: Self.keyA, in: before)

        let untold = CarWiFiVault(storage: keychain.storage)
        XCTAssertEqual(try untold.credentials(for: Self.keyA), Self.old, "没人说过是哪一代：都认")

        let now = CarWiFiVault(storage: keychain.storage)
        now.use(generation: "now")
        XCTAssertNil(try now.credentials(for: Self.keyA))
        XCTAssertEqual(now.summaries(), [:])
        try save(Self.new, for: Self.keyB, in: now)
        XCTAssertEqual(now.summaries().keys.sorted(), [Self.keyB], "从头存：旧的那一台不跟着回来")
        XCTAssertNil(try before.credentials(for: Self.keyB), "反过来也一样：上一代的库读不到这一代的")

        try save(Self.old, for: Self.keyA, in: before)
        try now.clear(for: Self.keyA)
        XCTAssertNil(keychain.data, "清一台时碰上不是这一代的那一块：整项删掉")

        try save(Self.old, for: Self.keyA, in: before)
        try before.discardOtherGenerations()
        XCTAssertNotNil(keychain.data, "是这一代的不删")
        try now.discardOtherGenerations()
        XCTAssertNil(keychain.data, "不是这一代的删掉")
    }
}

import SwiftData
import XCTest
@testable import CopyoCore

/// 「删除所有数据」之后重启时的清库：同一次最多清一次，记录清不掉也一样。
final class StoreScrubTests: XCTestCase {

    private var root: URL!
    private var store: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var request: ScrubRequest!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("copyo-\(UUID().uuidString)")
        store = try CopyoStore.storeURL(in: root)
        suite = "copyo-scrub-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        request = ScrubRequest(defaults: defaults)
    }

    override func tearDown() {
        chflags(store.path, 0)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func save(_ texts: String...) throws { try save(texts) }

    private func save(_ texts: [String]) throws {
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            for text in texts { _ = try ClipSaver.save(text: text, source: .local, historyLimit: nil, in: context) }
        }
    }

    private func deleteEverything() throws {
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            try context.fetch(FetchDescriptor<ClipItem>()).forEach(context.delete)
            try context.save()
        }
    }

    private func texts() throws -> [String] {
        try autoreleasepool {
            try ModelContext(CopyoStore.makeContainer(url: store, cloudKit: false)).fetch(FetchDescriptor<ClipItem>()).compactMap(\.plainText).sorted()
        }
    }

    /// 库所在的目录里还捞不捞得到这段文字
    private func leftovers(of text: String) throws -> Bool {
        let folder = store.deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])?.compactMap { $0 as? URL } ?? []
        return try files.contains { file in
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return false }
            return try Data(contentsOf: file).range(of: Data(text.utf8)) != nil
        }
    }

    /// 只让这一个文件删不掉、改不了
    private func lock(_ url: URL) throws { XCTAssertEqual(chflags(url.path, UInt32(UF_IMMUTABLE)), 0) }
    private func unlock(_ url: URL) throws { XCTAssertEqual(chflags(url.path, 0), 0) }

    private func launch(restarted: Bool, usedICloud: Bool = false) -> StoreScrub.Outcome {
        request.run(storeAt: store, justRestarted: restarted, usedICloud: usedICloud)
    }

    private func rows() throws -> Int {
        try autoreleasepool {
            try ModelContext(CopyoStore.makeContainer(url: store, cloudKit: false)).fetchCount(FetchDescriptor<ClipItem>())
        }
    }

    func testScrubsOnlyOnceEvenIfTheMarkerSurvives() throws {
        try save("old")
        try deleteEverything()
        let target = try XCTUnwrap(StoreScrub.identity(ofStoreAt: store))
        XCTAssertEqual(StoreScrub.run(at: store, target: target, legacy: false), .done)
        try save("new-1", "new-2")
        // 标记没能清掉，下一次启动又看到它
        XCTAssertEqual(StoreScrub.run(at: store, target: target, legacy: false), .alreadyDone)
        XCTAssertEqual(try rows(), 2)
    }

    func testIdentitySurvivesOrdinaryWrites() throws {
        try save("a")
        let before = StoreScrub.identity(ofStoreAt: store)
        try save("b", String(repeating: "x", count: 400_000))
        XCTAssertEqual(StoreScrub.identity(ofStoreAt: store), before)
    }

    func testNothingToDoWithoutAMarker() throws {
        try save("a")
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: false), .notNeeded)
        XCTAssertEqual(try rows(), 1)
    }

    /// 只有主文件删不掉。刚才的删除还只记在 `-wal` 里，这时把它删了，删掉的内容会全部回来
    func testFailedScrubKeepsTheWriteAheadLog() throws {
        try save("old")
        try autoreleasepool {
            let container = try CopyoStore.makeContainer(url: store, cloudKit: false)
            let context = ModelContext(container)
            try context.fetch(FetchDescriptor<ClipItem>()).forEach(context.delete)
            try context.save()
            // 库还开着，删除只在 -wal 里
            let wal = URL(fileURLWithPath: store.path + "-wal")
            XCTAssertGreaterThan(try Data(contentsOf: wal).count, 0, "没有 -wal，这个测试就没测到东西")
            let mark = try XCTUnwrap(StoreScrub.identity(ofStoreAt: store))
            try lock(store)
            XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .failed)
            XCTAssertGreaterThan((try? Data(contentsOf: wal).count) ?? 0, 0)
            try unlock(store)
            XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .done)
            withExtendedLifetime(container) {}
        }
        XCTAssertEqual(try rows(), 0)
    }

    /// 没清成，接着用了一阵：之后存进来的一条都不能少，删掉的那些的残留照样要清掉
    func testClipsSavedAfterAFailedScrubAreKept() throws {
        let secret = "SECRET-" + String(repeating: "q", count: 300)
        try save((0..<200).map { "\(secret)-\($0)" })
        // 图片存在库外面单独的文件里
        let picture = "PICTURE-" + String(repeating: "z", count: 300_000)
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            context.insert(ClipItem(kind: .image, imageData: Data(picture.utf8)))
            try context.save()
        }
        XCTAssertTrue(try leftovers(of: picture))
        try deleteEverything()
        XCTAssertTrue(try leftovers(of: secret), "本来就没有残留，这个测试就没测到东西")
        let mark = try XCTUnwrap(StoreScrub.identity(ofStoreAt: store))
        try lock(store)
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .failed)
        try unlock(store)
        try save(["new-1", "new-2"])

        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["new-1", "new-2"])
        XCTAssertFalse(try leftovers(of: secret))
        XCTAssertFalse(try leftovers(of: picture))
        // 记录没清掉，下次又看到它，也不要紧
        try save(["new-3"])
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["new-1", "new-2", "new-3"])
    }

    // MARK: iCloud 开着时删，过后才点「完成擦除」

    /// iCloud 开着时删完不重启，用户接着用了几天，再点「完成擦除」：这几天存的一条都不能少
    func testClipsSavedBeforeFinishingTheICloudEraseAreKept() throws {
        let secret = "SECRET-" + String(repeating: "q", count: 300)
        try save([secret])
        try deleteEverything()
        request.erasedKeepingStore(at: store, sendingToICloud: true)
        XCTAssertEqual(launch(restarted: true), .notNeeded, "还没点完成，重启也不能清")
        try save(["new-1", "new-2"])
        request.finishErasing(storeAt: store, iCloud: nil)
        XCTAssertEqual(launch(restarted: true), .cleaned)
        XCTAssertEqual(try texts(), ["new-1", "new-2"])
        XCTAssertFalse(try leftovers(of: secret))
        XCTAssertEqual(request.takeNotice(after: .cleaned, historyOpened: true), .newerClipsKept)
        XCTAssertEqual(launch(restarted: true), .notNeeded)
    }

    /// 这期间什么都没存，才整个删掉
    func testFinishingTheICloudEraseWithNothingNewDeletesTheFile() throws {
        try save(["old"])
        try deleteEverything()
        request.erasedKeepingStore(at: store, sendingToICloud: true)
        let before = StoreScrub.identity(ofStoreAt: store)
        request.finishErasing(storeAt: store, iCloud: nil)
        XCTAssertEqual(launch(restarted: true), .done)
        XCTAssertNil(StoreScrub.identity(ofStoreAt: store), "\(before ?? "") 还在")
    }

    /// 旧版删的，升级后才点「完成擦除」，什么都没有记：空的就整个删，有内容就留着
    func testFinishingAnEraseMadeByAnOlderVersion() throws {
        try save(["old"])
        try deleteEverything()
        request.finishErasing(storeAt: store, iCloud: nil)
        XCTAssertEqual(launch(restarted: true), .done)
        XCTAssertEqual(request.takeNotice(after: .done, historyOpened: true), .everythingDeleted)

        try save(["a"])
        request.finishErasing(storeAt: store, iCloud: nil)
        XCTAssertEqual(launch(restarted: true), .cleaned)
        XCTAssertEqual(try texts(), ["a"])
    }

    /// 上一次的请求没清成，还留着；这次删除要等 iCloud。普通重启时不能照旧请求把库删了：
    /// 还没传到 iCloud 的删除就记在这个库里
    func testWaitingForICloudWithdrawsAnEarlierRequest() throws {
        try save(["old"])
        try deleteEverything()
        request.erased(storeAt: store)
        try lock(store)
        XCTAssertEqual(launch(restarted: true), .failed)
        try unlock(store)
        defaults.set(true, forKey: "pendingStoreScrub")     // 1.3.1 留下的那种
        request.erasedKeepingStore(at: store, sendingToICloud: true)
        let before = StoreScrub.identity(ofStoreAt: store)
        XCTAssertEqual(launch(restarted: true), .notNeeded)
        XCTAssertEqual(StoreScrub.identity(ofStoreAt: store), before)
    }

    // MARK: 没删掉的备份

    private func makeBackup(_ stamp: String) throws -> URL {
        let backup = root.appendingPathComponent("Copyo Backup \(stamp)", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: backup.appendingPathComponent(CopyoStore.storeName))
        return backup
    }

    /// 删除之后用户自己做的备份里是之后存的内容，不能列成「没删掉的」
    func testBackupsMadeAfterErasingAreNotReported() throws {
        let left = try makeBackup("2026-12-01 100000")
        request.erasedKeepingStore(at: store, sendingToICloud: true)
        let later = try makeBackup("2026-12-20 100000")
        XCTAssertEqual(request.backupsLeft(among: [left, later]).map(\.lastPathComponent), [left.lastPathComponent])
        XCTAssertTrue(request.knowsBackupsLeft)
    }

    /// 读不出来、或者旧版没记：说不清，有的都列出来，但不能请用户都删掉
    func testUnreadableBackupFolderIsNotRememberedAsEmpty() throws {
        let left = try makeBackup("2026-12-01 100000")
        XCTAssertFalse(request.knowsBackupsLeft)
        request.erasedKeepingStore(at: store, sendingToICloud: true)
        XCTAssertTrue(request.knowsBackupsLeft)
        try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: root.path)
        request.erased(storeAt: store)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertFalse(request.knowsBackupsLeft)
        XCTAssertEqual(request.backupsLeft(among: [left]), [left])
    }

    private var reminds: Bool {
        get { defaults.bool(forKey: ScrubRequest.icloudCopyMayRemainKey) }
        set { defaults.set(newValue, forKey: ScrubRequest.icloudCopyMayRemainKey) }
    }
    private let deletedAt = Date(timeIntervalSince1970: 1_000)
    /// 「删除所有数据」：库里有东西的，存盘时先记一次本机删除
    private func erase(wasEmpty: Bool = false, icloud: Bool = true, downloaded: Bool = true) {
        if !wasEmpty { request.deletedLocally(at: deletedAt) }
        request.erasedKeepingStore(at: store, sendingToICloud: icloud, downloaded: downloaded)
    }
    private func export() { request.exported(startedAt: deletedAt + 1) }
    private func finish(failing: Bool = false, attached: Bool = true) {
        var sync = CloudSyncFaults()
        if failing { sync.finished(store: "S", type: 2, succeeded: false, error: nil) }
        request.finishErasing(storeAt: store, iCloud: attached ? sync : nil)
    }

    /// iCloud 关着时删的要提醒。照提示打开 iCloud 再删一遍，要等导出成功、又点了「完成擦除」，提醒才消失
    func testICloudReminderGoesAwayOnceTheDeletionWasSent() {
        for attached in [true, false] {     // 传完才关掉 iCloud 的也算
            erase(icloud: false)
            XCTAssertTrue(reminds)
            erase()
            XCTAssertTrue(reminds, "传没传到还不知道")
            export()
            XCTAssertTrue(reminds, "还没点完成")
            request = ScrubRequest(defaults: defaults)      // 传完之后重开过
            finish(attached: attached)
            XCTAssertFalse(reminds)
        }
    }

    func testICloudReminderStaysWhenTheDeletionMayNotHaveBeenSent() {
        let cases: [(String, () -> Void)] = [
            ("没导出过", { self.erase(); self.finish() }),
            ("和删除同一刻开始的导出", { self.erase(); self.request.exported(startedAt: self.deletedAt); self.finish() }),
            ("删除之前就开始的导出", { self.erase(); self.request.exported(startedAt: self.deletedAt - 1); self.finish() }),
            ("导出成功过，之后又在报错", { self.erase(); self.export(); self.finish(failing: true) }),
            ("又删了一遍", { self.erase(); self.export(); self.erase(); self.finish() }),
            ("传完之后又删了别的", { self.erase(); self.export(); self.request.deletedLocally(at: self.deletedAt + 2); self.export(); self.finish() }),
            ("关掉 iCloud 又删了一遍", { self.erase(); self.export(); self.erase(icloud: false); self.finish(attached: false) }),
        ]
        for (name, steps) in cases {
            reminds = false
            steps()
            XCTAssertTrue(reminds, name)
        }
    }

    /// 刚清空历史、马上又删除所有数据：库是空的，但清空的那些还在排队，清库会把它们一起丢掉
    func testErasingRightAfterClearingTheHistoryWaitsForThoseDeletions() {
        // 没连上 iCloud
        request.deletedLocally(at: deletedAt)
        erase(wasEmpty: true, downloaded: false)
        XCTAssertTrue(request.hasUnsentDeletions)
        finish()
        XCTAssertTrue(reminds)
        // 连着、删之前传成过：清空的那些照样要等下一次导出
        reminds = false
        export()
        request.deletedLocally(at: deletedAt + 2)
        erase(wasEmpty: true)
        XCTAssertTrue(request.hasUnsentDeletions)
        request.exported(startedAt: deletedAt + 1)
        finish()
        XCTAssertTrue(reminds)
        reminds = false
        erase(wasEmpty: true)
        request.exported(startedAt: deletedAt + 3)
        finish()
        XCTAssertFalse(reminds)
    }

    /// 真没有东西要传：以前的删除都导出过了
    func testErasingAnEmptyHistoryDoesNotLeaveAReminder() {
        erase(wasEmpty: true)
        finish()
        XCTAssertTrue(reminds, "还没有记录，当成刚删过")
        export()
        reminds = false
        erase(wasEmpty: true, downloaded: false)
        finish()
        XCTAssertFalse(reminds)
        // 连点两次，第二次才通了：用第二次的
        reminds = true
        erase(wasEmpty: true, downloaded: false)
        erase(wasEmpty: true)
        finish()
        XCTAssertFalse(reminds)
    }

    /// 以前就在提醒的：没从 iCloud 下载过就删，云端留着的这台还没见过，删不到
    func testAnOldReminderStaysUntilTheHistoryWasDownloadedBeforeErasing() {
        for wasEmpty in [false, true] {
            reminds = true
            erase(wasEmpty: wasEmpty, downloaded: false)
            export()
            finish()
            XCTAssertTrue(reminds)
            erase(wasEmpty: wasEmpty)
            export()
            finish()
            XCTAssertFalse(reminds)
        }
    }

    /// 等着传的时候退出了账号：排着队的删除没了，重新登录后的导出不算
    func testSigningOutWhileWaitingKeepsTheReminder() {
        erase()
        request.signedOut()
        export()
        finish()
        XCTAssertTrue(reminds)
        // 重新登录、下载回来、再删一遍，就好了
        erase()
        export()
        finish()
        XCTAssertFalse(reminds)
        // 传到之后才退出的不影响
        erase()
        export()
        request.signedOut()
        finish()
        XCTAssertFalse(reminds)
    }

    /// 本机的删除都靠存盘这一处记下来
    func testSavingNotesDeletionsOnly() throws {
        let container = try ModelContainer(for: ClipItem.self, Pinboard.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var clock = deletedAt
        let save = { try self.request.save(context) { clock += 10; return clock } }
        let sentAfter = { (change: () throws -> Void) throws -> Bool in
            self.request.exported(startedAt: clock + 1)
            XCTAssertFalse(self.request.hasUnsentDeletions)
            try change()
            try save()
            return !self.request.hasUnsentDeletions
        }
        let clip = ClipItem(kind: .text, plainText: "a"), board = Pinboard(name: "b", sortIndex: 0)
        XCTAssertTrue(try sentAfter { context.insert(clip); context.insert(board) }, "只新增的不记")
        XCTAssertTrue(try sentAfter { clip.pinboard = board }, "只改动的不记")
        XCTAssertFalse(try sentAfter { context.delete(board) }, "删 Pinboard")
        let start = clock
        XCTAssertFalse(try sentAfter { context.delete(clip) }, "删一条")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ClipItem>()), 0)
        // 记的是存完之后的时间：存盘途中开始的导出不算
        XCTAssertEqual(clock, start + 20)
        request.exported(startedAt: start + 15)
        XCTAssertTrue(request.hasUnsentDeletions)
        request.exported(startedAt: start + 21)
        XCTAssertFalse(request.hasUnsentDeletions)
    }

    /// 旧版删的，没有记时间：之后导出成功过才清
    func testReminderForAnEraseMadeByAnOlderVersion() {
        defaults.set(true, forKey: ScrubRequest.cloudWipePendingKey)
        finish()
        XCTAssertTrue(reminds)
        reminds = false
        defaults.set(true, forKey: ScrubRequest.cloudWipePendingKey)
        request.exported(startedAt: Date())
        finish()
        XCTAssertFalse(reminds)
    }

    // MARK: 什么时候可以整个删

    func testStoreWithOnlyAPinboardIsKept() throws {
        try save(["old"])
        try deleteEverything()
        request.erased(storeAt: store)
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            context.insert(Pinboard(name: "mine", sortIndex: 0))
            try context.save()
        }
        XCTAssertEqual(launch(restarted: true), .cleaned)
        XCTAssertEqual(try autoreleasepool {
            try ModelContext(CopyoStore.makeContainer(url: store, cloudKit: false)).fetchCount(FetchDescriptor<Pinboard>())
        }, 1)
    }

    /// 「完成擦除」没清成，用户为了腾空间清空了历史再重开：这些删除还没传到 iCloud，就记在这个库里，不能整个删
    func testStoreEmptiedByTheUserLaterIsKeptIfItUsedICloud() throws {
        try save(["old"])
        try deleteEverything()
        request.erasedKeepingStore(at: store, sendingToICloud: true)
        try save(["new"])
        request.finishErasing(storeAt: store, iCloud: nil)
        try lock(store)
        XCTAssertEqual(launch(restarted: true, usedICloud: true), .notCleaned)
        try unlock(store)
        try deleteEverything()
        let before = StoreScrub.identity(ofStoreAt: store)
        XCTAssertEqual(launch(restarted: false, usedICloud: true), .cleaned)
        XCTAssertEqual(StoreScrub.identity(ofStoreAt: store), before)
        XCTAssertEqual(launch(restarted: false, usedICloud: true), .notNeeded)
    }

    /// 从没用过 iCloud 的，没重启成、用户自己退出再打开，照样整个删；刚为此重启的，用过 iCloud 也删
    func testEmptyStoreIsStillDeletedWhenNothingCanComeBack() throws {
        for (restarted, usedICloud) in [(false, false), (true, true)] {
            try save(["old"])
            try deleteEverything()
            request.finishErasing(storeAt: store, iCloud: nil)
            XCTAssertEqual(launch(restarted: restarted, usedICloud: usedICloud), .done)
        }
    }

    // MARK: 说哪句话

    func testNoticeSaysEverythingIsGoneOnlyWhenItIs() throws {
        let expected: [(StoreScrub.Outcome, ScrubRequest.Notice?)] = [
            (.done, .everythingDeleted), (.failed, .everythingDeletedFileRemains), (.cleaned, .newerClipsKept),
            (.notCleaned, .leftoversRemain), (.notNeeded, nil), (.alreadyDone, nil),
        ]
        try save(["a"])
        for (outcome, notice) in expected {
            request.erased(storeAt: store)
            XCTAssertEqual(request.takeNotice(after: outcome, historyOpened: true), notice)
            XCTAssertNil(request.takeNotice(after: outcome, historyOpened: true), "只说一次")
            // 没重启成，当场说过了
            request.erased(storeAt: store)
            request.toldAlready()
            XCTAssertNil(request.takeNotice(after: outcome, historyOpened: true))
        }
    }

    /// 历史打不开时先不说残留没清完，也不算说过
    func testNoticeWaitsUntilTheHistoryOpens() {
        request.erased(storeAt: store)
        XCTAssertNil(request.takeNotice(after: .notCleaned, historyOpened: false))
        XCTAssertEqual(request.takeNotice(after: .cleaned, historyOpened: true), .newerClipsKept)
        request.erased(storeAt: store)
        XCTAssertEqual(request.takeNotice(after: .done, historyOpened: false), .everythingDeleted)
    }

    /// 文件没删成：那一次启动说都删了；之后存了新内容，再启动不管清没清成都不再说
    func testFailureIsAnnouncedOnlyOnce() throws {
        try save(["old"])
        try deleteEverything()
        request.erased(storeAt: store)
        try lock(store)
        XCTAssertEqual(launch(restarted: true), .failed)
        XCTAssertEqual(request.takeNotice(after: .failed, historyOpened: true), .everythingDeletedFileRemains)
        try unlock(store)
        try save(["new"])
        try lock(store)
        XCTAssertEqual(launch(restarted: true), .notCleaned)
        XCTAssertNil(request.takeNotice(after: .notCleaned, historyOpened: true))
        try unlock(store)
        XCTAssertEqual(launch(restarted: true), .cleaned)
        XCTAssertNil(request.takeNotice(after: .cleaned, historyOpened: true))
        XCTAssertEqual(try texts(), ["new"])
    }

    #if os(macOS)
    /// 就地清理要先有地方放得下重写的那一份。空间不够时内容一条不少，腾出空间再清就成
    func testCleaningWithoutEnoughSpaceLosesNothing() throws {
        let image = root.appendingPathComponent("disk.dmg"), volume = root.appendingPathComponent("volume")
        guard hdiutil("create", "-size", "12m", "-fs", "APFS", "-volname", "copyo-scrub", image.path),
              hdiutil("attach", image.path, "-mountpoint", volume.path, "-nobrowse") else {
            throw XCTSkip("这台机器上挂不了磁盘映像")
        }
        defer { _ = hdiutil("detach", volume.path, "-force") }
        store = try CopyoStore.storeURL(in: volume)
        let secret = "SECRET-" + String(repeating: "q", count: 300)
        try save([secret])
        try deleteEverything()
        request.erased(storeAt: store)
        let kept = (0..<30).map { "\($0)-" + String(repeating: "k", count: 60_000) }.sorted()
        try save(kept)

        let filler = volume.appendingPathComponent("filler")
        XCTAssertTrue(FileManager.default.createFile(atPath: filler.path, contents: nil))
        let handle = try FileHandle(forWritingTo: filler)
        for size in [65_536, 4096] { while (try? handle.write(contentsOf: Data(repeating: 1, count: size))) != nil {} }
        try? handle.close()
        XCTAssertEqual(launch(restarted: true), .notCleaned)
        XCTAssertEqual(request.takeNotice(after: .notCleaned, historyOpened: true), .leftoversRemain)

        try FileManager.default.removeItem(at: filler)
        XCTAssertEqual(try texts(), kept)
        XCTAssertEqual(launch(restarted: true), .cleaned)
        XCTAssertEqual(try texts(), kept)
        XCTAssertFalse(try leftovers(of: secret))
    }

    private func hdiutil(_ arguments: String...) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments + ["-quiet"]
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    #endif

    /// 从别的设备同步来的、时钟往回调之后复制的，时间都比点删除时早，也要留住
    func testNewContentIsRecognizedWithoutTrustingClocks() throws {
        try save(["old"])
        try deleteEverything()
        let mark = try XCTUnwrap(StoreScrub.identity(ofStoreAt: store))
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            let item = ClipItem(kind: .text, plainText: "synced")
            item.createdAt = Date(timeIntervalSince1970: 1000)
            context.insert(item)
            try context.save()
        }
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["synced"])
    }

    /// 旧版留下的是一个开关：有内容就只清残留，空的才整个删
    func testLegacyMarkerNeverDeletesClips() throws {
        try save("new history")
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: true), .cleaned)
        XCTAssertEqual(try rows(), 1)
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            try context.delete(model: ClipItem.self)
            try context.save()
        }
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: true), .done)
        // 读不出来的不能算空
        try Data(repeating: 0x41, count: 9000).write(to: store)
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: true), .notCleaned)
        XCTAssertEqual(try Data(contentsOf: store).count, 9000)
    }
}

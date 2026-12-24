import CopyoCore
import SwiftData
import XCTest

/// 整组移走、撞名、移走后能重建这几样在 `CopyoCoreTests.testSetAsideStoreMovesEverything`（iPhone 那边写的），这里不重复
final class StoreRecoveryTests: XCTestCase {
    private let fileManager = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fileManager.temporaryDirectory.appendingPathComponent("StoreRecovery-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try fileManager.removeItem(at: root)
    }

    /// 移不动时要抛错，原来的一样都不少
    func testLeavesEverythingInPlaceWhenTheMoveFails() throws {
        let store = try CopyoStore.storeURL(in: root)
        for name in ["Copyo.store", "Copyo.store-wal"] {
            try Data(name.utf8).write(to: store.deletingLastPathComponent().appendingPathComponent(name))
        }
        XCTAssertThrowsError(try CopyoStore.setAsideStore(at: store, fileManager: FailingFileManager()))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path), ["Copyo"])
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: store.deletingLastPathComponent().path).sorted(),
                       ["Copyo.store", "Copyo.store-wal"])
    }

    /// 只认自己留下的备份；删也只删它们
    func testFindsAndRemovesOnlyItsOwnBackups() throws {
        func makeStore() throws -> URL {
            let store = try CopyoStore.storeURL(in: root)
            try Data("store".utf8).write(to: store)
            let blobs = store.deletingLastPathComponent().appendingPathComponent(".Copyo_SUPPORT")
            try fileManager.createDirectory(at: blobs, withIntermediateDirectories: true)
            try Data("image".utf8).write(to: blobs.appendingPathComponent("image"))
            return store
        }
        let now = Date()
        let made = try (0..<2).map { _ in try CopyoStore.setAsideStore(at: makeStore(), date: now) }
        let store = try makeStore()

        // 名字不对的里面放着库文件也不认；名字对、里面没有库文件的也不认
        let theirs = ["Copyo Backup of my notes", "Copyo Backup", "Copyo Backup 2026-12-23", "Copyo Backup 2026-13-41 221010",
                      "Copyo Backup 2026-12-23 22.10.10", "Copyo Backup 2026-12-23 221010 1", "Copyo Backup 2026-12-23 221010 copy",
                      "Copyo Backup 2026-12-23 221010 ", "My Copyo Backup 2026-12-23 221010", "copyo Backup 2026-12-23 221010"]
        for name in theirs {
            let folder = root.appendingPathComponent(name)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("Copyo.store"))
        }
        try fileManager.createDirectory(at: root.appendingPathComponent("Copyo Backup 2020-01-01 000000"), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: root.appendingPathComponent("Copyo Backup 2020-01-02 000000"),
                                           withDestinationURL: root.appendingPathComponent(theirs[0]))

        let found = try CopyoStore.backups(ofStoreAt: store)
        XCTAssertEqual(Set(found.map(\.lastPathComponent)), Set(made.map(\.lastPathComponent)))

        for backup in found { try CopyoStore.removeBackup(at: backup) }
        XCTAssertEqual(try CopyoStore.backups(ofStoreAt: store), [])
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path).count, theirs.count + 3)
        XCTAssertEqual(try Data(contentsOf: store), Data("store".utf8))
    }

    /// 备份名是起名时的本机时间。之后换了时区，那个钟点在当地可能被夏令时跳过，照样要认得
    func testRecognizesABackupNamedInAnotherTimeZone() throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let store = try CopyoStore.storeURL(in: root)
        let backup = root.appendingPathComponent("Copyo Backup 2026-03-08 023000")
        try fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data().write(to: backup.appendingPathComponent("Copyo.store"))
        XCTAssertEqual(try CopyoStore.backups(ofStoreAt: store).map(\.lastPathComponent), [backup.lastPathComponent])
    }

    /// 跟着一起移进备份的用户文件不归我们删；留下来的文件夹也不再算备份
    func testKeepsTheUsersOwnFilesInABackup() throws {
        let store = try CopyoStore.storeURL(in: root)
        let folder = store.deletingLastPathComponent()
        let ours = ["Copyo.store", "Copyo.store-wal", "Copyo.store-shm", "Copyo.store-journal", ".Copyo_SUPPORT", "Copyo_ckAssets"]
        for name in ours + [".DS_Store", "Copyo.store.backup", "notes.txt"] {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        let backup = try CopyoStore.setAsideStore(at: store)
        try CopyoStore.removeBackup(at: backup)
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: backup.path).sorted(),
                       [".DS_Store", "Copyo.store.backup", "notes.txt"])
        XCTAssertEqual(try CopyoStore.backups(ofStoreAt: store), [])

        // 除了访达的 .DS_Store 没有别的，文件夹一起删
        for name in ours + [".DS_Store"] { try Data().write(to: CopyoStore.storeURL(in: root).deletingLastPathComponent().appendingPathComponent(name)) }
        let plain = try CopyoStore.setAsideStore(at: store)
        try CopyoStore.removeBackup(at: plain)
        XCTAssertFalse(fileManager.fileExists(atPath: plain.path))
    }

    /// 有一样删不掉时要抛错，剩下的还认得出来，下次能接着删
    func testKeepsABackupRecognizableWhenRemovalFails() throws {
        let store = try CopyoStore.storeURL(in: root)
        try Data().write(to: store)
        try Data().write(to: store.deletingLastPathComponent().appendingPathComponent("Copyo.store-wal"))
        let backup = try CopyoStore.setAsideStore(at: store)
        XCTAssertThrowsError(try CopyoStore.removeBackup(at: backup, fileManager: StubbornFileManager()))
        XCTAssertEqual(try CopyoStore.backups(ofStoreAt: store).map(\.lastPathComponent), [backup.lastPathComponent])
    }

    private final class StubbornFileManager: FileManager {
        override func removeItem(at url: URL) throws {
            if url.lastPathComponent == "Copyo.store-wal" { throw CocoaError(.fileWriteNoPermission) }
            try super.removeItem(at: url)
        }
    }

    private final class FailingFileManager: FileManager {
        override func moveItem(at srcURL: URL, to dstURL: URL) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}

import CopyoCore
import XCTest

final class StoreSetAsideTests: XCTestCase {
    private let fileManager = FileManager.default
    private var directory: URL!
    private var store: URL { directory.appendingPathComponent("Copyo.store") }

    override func setUpWithError() throws {
        directory = fileManager.temporaryDirectory.appendingPathComponent("StoreSetAside-\(UUID().uuidString)")
        let blobs = directory.appendingPathComponent(".Copyo_SUPPORT/_EXTERNAL_DATA")
        try fileManager.createDirectory(at: blobs, withIntermediateDirectories: true)
        for name in ["Copyo.store", "Copyo.store-wal", "Copyo.store-shm", "Copyo.store.backup", ".Copyo_SUPPORT/_EXTERNAL_DATA/image"] {
            try Data(name.utf8).write(to: directory.appendingPathComponent(name))
        }
    }

    override func tearDownWithError() throws {
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try fileManager.removeItem(at: directory)
    }

    func testMovesEverythingTheStoreOwnsAndNothingElse() throws {
        let now = Date()
        let backup = try CopyoStore.setAsideStore(at: store, now: now)
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: backup.path).sorted(),
                       [".Copyo_SUPPORT", "Copyo.store", "Copyo.store-shm", "Copyo.store-wal"])
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(".Copyo_SUPPORT/_EXTERNAL_DATA/image")),
                       Data(".Copyo_SUPPORT/_EXTERNAL_DATA/image".utf8))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: directory.path).sorted(),
                       [backup.lastPathComponent, "Copyo.store.backup"].sorted())
        // 同一秒再来一次也不会撞上、更不会盖掉前一份
        try Data("second".utf8).write(to: store)
        let second = try CopyoStore.setAsideStore(at: store, now: now)
        XCTAssertNotEqual(second, backup)
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("Copyo.store")), Data("Copyo.store".utf8))
    }

    /// 移到最后一样时失败：前面移走的要放回原位
    func testPutsEverythingBackWhenAMoveFails() throws {
        let before = try fileManager.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertThrowsError(try CopyoStore.setAsideStore(at: store, fileManager: FailingFileManager()))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: directory.path).sorted(), before)
    }

    private final class FailingFileManager: FileManager {
        override func moveItem(at srcURL: URL, to dstURL: URL) throws {
            if srcURL.lastPathComponent == "Copyo.store" { throw CocoaError(.fileWriteNoPermission) }
            try super.moveItem(at: srcURL, to: dstURL)
        }
    }
}

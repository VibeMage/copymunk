import SQLite3
import SwiftData
import XCTest
@testable import CopyoCore

/// 库打不开之后「备份并重新开始」：只要新的没建好，旧的就必须还在原处。
final class StoreStartOverTests: XCTestCase {

    private struct Refused: Error {}
    private let fm = FileManager.default
    private var root: URL!
    private var store: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("copyo-\(UUID().uuidString)")
        store = try CopyoStore.storeURL(in: root)
    }

    override func tearDown() {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try? fm.removeItem(at: root)
    }

    // MARK: 工具

    private func fill(_ url: URL, rows: Int) throws {
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: url, cloudKit: false))
            for i in 0..<rows {
                _ = try ClipSaver.save(text: "row \(i) \(String(repeating: "x", count: 300))", source: .local, historyLimit: nil, in: context)
            }
        }
    }

    private func rows(_ url: URL) throws -> Int {
        try autoreleasepool {
            let container = try CopyoStore.makeContainer(url: url, cloudKit: false)
            try CopyoStore.checkReadable(container)
            return try ModelContext(container).fetchCount(FetchDescriptor<ClipItem>())
        }
    }

    private func folders(in root: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("Copyo") }.sorted()
    }

    // MARK: 换成了

    func testBrokenStoreBecomesBackupAndNewOneWorks() throws {
        let names = ["Copyo.store", "Copyo.store-wal", "Copyo.store-shm", ".Copyo_SUPPORT/_EXTERNAL_DATA/A"]
        let junk = Data(repeating: 0x41, count: 65_536)
        let now = Date()
        var backups: Set<URL> = []
        // 第二次在同一秒：备份不能互相覆盖
        for _ in 0..<2 {
            try? fm.removeItem(at: store.deletingLastPathComponent())
            try fm.createDirectory(at: store.deletingLastPathComponent().appendingPathComponent(".Copyo_SUPPORT/_EXTERNAL_DATA"),
                                   withIntermediateDirectories: true)
            for name in names { try junk.write(to: store.deletingLastPathComponent().appendingPathComponent(name)) }
            XCTAssertThrowsError(try rows(store))
            backups.insert(try CopyoStore.startOver(at: store, date: now) { XCTAssertEqual(try rows(store), 0) })
        }
        XCTAssertEqual(backups.count, 2)
        for backup in backups {
            for name in names { XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(name)), junk, name) }
        }
        try fill(store, rows: 3)
        XCTAssertEqual(try rows(store), 3)
    }

    // MARK: 没换成

    /// 新库建不出来（这里用只读的上级目录代替）：旧库一个字节都不动，也没去试开
    func testNothingChangesWhenNewStoreCannotBeCreated() throws {
        try fill(store, rows: 5)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        XCTAssertThrowsError(try CopyoStore.startOver(at: store) { XCTFail("不该走到这一步") }) {
            guard case CopyoStore.StartOverError.nothingChanged = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try rows(store), 5)
        XCTAssertEqual(try folders(in: root), ["Copyo"])
    }

    /// 换上去之后打不开：换回旧库，空的新库不留下来冒充备份
    func testOldStoreComesBackWhenReopenFails() throws {
        try fill(store, rows: 5)
        XCTAssertThrowsError(try CopyoStore.startOver(at: store) { throw Refused() }) {
            guard case CopyoStore.StartOverError.restored(let cause) = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue(cause is Refused)
        }
        XCTAssertEqual(try rows(store), 5)
        XCTAssertEqual(try folders(in: root), ["Copyo"])
    }

    /// 换上去的那一会儿有别的进程存了一条：旧库照样回来，那一条也不能删
    func testNewStoreWithClipsIsKept() throws {
        try fill(store, rows: 5)
        XCTAssertThrowsError(try CopyoStore.startOver(at: store) {
            try fill(store, rows: 1)
            throw Refused()
        })
        XCTAssertEqual(try rows(store), 5)
        let kept = try XCTUnwrap(folders(in: root).first { $0 != "Copyo" })
        XCTAssertEqual(try rows(root.appendingPathComponent("\(kept)/Copyo.store")), 1)
    }

    /// 换不回来：要说出旧库在哪，而且它真的在那儿
    func testReportsBackupWhenItCannotBeMovedBack() throws {
        try fill(store, rows: 5)
        var backup: URL?
        XCTAssertThrowsError(try CopyoStore.startOver(at: store) {
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
            throw Refused()
        }) {
            guard case CopyoStore.StartOverError.leftInBackup(let url, _) = $0 else { return XCTFail("\($0)") }
            backup = url
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertEqual(try rows(XCTUnwrap(backup).appendingPathComponent("Copyo.store")), 5)
    }

    // MARK: 空间不足

    func testStorageIsNotFullForOtherReasons() throws {
        XCTAssertFalse(CopyoStore.isStorageFull(at: store))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.deletingLastPathComponent().path), [], "试写的文件要删掉")
        // 写不进去但不是因为没空间
        XCTAssertFalse(CopyoStore.isStorageFull(at: root.appendingPathComponent("missing/Copyo.store")))
    }

    #if os(macOS)
    /// 真的把盘写满（12 MB 的磁盘映像）：好库打不开，但认得出是空间不足；这时硬要重新开始，
    /// 旧历史也必须还在原处，腾出空间后一条不少
    func testFullDiskNeverLosesHistory() throws {
        let image = root.appendingPathComponent("disk.dmg"), volume = root.appendingPathComponent("volume")
        guard hdiutil("create", "-size", "12m", "-fs", "APFS", "-volname", "copyo-test", image.path),
              hdiutil("attach", image.path, "-mountpoint", volume.path, "-nobrowse") else {
            throw XCTSkip("这台机器上挂不了磁盘映像")
        }
        defer { _ = hdiutil("detach", volume.path, "-force") }

        let store = try CopyoStore.storeURL(in: volume)
        try fill(store, rows: 50)
        // -wal / -shm 不在时，打开库要现写，写满的盘上就打不开了。先并回主文件再删，不然删掉的是数据
        // 上面那个容器放掉之后要过一会儿才真正关上，关上之前并不进去
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.path, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 10_000)
        XCTAssertEqual(sqlite3_exec(db, "pragma wal_checkpoint(truncate)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        for suffix in ["-wal", "-shm"] { try? fm.removeItem(atPath: store.path + suffix) }
        XCTAssertFalse(CopyoStore.isStorageFull(at: store))

        let filler = volume.appendingPathComponent("filler")
        XCTAssertTrue(fm.createFile(atPath: filler.path, contents: nil))
        let handle = try FileHandle(forWritingTo: filler)
        for size in [65_536, 4_096] {
            let block = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
            while (try? handle.write(contentsOf: block)) != nil {}
        }
        try? handle.close()

        XCTAssertTrue(CopyoStore.isStorageFull(at: store))
        XCTAssertThrowsError(try rows(store))
        XCTAssertThrowsError(try CopyoStore.startOver(at: store) { _ = try rows(store) }) {
            guard case CopyoStore.StartOverError.nothingChanged = $0 else { return XCTFail("\($0)") }
        }

        try fm.removeItem(at: filler)
        XCTAssertEqual(try rows(store), 50)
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
}

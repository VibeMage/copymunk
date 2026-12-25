import CopyoCore
import SQLite3
import SwiftData
import XCTest

/// 库里描述自己的那一行坏了：以前建容器时 Core Data 抛 Objective-C 异常，接不住，启动停在半路。
/// 没改之前跑这几条，整个测试进程会直接退出
final class StoreMetadataTests: XCTestCase {
    private var root: URL!
    private var store: URL!
    /// 一份好的库，全在一个文件里
    private var original = Data()

    override func setUpWithError() throws {
        continueAfterFailure = false        // 库没造好，后面测什么都不算数
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StoreMetadata-\(UUID().uuidString)")
        let made = try CopyoStore.storeURL(in: root.appendingPathComponent("made"))
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: made, cloudKit: false))
            context.insert(ClipItem(kind: .text, plainText: "old"))
            try context.save()
        }
        // 容器用完不一定马上放手，电脑忙的时候可能还占着库好几秒。所以不在原地把 `-wal` 搬进主文件再删，
        // 而是整份备份成一个新文件，没有别的连接碰过它
        let copy = root.appendingPathComponent("copy.store")
        try back(up: made, to: copy)
        original = try Data(contentsOf: copy)
        try useFreshStore()
    }

    /// 换一份没有人开过的新库。打开过的库不能接着改，理由同上
    private func useFreshStore() throws {
        store = try CopyoStore.storeURL(in: root.appendingPathComponent(UUID().uuidString))
        try original.write(to: store)
    }

    private func back(up source: URL, to target: URL) throws {
        let from = try open(source), to = try open(target)
        defer { sqlite3_close(from); sqlite3_close(to) }
        let backup = try XCTUnwrap(sqlite3_backup_init(to, "main", from, "main"))
        XCTAssertEqual(sqlite3_backup_step(backup, -1), SQLITE_DONE)
        XCTAssertEqual(sqlite3_backup_finish(backup), SQLITE_OK)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testBrokenMetadataIsReportedAndTheFileIsLeftAlone() throws {
        let good = try plist()
        var cases = ["Z_UUID = NULL", "Z_UUID = CAST(x'41C841' AS TEXT)", "Z_UUID = x'41C841'"]
        for (key, value) in [("NSPersistenceFrameworkVersion", "x"), ("NSPersistenceMaximumFrameworkVersion", "x"),
                             ("NSStoreModelVersionHashesVersion", [1]), ("NSStoreModelVersionHashes", 7)] as [(String, Any)] {
            cases.append("Z_PLIST = " + (try hex(good.merging([key: value]) { $1 })))
        }
        for change in cases {
            try useFreshStore()
            try sql("UPDATE Z_METADATA SET \(change)", "PRAGMA wal_checkpoint(TRUNCATE)")
            // 上次没正常退出时 -wal 还在，正常退出时没有，两种都要认得出
            for clean in [false, true] {
                if clean { for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: store.path + suffix) } }
                let before = try Data(contentsOf: store)
                XCTAssertThrowsError(try CopyoStore.makeContainer(url: store, cloudKit: false), change)
                XCTAssertEqual(try Data(contentsOf: store), before, change)
            }
        }
        // 接着走「备份并重新开始」：旧文件原样在备份里，新历史能用
        let broken = try Data(contentsOf: store)
        let backup = try CopyoStore.startOver(at: store) { _ = try count() }
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(store.lastPathComponent)), broken)
        XCTAssertEqual(try count(), 0)
    }

    /// 这些 Core Data 自己应付得了，历史都在，不能说成打不开
    func testOddButUsableMetadataStillOpens() throws {
        let good = try plist()
        let odd = ["SELECT 1", "UPDATE Z_METADATA SET Z_PLIST = NULL", "DELETE FROM Z_METADATA",
                   "INSERT INTO Z_METADATA VALUES (2, NULL, NULL)", "UPDATE Z_PRIMARYKEY SET Z_NAME = NULL", "DELETE FROM Z_MODELCACHE",
                   "UPDATE Z_METADATA SET Z_PLIST = " + (try hex(good.merging(["NSStoreType": 7, "somethingNew": ["a": 1]]) { $1 }))]
        for change in odd {
            try useFreshStore()
            try sql(change)
            XCTAssertEqual(try count(), 1, change)
        }
    }

#if os(macOS)
    /// 库开着时又建一次容器（App 开着时跑快捷指令），主连接的锁要还在：别的进程开了又关，不能把 `-wal` 收走。
    /// 要用另一个进程来看，同一个进程看不出自己的锁丢没丢
    ///
    /// macOS 27 自带的 SQLite 用的不是 POSIX 锁，用普通方式多读一次文件头，这一条在上面照样能过：它拦不住有人改回去
    func testOpeningAgainKeepsTheLocksOfTheOpenStore() throws {
        let container = try CopyoStore.makeContainer(url: store, cloudKit: false)
        let context = ModelContext(container)
        context.insert(ClipItem(kind: .text, plainText: "new"))
        try context.save()
        let wal = store.path + "-wal"
        let before = try Data(contentsOf: URL(fileURLWithPath: wal))
        XCTAssertFalse(before.isEmpty)
        // 对照：同样的文件，没有人开着，另一个进程关上时确实会收走
        let copy = root.appendingPathComponent("closed.store")
        try FileManager.default.copyItem(atPath: store.path, toPath: copy.path)
        try FileManager.default.copyItem(atPath: wal, toPath: copy.path + "-wal")
        XCTAssertEqual(try countInAnotherProcess(copy), "2")
        XCTAssertNotEqual(try? Data(contentsOf: URL(fileURLWithPath: copy.path + "-wal")), before)

        XCTAssertEqual(try count(), 2)
        XCTAssertEqual(try countInAnotherProcess(store), "2")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: wal)), before)
        context.insert(ClipItem(kind: .text, plainText: "newer"))
        try context.save()
        XCTAssertEqual(try countInAnotherProcess(store), "3")
        withExtendedLifetime(container) {}
    }

    private func countInAnotherProcess(_ url: URL) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-init", "/dev/null", url.path, "SELECT COUNT(*) FROM ZCLIPITEM"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
#endif

    // MARK: -

    private func count() throws -> Int {
        try autoreleasepool {
            let container = try CopyoStore.makeContainer(url: store, cloudKit: false)
            try CopyoStore.checkReadable(container)
            return try ModelContext(container).fetch(FetchDescriptor<ClipItem>()).count
        }
    }

    private func hex(_ values: [String: Any]) throws -> String {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        return "x'" + data.map { String(format: "%02x", $0) }.joined() + "'"
    }

    private func plist() throws -> [String: Any] {
        var statement: OpaquePointer?
        let database = try open(store)
        defer { sqlite3_finalize(statement); sqlite3_close(database) }
        XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT Z_PLIST FROM Z_METADATA", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        let data = Data(bytes: try XCTUnwrap(sqlite3_column_blob(statement, 0)), count: Int(sqlite3_column_bytes(statement, 0)))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func sql(_ queries: String...) throws {
        let database = try open(store)
        defer { sqlite3_close(database) }
        for query in queries { XCTAssertEqual(sqlite3_exec(database, query, nil, nil, nil), SQLITE_OK, query) }
    }

    private func open(_ url: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        sqlite3_busy_timeout(database, 30_000)      // 容器正好在关库的那一下，别人读不了，等它关完
        return try XCTUnwrap(database)
    }
}

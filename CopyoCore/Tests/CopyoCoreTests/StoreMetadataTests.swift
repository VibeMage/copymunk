import CopyoCore
import SQLite3
import SwiftData
import XCTest

/// 库里描述自己的那一行坏了：以前建容器时 Core Data 抛 Objective-C 异常，接不住，启动停在半路。
/// 没改之前跑这几条，整个测试进程会直接退出
final class StoreMetadataTests: XCTestCase {
    private var root: URL!
    private var store: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StoreMetadata-\(UUID().uuidString)")
        store = try CopyoStore.storeURL(in: root)
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            context.insert(ClipItem(kind: .text, plainText: "old"))
            try context.save()
        }
        // 都搬进主文件，像正常退出之后那样没有 -wal
        try sql("PRAGMA wal_checkpoint(TRUNCATE)")
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: store.path + suffix) }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testBrokenMetadataIsReportedAndTheFileIsLeftAlone() throws {
        let good = try plist()
        var cases = ["Z_UUID = NULL", "Z_UUID = CAST(x'41C841' AS TEXT)", "Z_UUID = x'41C841'"]
        for (key, value) in [("NSPersistenceFrameworkVersion", "x"), ("NSPersistenceMaximumFrameworkVersion", "x"),
                             ("NSStoreModelVersionHashesVersion", [1]), ("NSStoreModelVersionHashes", 7)] as [(String, Any)] {
            cases.append("Z_PLIST = " + (try hex(good.merging([key: value]) { $1 })))
        }
        let original = try Data(contentsOf: store)
        for change in cases {
            try original.write(to: store)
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
        let original = try Data(contentsOf: store)
        let odd = ["SELECT 1", "UPDATE Z_METADATA SET Z_PLIST = NULL", "DELETE FROM Z_METADATA",
                   "INSERT INTO Z_METADATA VALUES (2, NULL, NULL)", "UPDATE Z_PRIMARYKEY SET Z_NAME = NULL", "DELETE FROM Z_MODELCACHE",
                   "UPDATE Z_METADATA SET Z_PLIST = " + (try hex(good.merging(["NSStoreType": 7, "somethingNew": ["a": 1]]) { $1 }))]
        for change in odd {
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: store.path + suffix) }
            try original.write(to: store)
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
        let copy = root.appendingPathComponent("copy.store")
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
        let database = try open()
        defer { sqlite3_finalize(statement); sqlite3_close(database) }
        XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT Z_PLIST FROM Z_METADATA", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        let data = Data(bytes: try XCTUnwrap(sqlite3_column_blob(statement, 0)), count: Int(sqlite3_column_bytes(statement, 0)))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func sql(_ queries: String...) throws {
        let database = try open()
        defer { sqlite3_close(database) }
        for query in queries { XCTAssertEqual(sqlite3_exec(database, query, nil, nil, nil), SQLITE_OK, query) }
    }

    private func open() throws -> OpaquePointer {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        sqlite3_busy_timeout(database, 10_000)      // 上一个容器放手比它的变量晚一点
        return try XCTUnwrap(database)
    }
}

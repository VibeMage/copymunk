import Foundation
import SQLite3

extension CopyoStore {

    /// 建容器之前先看一眼库里描述自己的那一行（`Z_METADATA`）。
    ///
    /// Core Data 打开库时最先读它，读到坏的不报错，直接抛 Objective-C 异常。Swift 接不住，AppKit 会把它吞掉：
    /// 启动停在半路，没有菜单栏图标，也没有提示，之后一按快捷键就闪退。所以坏了要在这里改成报错，
    /// 和别的损坏走同一条路。
    ///
    /// 只拦实测会抛异常的几种，其余一律放行，由 Core Data 自己判断：没有这个文件、暂时读不了、
    /// 这一行是空的（它会重新生成）都不算坏。好好的历史绝不能被说成打不开
    static func checkMetadata(ofStoreAt url: URL) throws {
        // 不是数据库的、空文件都不用看，Core Data 自己应付得了，也免得 SQLite 去重建旁边的 `-shm`。
        //
        // 这里不能图省事用 `FileHandle`、`Data(contentsOf:)` 去读文件头：App 开着时跑快捷指令，会在同一个进程里再走到
        // 这里，按 POSIX 的规矩，普通句柄一关，这个进程在库文件上的锁就全丢了。别的进程（小组件、键盘）关库时
        // 会以为没人在用，把 `-wal` 收走。SQLite 自己的句柄会顾着同进程里别的连接
        // （https://www.sqlite.org/howtocorrupt.html 2.2 节）
        let hasPages = StoreScrub.withDatabase(at: url, flags: SQLITE_OPEN_READONLY, immutable: true) { database -> Bool? in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, "PRAGMA page_count", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(statement, 0) > 0
        }
        guard hasPages == true else { return }
        // 上次正常关上的库没有 `-wal`，这时只读打不开（SQLite 要先建一个），但主文件里就是全部，可以直接读
        let hasWAL = FileManager.default.fileExists(atPath: url.path + "-wal")
        let isBroken = StoreScrub.withDatabase(at: url, flags: SQLITE_OPEN_READONLY, immutable: !hasWAL) { database -> Bool? in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            // 只看第一行：Core Data 也只用它，坏库里多出来的行不碍事
            guard sqlite3_prepare_v2(database, "SELECT Z_UUID, Z_PLIST FROM Z_METADATA LIMIT 1", -1, &statement, nil) == SQLITE_OK else { return nil }
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return isBrokenRow(statement)
            case SQLITE_CORRUPT: return true
            default: return nil
            }
        }
        if isBroken == true { throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url]) }
    }

    private static func isBrokenRow(_ row: OpaquePointer?) -> Bool {
        // 标识是空的，或者两列里有不成文字的文字
        if sqlite3_column_type(row, 0) == SQLITE_NULL { return true }
        // 标识存成二进制的，Core Data 也照样当文字读
        for column in Int32(0)...1 where sqlite3_column_type(row, column) == SQLITE_TEXT || column == 0 && sqlite3_column_type(row, 0) == SQLITE_BLOB {
            guard let text = sqlite3_column_text(row, column) else { continue }
            let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(row, column)))
            if String(bytes: bytes, encoding: .utf8) == nil { return true }
        }
        // 解不出来的 Core Data 会正常报错；解得出来、但里面的值换了类型的，它不检查，拿去就用
        guard let bytes = sqlite3_column_blob(row, 1),
              let plist = try? PropertyListSerialization.propertyList(
                  from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1))), format: nil) as? NSDictionary
        else { return false }
        guard let values = plist as? [String: Any] else { return true }
        func isWrong(_ key: String, _ isUsable: (Any) -> Bool) -> Bool { values[key].map { !isUsable($0) } ?? false }
        return isWrong("NSPersistenceFrameworkVersion") { $0 is NSNumber }
            || isWrong("NSPersistenceMaximumFrameworkVersion") { $0 is NSNumber }
            || isWrong("NSStoreModelVersionHashesVersion") { $0 is NSNumber || $0 is String }
            || isWrong("NSStoreModelVersionHashes") { $0 is NSDictionary || $0 is NSArray }
    }
}

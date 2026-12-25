import Foundation
import SQLite3

/// 「删除所有数据」的收尾：下次启动、建容器之前，把装过旧内容的库文件整个删掉重建（理由见 `destroyStore`）。
///
/// 要删的是**哪一份**记的是文件的身份，不是一个「要不要删」的开关。开关要在删完之后改回去，
/// 而磁盘写满时设置改不回去，再下一次启动就会把这期间的新历史又删一遍。认身份的话，
/// 删过之后原处是一份新文件，对不上，留着的旧记录什么也做不了。
///
/// 没删成、重启没派出去、或者要等 iCloud 时，App 会接着往同一份文件里存新内容。所以启动时库是空的
/// 才整个删掉：点删除时全都删了，现在有的就是之后存的，一条都不删，只把残留清掉（`cleanInPlace`）。
public enum StoreScrub {
    public enum Outcome: Equatable {
        /// 没有要删的
        case notNeeded
        case done
        /// 点删除之后又存进来过内容：内容都留着，只清掉了残留
        case cleaned
        /// 删不掉，旧库原样还在，里面是空的。记录留着，下次启动接着删
        case failed
        /// 点删除之后又存进来过内容，残留没清成（多半是空间不够）。内容都在，记录留着，下次启动接着清
        case notCleaned
        /// 要删的那份已经不在了：早就删过，只是记录没能清掉
        case alreadyDone
    }

    /// 库文件的身份：文件编号加创建时间。里面的内容怎么变都不变，删掉重建就变了
    public static func identity(ofStoreAt url: URL) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return "\(info.st_ino)-\(info.st_birthtimespec.tv_sec)"
    }

    /// - Parameters:
    ///   - target: 「删除所有数据」时记下的身份
    ///   - legacy: 1.3.1 及以前记的是一个开关，说不清是没删还是删过了没改回去
    ///   - mayDeleteFile: 能不能整个删。false 时空的也只清残留，理由见 `ScrubRequest.run`
    public static func run(at url: URL, target: String?, legacy: Bool, mayDeleteFile: Bool = true) -> Outcome {
        guard target != nil || legacy else { return .notNeeded }
        if let target, identity(ofStoreAt: url) != target { return .alreadyDone }
        guard mayDeleteFile, isEmpty(storeAt: url) else { return cleanInPlace(storeAt: url) ? .cleaned : .notCleaned }
        return CopyoStore.destroyStore(at: url) ? .done : .failed
    }

    /// 库里确实一条内容、一个 Pinboard 都没有。读不出来算「有」
    static func isEmpty(storeAt url: URL) -> Bool {
        withDatabase(at: url, flags: SQLITE_OPEN_READONLY) { database in
            text("SELECT (SELECT COUNT(*) FROM ZCLIPITEM) + (SELECT COUNT(*) FROM ZPINBOARD)", in: database)
        } == "0"
    }

    /// 一条都不删，把已经删掉的内容留在文件里的残留清掉：整个库重写一遍，再把 `-wal` 截断。
    /// 只能在建容器之前做。没做成时库还是原来的样子。
    ///
    /// 不碰 iCloud 的记账表（`ANSCK…`）和 `_ckAssets`：还没传到 iCloud 的删除就记在里面，动了可能再也传不出去。
    /// 记账表里每条记录都有一份编码过的副本，所以删除还没传完的那些，正文可能还留在里面
    private static func cleanInPlace(storeAt url: URL) -> Bool {
        withDatabase(at: url, flags: SQLITE_OPEN_READWRITE) { database in
            guard sqlite3_exec(database, "VACUUM", nil, nil, nil) == SQLITE_OK else { return false }
            // 第一列是 0 才是全部搬进主文件、`-wal` 也截断了
            return text("PRAGMA wal_checkpoint(TRUNCATE)", in: database) == "0"
        } ?? false
    }

    /// - Parameter immutable: 当成不会变的文件来读，不碰 `-wal` 和 `-shm`，也不加锁。有 `-wal` 时读到的内容可能是旧的
    static func withDatabase<Result>(at url: URL, flags: Int32, immutable: Bool = false, _ body: (OpaquePointer) -> Result?) -> Result? {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let name = immutable ? url.absoluteString + "?immutable=1" : url.path
        guard sqlite3_open_v2(name, &database, immutable ? flags | SQLITE_OPEN_URI : flags, nil) == SQLITE_OK, let database else { return nil }
        sqlite3_busy_timeout(database, 2000)
        return body(database)
    }

    /// 第一行第一列
    private static func text(_ query: String, in database: OpaquePointer) -> String? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }
}

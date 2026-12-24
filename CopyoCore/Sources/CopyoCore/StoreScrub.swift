import Foundation
import SQLite3

/// 「删除所有数据」的收尾：下次启动、建容器之前，把装过旧内容的库文件整个删掉重建（理由见 `destroyStore`）。
///
/// 要删的是**哪一份**记的是文件的身份，不是一个「要不要删」的开关。开关要在删完之后改回去，
/// 而磁盘写满时设置改不回去，再下一次启动就会把这期间的新历史又删一遍。认身份的话，
/// 删过之后原处是一份新文件，对不上，留着的旧记录什么也做不了。
///
/// 没删成、或者重启没派出去时，App 会接着往同一份文件里存新内容。所以还要记下当时库里的样子：
/// 一样才整个删掉；变过就一条都不删，只把残留清掉（`cleanInPlace`）。
public enum StoreScrub {
    public enum Outcome: Equatable {
        /// 没有要删的
        case notNeeded
        case done
        /// 点删除之后又存进来过内容：内容都留着，只清掉了残留
        case cleaned
        /// 删不掉，旧库原样还在，点删除之后也没存进来过东西。记录留着，下次启动接着删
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

    /// 点「删除所有数据」时记下的：哪一份库，和它当时的样子
    public static func mark(forStoreAt url: URL) -> String? {
        identity(ofStoreAt: url).map { "\($0)|\(contents(ofStoreAt: url) ?? "")" }
    }

    /// 不知道点删除时是什么样子，一律当作变过，用这个：只清残留，不删内容
    static func markOfChangedStore(at url: URL) -> String? { identity(ofStoreAt: url).map { "\($0)|" } }

    static func isSameStore(_ mark: String, _ other: String?) -> Bool {
        mark.prefix { $0 != "|" } == other?.prefix { $0 != "|" }
    }

    /// - Parameters:
    ///   - target: 「删除所有数据」时 `mark(forStoreAt:)` 给的
    ///   - legacy: 1.3.1 及以前记的是一个开关，说不清是没删还是删过了没改回去。
    ///     库里一条都没有时删了也不丢东西，否则只清残留
    public static func run(at url: URL, target: String?, legacy: Bool) -> Outcome {
        guard target != nil || legacy else { return .notNeeded }
        if let target {
            let parts = target.split(separator: "|", omittingEmptySubsequences: false)
            guard let identity = identity(ofStoreAt: url), identity == parts[0] else { return .alreadyDone }
            // 读不出来的算变过
            guard parts.count == 2, let now = contents(ofStoreAt: url), now == parts[1] else {
                return cleanInPlace(storeAt: url) ? .cleaned : .notCleaned
            }
        } else {
            guard isEmpty(storeAt: url) else { return cleanInPlace(storeAt: url) ? .cleaned : .notCleaned }
        }
        return CopyoStore.destroyStore(at: url) ? .done : .failed
    }

    /// 库里的样子：条目和 Pinboard 各有几条、最大的行号、一共改过几次。
    /// 新存一条行号会变大（删掉的行号不会再用），改动已有的一条次数会变多，所以三个都一样就是什么都没存进来过。
    ///
    /// 不比时间：时钟会往回调，从别的设备同步来的内容也带着它原来的时间
    static func contents(ofStoreAt url: URL) -> String? {
        withDatabase(at: url, flags: SQLITE_OPEN_READONLY) { database in
            let tables = ["ZCLIPITEM", "ZPINBOARD"].map {
                "(SELECT COUNT(*) || ',' || IFNULL(MAX(Z_PK), 0) || ',' || IFNULL(SUM(Z_OPT), 0) FROM \($0))"
            }
            return text("SELECT " + tables.joined(separator: " || ';' || "), in: database)
        }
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

    private static func withDatabase<Result>(at url: URL, flags: Int32, _ body: (OpaquePointer) -> Result?) -> Result? {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK, let database else { return nil }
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

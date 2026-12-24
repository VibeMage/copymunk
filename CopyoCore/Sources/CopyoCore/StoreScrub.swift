import Foundation
import SQLite3

/// 「删除所有数据」的收尾：下次启动、建容器之前，把装过旧内容的库文件整个删掉重建（理由见 `destroyStore`）。
///
/// 要删的是**哪一份**记的是文件的身份，不是一个「要不要删」的开关。开关要在删完之后改回去，
/// 而磁盘写满时设置改不回去，再下一次启动就会把这期间的新历史又删一遍。认身份的话，
/// 删过之后原处是一份新文件，对不上，留着的旧记录什么也做不了。
public enum StoreScrub {
    public enum Outcome: Equatable {
        /// 没有要删的
        case notNeeded
        case done
        /// 删不掉，旧库原样还在。记录留着，下次启动接着删
        case failed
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
    ///   - legacy: 1.3.1 及以前记的是一个开关，说不清是没删还是删过了没改回去。
    ///     库里一条都没有时删了也不丢东西，否则不删
    public static func run(at url: URL, target: String?, legacy: Bool) -> Outcome {
        guard target != nil || legacy else { return .notNeeded }
        if let target {
            guard identity(ofStoreAt: url) == target else { return .alreadyDone }
        } else {
            guard isEmpty(storeAt: url) else { return .alreadyDone }
        }
        return CopyoStore.destroyStore(at: url) ? .done : .failed
    }

    /// 库里确实一条内容、一个 Pinboard 都没有。读不出来算「有」
    static func isEmpty(storeAt url: URL) -> Bool {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = "SELECT (SELECT COUNT(*) FROM ZCLIPITEM) + (SELECT COUNT(*) FROM ZPINBOARD)"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return false }
        return sqlite3_column_int64(statement, 0) == 0
    }
}

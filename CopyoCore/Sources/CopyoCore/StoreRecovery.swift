import Foundation
import SwiftData

/// 库打不开时要用的两件事：确认真的读得出来，以及把坏库整组移开。
public extension CopyoStore {

    /// 容器建起来了不等于读得出来：文件头完好、里面的页坏了时 `ModelContainer` 照样建成，
    /// 之后每次查询都失败，而 `@Query` 把失败显示成「一条都没有」。所以建完要真的读一次。
    ///
    /// 按时间取最新一条：`createdAt` 没有索引，这一下会把条目表从头扫到尾，哪一页坏了都碰得到；
    /// 历史页一打开本来就要做同样的查询，不额外多花什么。
    static func checkReadable(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        var newest = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        newest.fetchLimit = 1
        _ = try context.fetch(newest)
        _ = try context.fetchCount(FetchDescriptor<Pinboard>())
    }

    /// 把打不开的库移到旁边留作备份，返回备份目录。**只移动，不删除。**
    ///
    /// 移的是库所在的整个目录，不逐个挑文件：主文件、`-wal`、`-shm` 和图片的外部存储目录
    /// 靠文件名互相认，必须一起走、名字不变，备份才有救回来的可能；而整个目录改名是一次系统调用，
    /// 要么全移走、要么原样不动，不会停在一半。
    ///
    /// 只能用在目录归数据库独占的地方，也就是 App Group 里的 `Copyo/`。
    static func setAsideStore(at url: URL, date: Date = Date(), fileManager: FileManager = .default) throws -> URL {
        let directory = url.deletingLastPathComponent()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let name = "\(directory.lastPathComponent) Backup \(formatter.string(from: date))"
        let parent = directory.deletingLastPathComponent()
        var backup = parent.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while fileManager.fileExists(atPath: backup.path) {
            backup = parent.appendingPathComponent("\(name) \(suffix)", isDirectory: true)
            suffix += 1
        }
        try fileManager.moveItem(at: directory, to: backup)
        return backup
    }
}

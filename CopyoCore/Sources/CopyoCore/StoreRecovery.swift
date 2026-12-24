import Foundation
import SwiftData

/// 库打不开时要用的几件事：确认真的读得出来、分辨是不是空间不足、换一份新库并把旧的留作备份。
public extension CopyoStore {

    /// 容器建起来了不等于读得出来：文件头完好、里面的页坏了时 `ModelContainer` 照样建成，
    /// 之后每次查询都失败，而 `@Query` 把失败显示成「一条都没有」。所以建完要真的读一次。
    ///
    /// 按时间取最新一条：`createdAt` 没有索引，条目表的数据页会从头扫到尾，这些页坏了都查得出来。
    /// **查不出的**：长文本放不进数据页的部分在溢出页里，这里只取一条，别的条目的溢出页坏了照样通过，
    /// 要等历史页取全部条目时才报错，那时用 `checkEveryClipReadable` 复核。图片在库外的文件里，也不检查。
    static func checkReadable(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        var newest = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        newest.fetchLimit = 1
        _ = try context.fetch(newest)
        _ = try context.count(FetchDescriptor<Pinboard>())
    }

    /// 把每一条和每个 Pinboard 都真的取出来一次，溢出页坏了也查得出来。条目多时要花一会儿，
    /// 所以不放在每次启动里，只在历史页取不出来、或者从「打不开」恢复时用，而且在后台做
    static func checkEveryClipReadable(_ container: ModelContainer) async throws {
        try await Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            _ = try context.fetch(FetchDescriptor<Pinboard>())
            _ = try context.fetch(FetchDescriptor<ClipItem>())
        }.value
    }

    /// 库所在的盘是不是写不下东西了。空间不足时好好的库也打不开，那时该做的是腾空间，不是换新库。
    ///
    /// 不猜错误码：SwiftData 报上来的都是同一个笼统的错。直接在库的旁边试写 1 MB，
    /// 只有系统明确说「没有空间 / 超出配额」才算；没权限、设备锁着之类的都不算。
    /// 1 MB 比打开一份库要写的零碎多一截，盘上只剩一点点时也能认出来。
    static func isStorageFull(at url: URL) -> Bool { isStorageFull(at: url, needing: 1_048_576) }

    private static func isStorageFull(at url: URL, needing bytes: Int) -> Bool {
        let probe = url.deletingLastPathComponent().appendingPathComponent(".space-\(UUID().uuidString)")
        func outOfSpace() -> Bool { errno == ENOSPC || errno == EDQUOT }
        let file = open(probe.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard file >= 0 else { return outOfSpace() }
        defer {
            close(file)
            unlink(probe.path)
        }
        let block = [UInt8](repeating: 0x41, count: 65_536)
        for _ in 0..<max(1, (bytes + block.count - 1) / block.count) {
            let written = write(file, block, block.count)
            if written < 0 { return outOfSpace() }
            // 只写进去一部分：下一次就该报错了，没报就当还有空间
            if written < block.count { return write(file, block, block.count) < 0 && outOfSpace() }
        }
        // 有的文件系统到真正落盘才报空间不足
        return fsync(file) != 0 && outOfSpace()
    }

    /// 往库里写大块数据（图片、富文本）**之前**必须先过这一关，写不下就在这里报错。
    ///
    /// 这类数据存成库外面单独的文件。文件写不出来时 Core Data 不报错，直接抛 Objective-C 异常
    /// （`Can't create externalDataReference interim file : 28`），Swift 接不住，App 当场退出。
    /// 新插一条和改已有的一条都会这样，所以只能在写之前避开。小块数据存在库里面，写不下时会正常报错，不用管。
    static func ensureRoom(for blobs: [Data?], in context: ModelContext) throws {
        let needed = blobs.reduce(0) { sum, blob in
            guard let blob, blob.count >= largeBlobSize else { return sum }
            return sum + blob.count
        }
        if needed > 0 { try requireSpace(for: needed, in: context) }
    }

    /// 盘上连一点零碎都写不下时在这里报错。要排在动 `ModelContext` **之前**：那时不光存不进去，
    /// 连取数都会失败（SQLite 4618），改过的东西撤不干净，下一次存成时会被一起写进去。
    static func ensureNotFull(for context: ModelContext) throws {
        try requireSpace(for: 0, in: context)
    }

    private static func requireSpace(for needed: Int, in context: ModelContext) throws {
        guard let store = context.container.configurations.first(where: { !$0.isStoredInMemoryOnly }) else { return }
        let probe = needed + 1_048_576
        var volume = statfs()
        if statfs(store.url.deletingLastPathComponent().path, &volume) == 0 {
            let free = UInt64(volume.f_bavail) * UInt64(volume.f_bsize)
            // 空间明显够就不试写，免得每次保存都多写一遍
            if free > UInt64(needed) * 2 + 64 * 1_048_576 { return }
            #if os(macOS)
            // Mac 上明显不够也不试写：存不下的会隔一阵再试，每次都把剩下的空间写满再删掉太费硬盘。
            // iOS 不这么做：没有自动重试，而且这里的空闲不含系统需要时能清出来的缓存，
            // 光看它可能把存得下的说成存不下，所以一律以试写为准
            if free < UInt64(probe) { throw CocoaError(.fileWriteOutOfSpace) }
            #endif
        }
        if isStorageFull(at: store.url, needing: probe) { throw CocoaError(.fileWriteOutOfSpace) }
    }

    /// Core Data 多大才往库外面放没有公开，实测 100 KB 上下。取小一些，宁可多查一次
    private static let largeBlobSize = 65_536

    enum StartOverError: Error {
        /// 新库没建成，或没能换上去。旧库一直在原处，什么都没变
        case nothingChanged(Error)
        /// 换上去之后打不开，已经换回来：旧库在原处
        case restored(Error)
        /// 换上去之后打不开，也没能换回来：旧库在这个备份目录里。**必须告诉用户**
        case leftInBackup(URL, Error)
    }

    /// 用一份空的新库换下打不开的旧库，旧的整组留作备份，返回备份目录。旧库只移动，不删除。
    ///
    /// 先在旁边把新库建好、确认能用，再把两个目录**对调**。对调是一次系统调用，要么换成、要么原样不动，
    /// 原处任何时候都有一份库。先移走再新建不行：空间不足时好好的库也打不开，移走之后新库又建不出来，
    /// 等用户腾出空间再打开，看到的就是一份空历史。
    ///
    /// 换的是库所在的整个目录，不逐个挑文件：主文件、`-wal`、`-shm` 和图片的外部存储目录
    /// 靠文件名互相认，必须一起走、名字不变，备份才有救回来的可能。
    /// 只能用在目录归数据库独占的地方，也就是各平台的 `Copyo/`。
    ///
    /// - Parameter reopen: 按应用自己的方式打开原处的新库（比如挂上 iCloud），打不开就抛错，那时会换回旧库。
    /// - Throws: 只抛 `StartOverError`
    @discardableResult
    static func startOver(at url: URL, date: Date = Date(), fileManager: FileManager = .default,
                          reopen: () throws -> Void) throws -> URL {
        let directory = url.deletingLastPathComponent()
        // 新库一开始就建在备份那个名字下面：对调之后这个目录里装的正好是旧库，不用再改一次名
        let backup = unusedBackupDirectory(for: directory, date: date, fileManager: fileManager)
        do {
            try fileManager.createDirectory(at: backup, withIntermediateDirectories: false)
            _ = try contentCount(at: backup.appendingPathComponent(url.lastPathComponent))
            try swapDirectories(directory, backup)
        } catch {
            // 还没换上去，里面只有刚建的空库
            try? fileManager.removeItem(at: backup)
            throw StartOverError.nothingChanged(error)
        }

        do {
            try reopen()
            return backup
        } catch {
            do {
                try swapDirectories(directory, backup)
            } catch let swapError {
                throw StartOverError.leftInBackup(backup, swapError)
            }
            // 换上去的那一会儿别的进程可能已经往新库里存了东西（分享扩展），确认是空的才删，数不出来就留着
            if (try? contentCount(at: backup.appendingPathComponent(url.lastPathComponent))) == 0 {
                try? fileManager.removeItem(at: backup)
            }
            throw StartOverError.restored(error)
        }
    }

    private static func unusedBackupDirectory(for directory: URL, date: Date, fileManager: FileManager) -> URL {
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
        return backup
    }

    /// 打开（没有就新建）一份库，数里面有多少条目和 Pinboard。容器用完就放掉，不占着文件
    private static func contentCount(at url: URL) throws -> Int {
        try autoreleasepool {
            let container = try makeContainer(url: url, cloudKit: false)
            try checkReadable(container)
            let context = ModelContext(container)
            return try context.count(FetchDescriptor<ClipItem>())
                + context.count(FetchDescriptor<Pinboard>())
        }
    }

    /// 两个目录原子对调。文件系统不支持时直接失败，不退而求其次分两步改名
    private static func swapDirectories(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

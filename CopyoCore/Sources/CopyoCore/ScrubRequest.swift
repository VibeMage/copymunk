import Foundation
import SwiftData

/// 「删除所有数据」到真正清库之间要跨一次重启，中间记的几样东西都在这里：
/// 要清哪份库（见 `StoreScrub`）、哪些备份没删掉，和重启之后该说哪句话。
public struct ScrubRequest {
    /// 重启之后要给用户的交代。每次「删除所有数据」最多说一次
    public enum Notice: Equatable {
        /// 整个库都删掉重建了
        case everythingDeleted
        /// 行都删了，库文件没删成，下次启动接着清
        case everythingDeletedFileRemains
        /// 残留清掉了，删除之后存的都还在
        case newerClipsKept
        /// 删除之后存过东西，残留没清成，下次启动接着清
        case leftoversRemain
    }

    /// 下次启动建容器之前要清的是哪一份库，存的是它的身份
    static let pendingKey = "pendingStoreScrubID"
    /// 1.3.1 及以前存的是「要不要删」
    static let legacyPendingKey = "pendingStoreScrub"
    /// 点删除时没能删掉的备份的名字
    static let backupsLeftKey = "erasedBackupsLeft"
    /// 重启之后还欠一句交代（应用会自己重启，不说的话像崩了）
    static let owesNoticeKey = "justErasedAll"
    /// 删掉的内容 iCloud 上可能还有，设置页要提醒
    public static let icloudCopyMayRemainKey = "icloudCopyMayRemain"
    /// 删除时 iCloud 正挂着，还在等它传过去，用户还没点「完成擦除」
    public static let cloudWipePendingKey = "cloudWipePending"
    /// 本机最近一次删除之后开始的导出成功过，也就是没有删除还没传到 iCloud。没有记录当成没传到。
    /// 清空、删一条、按上限自动清理、删 Pinboard、「删除所有数据」都算：清库时排着队没传的删除会一起丢掉，
    /// 不管是哪一种删的。所以不能看「现在是不是空的」，刚清空过的库也是空的
    public static let deletionsSentKey = "localDeletionsSent"
    /// 本机最近一次删除的时间。比它早开始的导出不算
    static let lastDeletionKey = "lastLocalDeletion"
    /// 有删除还没传到时退出过 iCloud 账号。退出会清掉排着队的，之后的导出成功说明不了那些删除传到了
    static let lostAccountKey = "localDeletionsLostAccount"
    /// 点「删除所有数据」之前，这次启动从 iCloud 下载成功过。没下载过的话，云端可能还有这台没见过、也就没删到的
    static let cloudWipeDownloadedKey = "cloudWipeAfterDownload"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// 刚删完，马上要重启去清
    public func erased(storeAt url: URL?) {
        noteBackupsLeft(besideStoreAt: url)
        requestScrub(ofStoreAt: url)
    }

    /// 刚删完，但库文件现在不能删：删除还没传到 iCloud，或者 iCloud 上那份够不着。
    /// 以前没清成的请求也要撤掉，不然下次启动看到库是空的就整个删了，还没传出去的删除也跟着没了
    /// - Parameters:
    ///   - sendingToICloud: iCloud 正挂着，这次删除会传过去。传没传到这时还不知道，提醒等用户点「完成擦除」再说
    ///   - downloaded: 删除之前，这次启动从 iCloud 下载成功过
    public func erasedKeepingStore(at url: URL?, sendingToICloud: Bool, downloaded: Bool = false) {
        noteBackupsLeft(besideStoreAt: url)
        defaults.removeObject(forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.legacyPendingKey)
        guard sendingToICloud else {
            defaults.set(true, forKey: Self.icloudCopyMayRemainKey)
            defaults.set(false, forKey: Self.cloudWipeDownloadedKey)
            return
        }
        // 上一次还在等、又删了一次的：两次之间没有清库，哪一次之前下载过都算
        let downloadedBefore = defaults.bool(forKey: Self.cloudWipePendingKey) && defaults.bool(forKey: Self.cloudWipeDownloadedKey)
        defaults.set(true, forKey: Self.cloudWipePendingKey)
        defaults.set(downloaded || downloadedBefore, forKey: Self.cloudWipeDownloadedKey)
        // 重新登录之后又下载过的，云端留着的都回来了，这次一起删了
        if downloaded { defaults.removeObject(forKey: Self.lostAccountKey) }
    }

    // MARK: 本机的删除传到 iCloud 没有

    /// 存盘，这次删了东西的就记下来。存盘前后各记一次：之前那次防的是存完就退出，之后那次排除掉存盘途中开始的导出
    public func save(_ context: ModelContext, now: () -> Date = Date.init) throws {
        let deletes = !context.deletedModelsArray.isEmpty
        if deletes { deletedLocally(at: now()) }
        try context.save()
        if deletes { deletedLocally(at: now()) }
    }

    /// 本机从库里删了东西
    func deletedLocally(at date: Date) {
        defaults.set(false, forKey: Self.deletionsSentKey)
        defaults.set(date, forKey: Self.lastDeletionKey)
    }

    public var hasUnsentDeletions: Bool { !defaults.bool(forKey: Self.deletionsSentKey) }

    /// 一次导出成功了。没登录 iCloud 时系统报不报成功，Apple 没有写明，所以调用之前要先确认账号可用
    public func exported(startedAt start: Date) {
        guard !defaults.bool(forKey: Self.lostAccountKey) else { return }
        // 旧版没有记时间，那时的进程早就不在了，现在的都算之后
        if let date = defaults.object(forKey: Self.lastDeletionKey) as? Date, start <= date { return }
        defaults.set(true, forKey: Self.deletionsSentKey)
    }

    /// iCloud 账号退出了
    public func signedOut() {
        if hasUnsentDeletions { defaults.set(true, forKey: Self.lostAccountKey) }
    }

    /// 用户点了「完成擦除」，马上要重启去清
    /// - Parameter iCloud: 这次启动 iCloud 传得怎么样，没挂上是 nil。清库之后没传完的删除再也传不出去，
    ///   所以本机的删除都传到了、现在也没有报错，才不提醒。以前就在提醒的，还要删除之前下载过才清掉
    public func finishErasing(storeAt url: URL?, iCloud: CloudSyncFaults?) {
        if hasUnsentDeletions || iCloud?.isEmpty == false {
            defaults.set(true, forKey: Self.icloudCopyMayRemainKey)
        } else if defaults.bool(forKey: Self.cloudWipeDownloadedKey) {
            defaults.set(false, forKey: Self.icloudCopyMayRemainKey)
        }
        defaults.removeObject(forKey: Self.cloudWipePendingKey)
        defaults.removeObject(forKey: Self.cloudWipeDownloadedKey)
        requestScrub(ofStoreAt: url)
    }

    private func requestScrub(ofStoreAt url: URL?) {
        defaults.set(url.flatMap(StoreScrub.identity(ofStoreAt:)), forKey: Self.pendingKey)
        defaults.set(true, forKey: Self.owesNoticeKey)
    }

    /// 读不出有哪些备份时不能记成「一份没剩」，那样以后再也不会提：什么都不记，当作说不清
    private func noteBackupsLeft(besideStoreAt url: URL?) {
        let backups = url.flatMap { try? CopyoStore.backups(ofStoreAt: $0) }
        defaults.set(backups?.map(\.lastPathComponent), forKey: Self.backupsLeftKey)
    }

    /// 点删除时记过哪些备份没删掉。旧版没有记，当时也可能没读出来，这时分不清哪些是后来做的，不能请用户都删掉
    public var knowsBackupsLeft: Bool { defaults.object(forKey: Self.backupsLeftKey) != nil }

    /// 现有的备份里，哪些是点删除时没删掉的。之后用户自己「备份并重新开始」留下的不算：里面是之后存的内容。
    /// 没有记的说不清，全都算。
    ///
    /// 不比文件时间：备份是整个目录换过去的，创建和修改时间都是旧库的；删到一半没删成的，修改时间又成了删除那一刻
    public func backupsLeft(among backups: [URL]) -> [URL] {
        guard let names = defaults.stringArray(forKey: Self.backupsLeftKey) else { return backups }
        return backups.filter { names.contains($0.lastPathComponent) }
    }

    /// 没重启成，当场已经说过了。要清哪份库的记录留着，用户自己退出再打开也照样清
    public func toldAlready() { defaults.removeObject(forKey: Self.owesNoticeKey) }

    /// 启动时、建容器之前调用。
    ///
    /// 磁盘写满时清掉的记录写不进文件，下次启动又会看到它，所以「删过没有」不靠它，只看库换了没有、是不是空的。
    ///
    /// 用过 iCloud 的库，只有应用刚为这件事重启的那一次才能整个删。没清成的请求会留到以后，那时库是空的，
    /// 也可能是用户后来自己清空的，这些删除还没传到 iCloud，跟着库一起删了，内容会从 iCloud 回来
    /// - Parameters:
    ///   - justRestarted: 是应用为了清库自己重启的。靠启动参数认，不能存标记：磁盘写满时标记清不掉
    ///   - usedICloud: 这份库用过 iCloud，启动时现判
    public func run(storeAt url: URL, justRestarted: Bool, usedICloud: Bool) -> StoreScrub.Outcome {
        let outcome = StoreScrub.run(at: url, target: defaults.string(forKey: Self.pendingKey),
                                     legacy: defaults.bool(forKey: Self.legacyPendingKey),
                                     mayDeleteFile: justRestarted || !usedICloud)
        switch outcome {
        case .notNeeded, .failed, .notCleaned: break
        case .done, .cleaned, .alreadyDone:
            defaults.removeObject(forKey: Self.pendingKey)
            defaults.removeObject(forKey: Self.legacyPendingKey)
        }
        return outcome
    }

    /// 该说哪句话。取一次就清掉：没清成的下次启动接着清，但不再说一遍。
    /// - Parameter historyOpened: 历史打不开时残留也清不成，多半不是空间的问题，内容还在不在也说不准，
    ///   所以先欠着，等打得开了再说
    public func takeNotice(after outcome: StoreScrub.Outcome, historyOpened: Bool) -> Notice? {
        guard defaults.bool(forKey: Self.owesNoticeKey) else { return nil }
        if outcome == .notCleaned, !historyOpened { return nil }
        defaults.removeObject(forKey: Self.owesNoticeKey)
        switch outcome {
        case .done: return .everythingDeleted
        case .failed: return .everythingDeletedFileRemains
        case .cleaned: return .newerClipsKept
        case .notCleaned: return .leftoversRemain
        case .notNeeded, .alreadyDone: return nil
        }
    }
}

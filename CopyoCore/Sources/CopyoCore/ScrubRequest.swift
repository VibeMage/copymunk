import Foundation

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
    /// 等着传的那次删除，之后导出成功过。跟着上面那个一起存，重开也还在
    public static let cloudWipeSentKey = "cloudWipeSent"
    /// 那次删除的时间。比它早开始的导出不算
    static let cloudWipeDateKey = "cloudWipeDate"
    /// 那次删除时库里本来就是空的，没有东西要传，也就不一定会有导出
    static let cloudWipeWasEmptyKey = "cloudWipeWasEmpty"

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
    ///   - wasEmpty: 库里本来就什么都没有
    ///   - inSync: 看得出这台和 iCloud 是通的（`CloudSyncFaults.isReachingICloud`，账号也没问题）
    public func erasedKeepingStore(at url: URL?, sendingToICloud: Bool, wasEmpty: Bool = false, inSync: Bool = false, date: Date = Date()) {
        noteBackupsLeft(besideStoreAt: url)
        defaults.removeObject(forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.legacyPendingKey)
        guard sendingToICloud else {
            defaults.set(true, forKey: Self.icloudCopyMayRemainKey)
            defaults.set(false, forKey: Self.cloudWipeSentKey)
            return
        }
        // 上一次删除还在等，这次又没有新的要传：接着等上一次的
        if wasEmpty, defaults.bool(forKey: Self.cloudWipePendingKey) { return }
        defaults.set(true, forKey: Self.cloudWipePendingKey)
        defaults.set(wasEmpty && inSync, forKey: Self.cloudWipeSentKey)
        defaults.set(wasEmpty, forKey: Self.cloudWipeWasEmptyKey)
        defaults.set(date, forKey: Self.cloudWipeDateKey)
    }

    public var isWaitingForICloud: Bool { defaults.bool(forKey: Self.cloudWipePendingKey) }

    /// 和 iCloud 传成了一次。只有删除之后才开始的导出，才说明删除传出去了；
    /// 本来就没有要传的，传成过任何一次就够了，那说明这台和 iCloud 是通的；但传完历史里又有了东西的不算：
    /// 那可能是 iCloud 里还留着的刚被带回来，得再删一遍。
    ///
    /// 没登录 iCloud 时系统报不报成功，Apple 没有写明，所以调用之前要先确认账号可用
    /// - Parameter isEmpty: 传完之后，历史里什么都没有
    public func transferred(isExport: Bool, startedAt start: Date, isEmpty: Bool) {
        guard defaults.bool(forKey: Self.cloudWipePendingKey),
              defaults.bool(forKey: Self.cloudWipeWasEmptyKey) ? isEmpty : isExport else { return }
        // 旧版删的没有记时间，那时的进程早就不在了，现在的都算之后
        if let date = defaults.object(forKey: Self.cloudWipeDateKey) as? Date, start < date { return }
        defaults.set(true, forKey: Self.cloudWipeSentKey)
    }

    /// 用户点了「完成擦除」，马上要重启去清
    /// - Parameter iCloud: 这次启动 iCloud 传得怎么样，没挂上是 nil。清库之后没传完的删除再也传不出去，
    ///   所以删除之后导出成功过、现在也没有报错，才把提醒清掉
    public func finishErasing(storeAt url: URL?, iCloud: CloudSyncFaults?) {
        if defaults.bool(forKey: Self.cloudWipeSentKey), iCloud?.isEmpty != false {
            defaults.set(false, forKey: Self.icloudCopyMayRemainKey)
        } else if !defaults.bool(forKey: Self.cloudWipeWasEmptyKey) {
            defaults.set(true, forKey: Self.icloudCopyMayRemainKey)
        }   // 本来就没有东西要传的，不会因为这次删除多留下什么：维持原样，免得凭空多出一条去不掉的提醒
        for key in [Self.cloudWipePendingKey, Self.cloudWipeSentKey, Self.cloudWipeDateKey, Self.cloudWipeWasEmptyKey] {
            defaults.removeObject(forKey: key)
        }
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

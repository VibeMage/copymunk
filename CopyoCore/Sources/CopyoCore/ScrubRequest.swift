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

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// 刚删完，马上要重启去清
    public func erased(storeAt url: URL?, backupsLeft: [URL]) {
        note(backupsLeft)
        finishErasing(storeAt: url)
    }

    /// 刚删完，但库文件现在不能删：删除还没传到 iCloud，或者 iCloud 上那份够不着。
    /// 以前没清成的请求也要撤掉，不然下次启动看到库是空的就整个删了，还没传出去的删除也跟着没了
    public func erasedKeepingStore(backupsLeft: [URL]) {
        note(backupsLeft)
        defaults.removeObject(forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.legacyPendingKey)
    }

    /// 用户点了「完成擦除」，马上要重启去清
    public func finishErasing(storeAt url: URL?) {
        defaults.set(url.flatMap(StoreScrub.identity(ofStoreAt:)), forKey: Self.pendingKey)
        defaults.set(true, forKey: Self.owesNoticeKey)
    }

    private func note(_ backups: [URL]) {
        defaults.set(backups.map(\.lastPathComponent), forKey: Self.backupsLeftKey)
    }

    /// 点删除时记过哪些备份没删掉。旧版没有记，这时分不清哪些是后来做的，不能请用户都删掉
    public var knowsBackupsLeft: Bool { defaults.object(forKey: Self.backupsLeftKey) != nil }

    /// 现有的备份里，哪些是点删除时没删掉的。之后用户自己「备份并重新开始」留下的不算：里面是之后存的内容。
    /// 旧版没有记，说不清，全都算。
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
    /// 磁盘写满时清掉的记录写不进文件，下次启动又会看到它，所以「删过没有」不靠它，只看库换了没有、是不是空的
    public func run(storeAt url: URL) -> StoreScrub.Outcome {
        let outcome = StoreScrub.run(at: url, target: defaults.string(forKey: Self.pendingKey),
                                     legacy: defaults.bool(forKey: Self.legacyPendingKey))
        switch outcome {
        case .notNeeded, .failed, .notCleaned: break
        case .done, .cleaned, .alreadyDone:
            defaults.removeObject(forKey: Self.pendingKey)
            defaults.removeObject(forKey: Self.legacyPendingKey)
        }
        return outcome
    }

    /// 该说哪句话。取一次就清掉：没清成的下次启动接着清，但不再说一遍
    public func takeNotice(after outcome: StoreScrub.Outcome) -> Notice? {
        guard defaults.bool(forKey: Self.owesNoticeKey) else { return nil }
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

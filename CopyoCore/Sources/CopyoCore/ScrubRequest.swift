import Foundation

/// 「删除所有数据」到真正清库之间要跨一次重启，中间记的几样东西都在这里：
/// 要清哪份库、它当时的样子（见 `StoreScrub`），和重启之后该说哪句话。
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

    /// 下次启动建容器之前要清的是哪一份库，存的是 `StoreScrub.mark`
    static let pendingKey = "pendingStoreScrubID"
    /// 1.3.1 及以前存的是「要不要删」
    static let legacyPendingKey = "pendingStoreScrub"
    /// iCloud 开着时删的：要等用户点「完成擦除」才清，可能隔好几天。先记下删完那一刻的样子
    static let erasedKey = "erasedStoreMark"
    /// 重启之后还欠一句交代（应用会自己重启，不说的话像崩了）
    static let owesNoticeKey = "justErasedAll"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// 刚删完，马上要重启去清
    public func erased(storeAt url: URL?) {
        defaults.set(url.flatMap(StoreScrub.mark(forStoreAt:)), forKey: Self.pendingKey)
        defaults.set(true, forKey: Self.owesNoticeKey)
    }

    /// 刚删完，但要等删除传到 iCloud，用户点「完成擦除」才清。样子必须现在记：
    /// 等到那时再记，这期间存的就成了「当时就有的」，会连库一起删掉
    public func erasedWaitingForICloud(storeAt url: URL?) {
        defaults.set(url.flatMap(StoreScrub.mark(forStoreAt:)), forKey: Self.erasedKey)
    }

    /// 用户点了「完成擦除」，马上要重启去清
    public func finishErasing(storeAt url: URL?) {
        let current = url.flatMap(StoreScrub.markOfChangedStore(at:))
        let erased = defaults.string(forKey: Self.erasedKey)
        // 旧版删的没有记，或者这期间换过库：说不清哪些是之后存的，当作变过，一条都不删
        let mark = erased.flatMap { StoreScrub.isSameStore($0, current) ? $0 : nil } ?? current
        defaults.set(mark, forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.erasedKey)
        defaults.set(true, forKey: Self.owesNoticeKey)
    }

    /// 没重启成，当场已经说过了。要清哪份库的记录留着，用户自己退出再打开也照样清
    public func toldAlready() { defaults.removeObject(forKey: Self.owesNoticeKey) }

    /// 启动时、建容器之前调用。
    ///
    /// 磁盘写满时清掉的记录写不进文件，下次启动又会看到它，所以「删过没有」不靠它，只看库换了没有、变了没有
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

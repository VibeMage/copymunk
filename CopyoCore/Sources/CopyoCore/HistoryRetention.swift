import Foundation

/// 历史超过上限时清掉哪些：只算未固定的条目，固定内容不占配额。
///
/// 从 Pinboard 里放出来的条目（取消固定、删 Pinboard）不能按原来的 createdAt 排：
/// 它们往往比整份历史都旧，下一次复制就会被当成「最旧的」清掉，而固定过的正是用户最想留的。
/// 所以从放出来那一刻重新算起，等它之后又新增了 `limit` 条才轮到它；
/// 这期间它也不占别人的位置，放出一整板不会把现有历史挤掉。
public enum HistoryRetention {
    public struct Entry {
        public var createdAt: Date
        /// 从 Pinboard 里放出来的时间，没固定过就是 nil。之后又复制过一次的（createdAt 更新了）按普通条目算
        public var releasedAt: Date?

        public init(createdAt: Date, releasedAt: Date? = nil) {
            self.createdAt = createdAt
            self.releasedAt = releasedAt
        }

        var isReleased: Bool { releasedAt.map { $0 > createdAt } ?? false }
    }

    /// - Parameters:
    ///   - limit: <= 0 表示不限制
    ///   - entries: 全部未固定的条目，新的在前
    /// - Returns: 该清掉的下标
    public static func overflow(limit: Int, entries: [Entry]) -> [Int] {
        guard limit > 0 else { return [] }
        let ordinary = entries.indices.filter { !entries[$0].isReleased }
        guard ordinary.count >= limit else { return [] }
        // 留得下的最旧一条普通条目：比它还早放出来的，后面已经新增了 limit 条
        let cutoff = entries[ordinary[limit - 1]].createdAt
        let released = entries.indices.filter { index in
            guard entries[index].isReleased, let releasedAt = entries[index].releasedAt else { return false }
            return releasedAt < cutoff
        }
        return ordinary.dropFirst(limit) + released
    }
}

import CopyoCore
import Foundation
import SwiftData

/// 记下条目是什么时候从 Pinboard 里放出来的，清上限时用（规则见 `HistoryTrimming`）。
///
/// 只记在这台 Mac 的偏好里，没给数据模型加字段：加字段会改动 iCloud 的数据结构。
/// 代价是别的设备不知道这个时间，iCloud 同步时 iPhone 或旧版 Mac 仍可能按原来的时间清掉它们。
@MainActor
enum PinReleases {
    private static let releasedKey = "pinReleasedAt"
    /// 上一次看到时固定着的条目。别的设备经 iCloud 取消固定、删 Pinboard 不经过这里的代码，靠前后对比认出来
    private static let pinnedKey = "pinnedLastSeen"

    /// 在保存之前调用：先记账再落盘，中途退出最多多记一笔，不会漏
    static func record(_ items: [ClipItem], at date: Date = Date()) {
        var released = stored
        for item in items {
            if let key = key(for: item.persistentModelID) { released[key] = date.timeIntervalSinceReferenceDate }
        }
        save(released)
    }

    /// 记账之后那次保存没成，用它退回去
    static func snapshot() -> [String: Double] { stored }
    static func restore(_ snapshot: [String: Double]) { save(snapshot) }

    static var isEmpty: Bool { stored.isEmpty }

    static func entries(for items: [ClipItem]) -> [HistoryTrimming.Entry] {
        let released = stored
        return items.map { item in
            HistoryTrimming.Entry(createdAt: item.createdAt,
                                   releasedAt: key(for: item.persistentModelID).flatMap { released[$0] }
                                       .map(Date.init(timeIntervalSinceReferenceDate:)))
        }
    }

    static func date(for item: ClipItem) -> Date? {
        key(for: item.persistentModelID).flatMap { stored[$0] }.map(Date.init(timeIntervalSinceReferenceDate:))
    }

    /// 启动时和每次清上限之前调用（不限量时不清，也就不调用）：补记别处放出来的，去掉又固定回去的和已经删掉的
    static func reconcile(in context: ModelContext) {
        guard let pinnedIDs = try? context.fetchIdentifiers(FetchDescriptor<ClipItem>(predicate: #Predicate { $0.pinboard != nil })) else { return }
        let pinned = Set(pinnedIDs.compactMap(key))
        let before = Set(UserDefaults.standard.stringArray(forKey: pinnedKey) ?? [])
        var released = stored
        let now = Date().timeIntervalSinceReferenceDate
        for key in before.subtracting(pinned) where released[key] == nil { released[key] = now }
        if !released.isEmpty {
            guard let unpinnedIDs = try? context.fetchIdentifiers(FetchDescriptor<ClipItem>(predicate: #Predicate { $0.pinboard == nil })) else { return }
            let unpinned = Set(unpinnedIDs.compactMap(key))
            released = released.filter { unpinned.contains($0.key) }
        }
        save(released)
        if pinned != before { UserDefaults.standard.set(pinned.sorted(), forKey: pinnedKey) }
    }

    private static var stored: [String: Double] {
        UserDefaults.standard.dictionary(forKey: releasedKey) as? [String: Double] ?? [:]
    }

    private static func save(_ released: [String: Double]) {
        guard released != stored else { return }
        UserDefaults.standard.set(released, forKey: releasedKey)
    }

    /// 条目在库里的 URI，跨启动不变。SwiftData 没有直接给出，只能从它的编码里取
    private static func key(for id: PersistentIdentifier) -> String? {
        struct Encoded: Decodable {
            struct Implementation: Decodable { var uriRepresentation: String }
            var implementation: Implementation
        }
        guard let data = try? JSONEncoder().encode(id) else { return nil }
        return try? JSONDecoder().decode(Encoded.self, from: data).implementation.uriRepresentation
    }
}

import CopyoCore
import SwiftData
import SwiftUI

/// 面板的列表看哪些、取多少。面板一屏只露出几张卡，历史却可能有几万条，所以只取最前面一段，
/// 往右翻到快到头时再多取；筛选和搜索的结果、条数与全部取出来再过滤完全一样。
///
/// 取出来的条目由 `PanelRootView` 的 `@Query` 拿着：别的 Mac 同步来的、别处删掉的，面板开着时照样当场更新。
@MainActor @Observable
final class HistoryList {
    /// 筛选范围：六项类型筛选与 Pinboard 互斥（选了某个 Pinboard，类型胶囊一个都不亮）
    enum Scope: Hashable {
        case kind(ClipKind?)
        case pinboard(PersistentIdentifier)
    }

    /// 查询看的全部条件。界面还没跟上最新的条件时（刚打完字就按 ↩），按键处理据此自己去取，见 `PanelRootView.saved`
    struct Key: Hashable {
        var scope: Scope
        var search: String
        var limit: Int
        /// 有搜索词时结果是算出来的，历史一变就要重算；没有时 @Query 自己会跟着变
        var revision: Int
        var isLive: Bool
    }

    var scope: Scope = .kind(nil) { didSet { if scope != oldValue { limit = Self.pageSize } } }
    var search = "" { didSet { if search != oldValue { limit = Self.pageSize } } }
    private var limit = pageSize
    /// 面板开着。收起之后只留着屏上那几张，每次复制就不用再去整份历史里找最近的
    private var isLive = false
    /// 收起时屏上那几张。留着它们，下次打开只补新的
    private var parked: [PersistentIdentifier] = []

    @ObservationIgnored let history: HistoryStore
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private var found: (scope: Scope, search: String, revision: Int, rows: [(id: PersistentIdentifier, createdAt: Date)])?

    private static let pageSize = 60
    /// 离已取出的末尾还有这么多张时就再取
    private static let margin = 20
    private static let parkedCount = 12

    init(history: HistoryStore, context: ModelContext) {
        self.history = history
        self.context = context
    }

    var key: Key {
        Key(scope: scope, search: search, limit: limit, revision: search.isEmpty ? 0 : revision, isLive: isLive)
    }

    /// 历史变过几次。在 Pinboard 里搜索时，别处写过库就要重算：只是固定状态变了的话，索引看不出来
    private var revision: Int {
        if case .pinboard = scope { return history.revision + history.index.refreshes }
        return history.revision
    }

    // MARK: - 开合

    func panelWillShow() {
        limit = Self.pageSize
        isLive = true
    }

    func panelDidHide() {
        guard isLive else { return }
        // 下次打开时搜索词是空的，从最前面看起
        search = ""
        var first = descriptor
        first.fetchLimit = Self.parkedCount
        parked = (try? context.fetchIdentifiers(first)) ?? []
        isLive = false
        found = nil
    }

    // MARK: - 取多少

    /// 后面还有没取出来的
    func hasMore(than loaded: Int) -> Bool {
        search.isEmpty ? loaded >= limit : matches.count > limit
    }

    /// 用到第 `index` 张了，后面剩得不多就再取一段。每次翻倍，一直往右翻也只会取几次
    func reach(_ index: Int, loaded: Int) {
        guard isLive, index >= loaded - Self.margin, hasMore(than: loaded) else { return }
        limit = max(limit, index + Self.margin) * 2
    }

    /// End：全部取出来
    func reachEnd() { limit = .max / 2 }

    /// 比 `date` 新的都要取到，再多取几张
    func reach(past date: Date) {
        let newer: Int
        if !search.isEmpty {
            newer = matches.count { $0.createdAt > date }
        } else {
            switch scope {
            case .pinboard: newer = .max / 4      // 一个 Pinboard 里没有多少，全取
            case .kind: newer = (try? context.fetchCount(FetchDescriptor(predicate: predicate(newerThan: date)))) ?? 0
            }
        }
        limit = max(limit, newer + Self.margin)
    }

    // MARK: - 查询

    /// 符合搜索词的总数，不受取了多少影响
    var matchCount: Int { matches.count }

    func matchCount(excluding ids: Set<PersistentIdentifier>) -> Int { matches.count { !ids.contains($0.id) } }

    func matches(_ item: ClipItem) -> Bool {
        switch scope {
        case .kind(let kind): guard KindPresentation.matches(item, filter: kind) else { return false }
        case .pinboard(let id): guard item.pinboard?.persistentModelID == id else { return false }
        }
        return search.isEmpty || HistoryIndex.Row(item).contains(search)
    }

    var descriptor: FetchDescriptor<ClipItem> {
        let order = [SortDescriptor(\ClipItem.createdAt, order: .reverse)]
        guard isLive else { return Self.only(parked, order) }
        guard search.isEmpty else { return Self.only(matches.prefix(limit).map(\.id), order) }
        var descriptor: FetchDescriptor<ClipItem>
        switch scope {
        case .kind: descriptor = FetchDescriptor(predicate: predicate(newerThan: nil), sortBy: order)
        case .pinboard(let id):
            descriptor = FetchDescriptor(predicate: #Predicate { $0.pinboard?.persistentModelID == id }, sortBy: order)
        }
        if limit < .max / 4 { descriptor.fetchLimit = limit }
        return descriptor
    }

    func fetch() -> [ClipItem] { (try? context.fetch(descriptor)) ?? [] }

    private static func only(_ ids: [PersistentIdentifier], _ order: [SortDescriptor<ClipItem>]) -> FetchDescriptor<ClipItem> {
        FetchDescriptor(predicate: #Predicate { ids.contains($0.persistentModelID) }, sortBy: order)
    }

    /// 类型筛选，规则同 `KindPresentation.matches`：富文本归在文本里，认不出的种类也当文本
    private func predicate(newerThan date: Date?) -> Predicate<ClipItem>? {
        guard case .kind(let kind) = scope else { return nil }
        let after = date ?? .distantPast
        guard let kind else { return date == nil ? nil : #Predicate { $0.createdAt > after } }
        if kind == .text {
            let others = ClipKind.allCases.filter { $0 != .text && $0 != .richText }.map(\.rawValue)
            return date == nil ? #Predicate { !others.contains($0.kindRaw) }
                : #Predicate { !others.contains($0.kindRaw) && $0.createdAt > after }
        }
        let raw = kind.rawValue
        return date == nil ? #Predicate { $0.kindRaw == raw } : #Predicate { $0.kindRaw == raw && $0.createdAt > after }
    }

    /// 搜索结果，新→旧。条件和历史都没变就用上次算的
    private var matches: [(id: PersistentIdentifier, createdAt: Date)] {
        let revision = revision
        if let found, found.scope == scope, found.search == search, found.revision == revision { return found.rows }
        let rows: [(id: PersistentIdentifier, createdAt: Date)]
        switch scope {
        case .kind(let kind):
            rows = history.index.search(search, kind: kind)
        case .pinboard(let id):
            let pinned = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.pinboard?.persistentModelID == id },
                                                   sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
            rows = ((try? context.fetch(pinned)) ?? []).filter(matches).map { ($0.persistentModelID, $0.createdAt) }
        }
        // 第一次搜索可能刚把索引建好，版本跟着变了
        found = (scope, search, self.revision, rows)
        return rows
    }
}

/// 把 `HistoryList` 的条件交给 `PanelRootView` 的 `@Query`：查询条件只能在建视图时给
struct PanelHost: View {
    let list: HistoryList
    let actions: PanelActions

    var body: some View {
        PanelRootView(list: list, actions: actions, key: list.key, descriptor: list.descriptor)
    }
}

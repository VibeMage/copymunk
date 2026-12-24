import CopyoCore
import Foundation
import SwiftData

/// 整份历史的文字副本，搜索和去重用。`createdAt` 没有索引，历史一长，每问一次「最近的几条」库都要从头扫到尾；
/// 搜索又必须在 Swift 里比（大小写、重音、中文的规则和库里的不一样），全表取成 `ClipItem` 放在主线程上更慢。
///
/// 启动时在后台建好，之后自己写库的每一步都跟着改一笔（`HistoryStore`）；别处写进来的
/// （文件夹同步导入、iCloud）由 `refresh` 在后台对一遍账，只有真的变了才换。图片和富文本不在里面。
@MainActor @Observable
final class HistoryIndex {
    struct Row: Sendable {
        let id: PersistentIdentifier
        let createdAt: Date
        let kindRaw: String
        let plainText: String?
        let sourceAppName: String?
        let filePaths: [String]
        let imageHash: String?

        init(_ item: ClipItem) {
            id = item.persistentModelID
            createdAt = item.createdAt
            kindRaw = item.kindRaw
            plainText = item.plainText
            sourceAppName = item.sourceAppName
            filePaths = item.filePaths
            imageHash = item.imageHash
        }

        var kind: ClipKind { ClipKind(rawValue: kindRaw) ?? .text }

        /// localizedCaseInsensitiveContains 避免为每条记录分配小写副本
        func contains(_ search: String) -> Bool {
            plainText?.localizedCaseInsensitiveContains(search) == true
                || sourceAppName?.localizedCaseInsensitiveContains(search) == true
                || filePaths.contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    private enum Change {
        case put(Row)
        case remove(Set<PersistentIdentifier>)
    }

    /// 旧→新
    @ObservationIgnored private var rows: [Row] = []
    /// 内容变过几次。搜索结果按它判断要不要重算
    private(set) var revision = 0
    /// 对过几次账，没有变化的也算。固定在哪个 Pinboard 不记在这里，别处改了它只能靠这个知道
    private(set) var refreshes = 0

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private var reading: Reading?
    /// 读库期间自己又写的，读完补上
    @ObservationIgnored private var journal: [Change] = []
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var isBuilt = false
    /// 别处刚写过库，还没开始对账
    @ObservationIgnored private var isStale = false

    private static let queue = DispatchQueue(label: "dev.vibemage.Copyo.history-index", qos: .utility)

    init(container: ModelContainer) {
        self.container = container
        refresh()
    }

    /// 与库里一致，可以拿来去重。还没建好、或者别处刚写过还没对完账时是 false
    var isCurrent: Bool { isBuilt && !isStale && reading == nil }

    /// 最近的几条，新→旧
    func newest(_ count: Int) -> ReversedCollection<ArraySlice<Row>> { rows.suffix(count).reversed() }

    // MARK: - 自己写库时跟着改

    /// - Parameter isNew: 刚插进库的，不用再从头到尾找一遍有没有旧的
    func put(_ item: ClipItem, isNew: Bool = false) { apply(.put(Row(item)), isNew: isNew) }

    func remove(_ ids: Set<PersistentIdentifier>) { apply(.remove(ids)) }

    private func apply(_ change: Change, isNew: Bool = false) {
        if reading != nil { journal.append(change) }
        Self.apply(change, to: &rows, isNew: isNew)
        revision += 1
    }

    private nonisolated static func apply(_ change: Change, to rows: inout [Row], isNew: Bool = false) {
        switch change {
        case .put(let row):
            // 去重提到最前的那条就在末尾附近
            if !isNew, let old = rows.lastIndex(where: { $0.id == row.id }) { rows.remove(at: old) }
            let index = (rows.lastIndex { $0.createdAt <= row.createdAt } ?? -1) + 1
            rows.insert(row, at: index)
        case .remove(let ids):
            // 平时一次只删一条：清上限删的是最旧的，面板里删的多半是最近的
            if ids.count == 1, let id = ids.first {
                if rows.first?.id == id { rows.removeFirst() }
                else if let index = rows.lastIndex(where: { $0.id == id }) { rows.remove(at: index) }
            } else {
                rows.removeAll { ids.contains($0.id) }
            }
        }
    }

    // MARK: - 建立与对账

    /// 一次后台读库。结果只在 `work` 跑完之后才读，两边不会同时碰它
    private final class Reading: @unchecked Sendable {
        var work: DispatchWorkItem!
        /// nil 是读失败，或者什么都没变
        var rows: [Row]?
    }

    /// 知道别处写过库了、对账要等一会儿才做：这期间去重不能用它
    func markStale() { isStale = true }

    /// 别处写进来的（同步）之后调用；启动时也用它建第一份。在后台读，读完有变化才换
    func refresh() {
        guard reading == nil else { return refreshAgain = true }
        isStale = false
        let reading = Reading()
        let known = rows, container = container, isBuilt = isBuilt
        reading.work = DispatchWorkItem { reading.rows = Self.read(container, known: isBuilt ? known : nil) }
        reading.work.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.finish(reading) }
        }
        self.reading = reading
        Self.queue.async(execute: reading.work)
    }

    private func finish(_ done: Reading) {
        guard reading === done else { return }      // buildIfNeeded 已经收过了
        reading = nil
        // work 的代码块拿着 done，done 又拿着 work：不断开的话，每对一次账就漏掉一整份索引
        done.work = nil
        if var fresh = done.rows {
            journal.forEach { Self.apply($0, to: &fresh) }
            rows = fresh
            isBuilt = true
            revision += 1
        }
        journal.removeAll()
        refreshes += 1
        if refreshAgain {
            refreshAgain = false
            refresh()
        }
    }

    /// 要搜索、第一份却还没建好时等它一下。5 万条约一两秒，只会发生在刚启动那会儿
    private func buildIfNeeded() {
        guard !isBuilt else { return }
        if reading == nil { refresh() }
        guard let reading else { return }
        reading.work.wait()
        finish(reading)
    }

    private nonisolated static func read(_ container: ModelContainer, known: [Row]?) -> [Row]? {
        let context = ModelContext(container)
        let order = [SortDescriptor(\ClipItem.createdAt)]
        func full(_ predicate: Predicate<ClipItem>?) throws -> [Row] {
            var descriptor = FetchDescriptor<ClipItem>(predicate: predicate, sortBy: order)
            descriptor.propertiesToFetch = [\.createdAt, \.kindRaw, \.plainText, \.sourceAppName, \.filePaths, \.imageHash]
            return try context.fetch(descriptor).map(Row.init)
        }
        guard let known else { return try? full(nil) }

        // 先只取时间：文字存进去就不再改，重新复制过的时间一定会变
        var descriptor = FetchDescriptor<ClipItem>(sortBy: order)
        descriptor.propertiesToFetch = [\.createdAt]
        guard let now = try? context.fetch(descriptor).map({ (id: $0.persistentModelID, createdAt: $0.createdAt) }) else { return nil }
        if now.count == known.count, zip(now, known).allSatisfy({ $0.id == $1.id && $0.createdAt == $1.createdAt }) { return nil }
        var byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let changed = now.filter { byID[$0.id]?.createdAt != $0.createdAt }.map(\.id)
        if !changed.isEmpty {
            guard let rows = try? full(#Predicate { changed.contains($0.persistentModelID) }) else { return nil }
            for row in rows { byID[row.id] = row }
        }
        return now.compactMap { byID[$0.id] }
    }

    // MARK: - 搜索

    /// 符合条件的全部条目，新→旧。逐条比对分给几个核一起做，主线程等它做完：打字之后马上按 ↩ 要落在新结果上
    func search(_ text: String, kind: ClipKind?) -> [(id: PersistentIdentifier, createdAt: Date)] {
        buildIfNeeded()
        let rows = rows
        let chunk = 512
        let chunks = (rows.count + chunk - 1) / chunk
        var hits = [[Int]](repeating: [], count: chunks)
        hits.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let buffer = buffer
            DispatchQueue.concurrentPerform(iterations: chunks) { n in
                let range = (n * chunk)..<min(rows.count, (n + 1) * chunk)
                buffer[n] = range.filter { KindPresentation.matches(rows[$0].kind, filter: kind) && rows[$0].contains(text) }
            }
        }
        return hits.joined().reversed().map { (rows[$0].id, rows[$0].createdAt) }
    }
}

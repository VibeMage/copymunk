import CopyoCore
import Foundation
import SwiftData

/// 往历史里写的东西都从这里走：记录新内容、固定、删除、撤销、清空。
///
/// 存不进去（多半是磁盘满了）时分两种：
/// - 用户自己做的动作：抛错。没存成的改动已经撤掉，界面还是库里的样子，由调用方说明没能保存；
/// - 新复制的内容：拿在手里（`held`），每隔一会儿再试，面板和菜单栏说明它还没存下。
///
/// 手里的内容不放进 `context`。所以 context 里从来没有「还没存的改动」，一次没存成时可以放心整个撤掉，
/// 不会把别的内容一起丢了；各条也能分开试，一条存不下不耽误别的。
@MainActor @Observable
final class HistoryStore {
    /// 没能存进去
    struct SaveFailure: Error {
        let isStorageFull: Bool

        /// 轻提示里的一句
        @MainActor var message: String {
            let failed = String(localized: "Couldn’t save")
            return isStorageFull ? "\(failed) · \(StoreTrouble.storageFull)" : failed
        }
    }

    /// 复制了、还没存下的一条
    struct Held {
        /// 只用来显示和保管内容，从不插进任何 context
        let item: ClipItem
        /// 库里内容相同的那一条。存下之后它会被提到最前，所以列表里先不画它
        let replaces: PersistentIdentifier?
    }

    /// 按复制的先后排
    private(set) var held: [Held] = []
    /// 手里那些存不下，是不是因为空间不足
    private(set) var isStorageFull = false
    /// 菜单栏图标不是 SwiftUI 画的，变了要另外告诉它
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored let index: HistoryIndex
    /// 自己写过几次库，固定和取消固定也算
    private var writes = 0
    /// 历史变过几次，包括别处写进来的。搜索结果按它判断要不要重算
    var revision: Int { writes + index.revision }
    @ObservationIgnored private let context: ModelContext
    /// 上次没存成的改动还没撤干净（见 `undoUnsavedChanges`）
    @ObservationIgnored private var needsSettling = false
    @ObservationIgnored private var retryTimer: Timer?
    /// 刚从手里存进库的几条。界面换上库里那条之前，用户可能已经对着手里那份点了下去（见 `stored`）
    @ObservationIgnored private var justSaved: [(item: ClipItem, id: PersistentIdentifier)] = []
    /// 每隔这么久看一眼剩余空间，比上次没存成时多了才试写
    private static let checkInterval: TimeInterval = 5
    /// 空间没变多也隔这么久试一次：存不下的原因不一定是空间
    private static let retryInterval: TimeInterval = 60
    /// 剩余空间比这多就不用试写
    private static let ampleSpace: UInt64 = 64 * 1_048_576
    /// 剩余空间平时就有零碎的起伏，多出这么多才算
    private static let spaceGained: UInt64 = 1_048_576
    /// 上次试的时候的剩余空间，和是什么时候试的
    @ObservationIgnored private var freeWhenTried: UInt64 = 0
    @ObservationIgnored private var lastTried: TimeInterval = 0

    init(context: ModelContext) {
        self.context = context
        // 只在 `write` 里存。自动保存会绕过那里的检查，把没撤干净的改动写进库
        context.autosaveEnabled = false
        index = HistoryIndex(container: context.container)
    }

    /// 别处写了库（文件夹同步导入、iCloud）之后调用
    func noteExternalChange() { index.refresh() }

    /// 知道别处写了库、`noteExternalChange` 要过一会儿才来。这期间去重改去查库，刚送来的那条才认得出来
    func expectExternalChange() { index.markStale() }

    var hasUnsaved: Bool { !held.isEmpty }

    /// 现在退出会丢掉几条。只是把旧的一条提到最前、内容一字不差的不算，它还在库里
    var countLostByQuitting: Int {
        held.count { entry in
            guard let row = try? recentDuplicate(of: entry.item) else { return true }
            return Self.isText(entry.item) && row.rtfData != entry.item.rtfData
        }
    }

    // MARK: - 说明
    // 面板、菜单栏和退出前的确认框共用

    static var unsavedExplanation: String {
        String(localized: "Your latest clips haven’t been saved yet. They’ll be lost if you quit Copymunk.")
    }

    var unsavedReason: String {
        isStorageFull ? StoreTrouble.storageFull : String(localized: "Copymunk will keep trying to save them.")
    }

    // MARK: - 新复制的内容

    /// 记下新复制的一条。存不下就拿在手里
    func record(_ item: ClipItem) {
        // 同样的内容手里已经有一份：换成新的这份，和库里的去重一个道理
        held.removeAll { Self.isSameContent(.init($0.item), .init(item)) }
        let free = freeSpace
        do {
            try save(item)
        } catch {
            return hold(item, because: error, free: free)
        }
        // 刚存成一条，手里别的多半也能存了
        if hasUnsaved { retry() } else { settle() }
    }

    /// 把手里的逐条再试一遍，从小的开始：大的先试会把刚腾出的空间占掉。存进去的时间不变，列表次序不受影响
    func retry() {
        // 试之前量：试写用掉的空间，删了之后要过一会儿才还回来，试完再量会以为空间又变多了
        freeWhenTried = freeSpace
        lastTried = ProcessInfo.processInfo.systemUptime
        var full = false
        for entry in held.sorted(by: { Self.size($0.item) < Self.size($1.item) }) {
            do {
                try keep(entry)
            } catch {
                // 空间不足：后面的只会更大，这一轮不用再试。别的原因：后面的也许存得下
                full = failure(error).isStorageFull
                if full { break }
            }
        }
        if hasUnsaved, full != isStorageFull { isStorageFull = full }
        settle()
    }

    /// 每次试写都可能把剩下的空间写满再删掉，大图尤其费硬盘，所以平时只看一眼
    private func retryIfWorthwhile() {
        guard freeSpace > freeWhenTried + Self.spaceGained
            || ProcessInfo.processInfo.systemUptime - lastTried >= Self.retryInterval else { return }
        retry()
    }

    /// 补上来源色（SourceColorBackfill）。只写颜色这一个字段，条目别的变化不动
    func fillColor(_ hex: String, forBundleID bundleID: String, since: Date) -> Bool {
        for entry in held where entry.item.sourceAppBundleID == bundleID && entry.item.sourceColorHex == nil {
            entry.item.sourceColorHex = hex
        }
        let wanted: String? = bundleID
        let descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate {
            $0.sourceAppBundleID == wanted && $0.sourceColorHex == nil && $0.createdAt >= since
        })
        do {
            let rows = try context.fetch(descriptor)
            if !rows.isEmpty { try write { rows.forEach { $0.sourceColorHex = hex } } }
            return true
        } catch {
            return false
        }
    }

    /// 手里那条的大块数据，不在手里就是 nil。缩略图和拖出平时是在后台按标识去库里读的
    func unsavedData(of item: ClipItem) -> (rtf: Data?, image: Data?)? {
        guard held.contains(where: { $0.item === item }) else { return nil }
        return (item.rtfData, item.imageData)
    }

    /// 手里的也不要了
    private func discardHeld() {
        held.removeAll()
        settle()
    }

    /// 手里的一条存进库
    @discardableResult
    private func keep(_ entry: Held) throws -> ClipItem {
        let row = try save(entry.item, isLate: true)
        held.removeAll { $0.item === entry.item }
        justSaved = justSaved.suffix(20) + [(entry.item, row.persistentModelID)]
        return row
    }

    private func hold(_ item: ClipItem, because error: Error, free: UInt64) {
        // 手里本来就有的，还从它们上次试的时候算起
        freeWhenTried = hasUnsaved ? min(freeWhenTried, free) : free
        if !hasUnsaved { lastTried = ProcessInfo.processInfo.systemUptime }
        let full = failure(error).isStorageFull
        if full != isStorageFull { isStorageFull = full }
        let index = held.firstIndex { $0.item.createdAt > item.createdAt } ?? held.endIndex
        held.insert(Held(item: item, replaces: (try? recentDuplicate(of: item))?.persistentModelID), at: index)
        settle()
    }

    private func settle() {
        if hasUnsaved, retryTimer == nil {
            let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.retryIfWorthwhile() }
            }
            RunLoop.main.add(timer, forMode: .common)
            retryTimer = timer
        } else if !hasUnsaved {
            retryTimer?.invalidate()
            retryTimer = nil
        }
        onChange?()
    }

    /// 与最近记录去重：内容相同则把旧条目提到最前，而不是重复插入。
    /// 同一套规则在 CopyoCore 的 `ClipSaver` 里另有一份跨平台实现（iOS 主应用与扩展在用），
    /// 这里为避免 Mac 版回归没有改成调用它——改动去重条件或上限策略时两处都要改。
    /// - Parameter isLate: 是手里那条，早就复制了、现在才存
    /// - Returns: 库里的那一条
    @discardableResult
    private func save(_ item: ClipItem, isLate: Bool = false) throws -> ClipItem {
        if let duplicate = try recentDuplicate(of: item) {
            // 手里的这份存得晚了，库里同样的内容已经更新过。刚复制的不比时间：库里那条的时间可能在未来，
            // 是时钟偏快的设备同步来的，或者这台 Mac 的时间调错过
            if isLate, duplicate.createdAt >= item.createdAt { return duplicate }
            // 同一文本这次可能带来不同的富文本格式（或不再有），同步最新表示。没变就不写，白写一遍大块数据
            let newRTF = Self.isText(item) && duplicate.rtfData != item.rtfData
            // 颜色还在算、来源没变的，先留着原来的颜色
            let color = item.sourceColorHex ?? (duplicate.sourceAppBundleID == item.sourceAppBundleID ? duplicate.sourceColorHex : nil)
            try write(adding: newRTF ? [item.rtfData] : []) {
                duplicate.createdAt = item.createdAt
                duplicate.sourceAppBundleID = item.sourceAppBundleID
                duplicate.sourceAppName = item.sourceAppName
                duplicate.sourceColorHex = color
                if newRTF { duplicate.rtfData = item.rtfData }
                if Self.isText(item) { duplicate.kindRaw = item.kindRaw }
            }
            index.put(duplicate)
            return duplicate
        }
        // 插进去的是另做的一份：没存成要把它撤掉，撤掉的对象不能再用，手里那份得留着
        let row = DeletedClip(item).makeItem()
        try write(adding: [row.rtfData, row.imageData]) { context.insert(row) }
        index.put(row, isNew: true)
        // 必须先落盘再清上限：fetchOffset 只作用于已落盘的行，未保存的插入会被追加在
        // 结果末尾——先清的话，历史一满（默认 500 条）每次新复制都正好被当成「最旧的」删掉。
        trim()
        return row
    }

    /// 超过上限时清掉最旧的（规则见 HistoryLimit）。没清成不要紧，下次复制再清
    private func trim() {
        guard let overflow = try? HistoryLimit.overflow(limit: HistoryLimit.current, in: context), !overflow.isEmpty else { return }
        try? remove(overflow)
    }

    private func recentDuplicate(of item: ClipItem) throws -> ClipItem? {
        if index.isCurrent {
            guard let match = index.newest(50).first(where: { Self.isSameContent($0, .init(item)) }) else { return nil }
            // 按标识取一条，历史多长都一样快。取不到是刚被别处删掉、账还没对上，那就到库里找
            if let row = row(match.id) { return row }
        }
        var descriptor = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = 50
        return try context.fetch(descriptor).first { Self.isSameContent(.init($0), .init(item)) }
    }

    private static func isSameContent(_ a: HistoryIndex.Row, _ b: HistoryIndex.Row) -> Bool {
        switch b.kind {
        case .image:
            // 用内容哈希比较，避免把 externalStorage 的完整图片数据逐条读入内存
            a.kind == .image && a.imageHash != nil && a.imageHash == b.imageHash
        case .file:
            a.kind == .file && a.filePaths == b.filePaths
        default:
            a.kind != .image && a.kind != .file && a.plainText == b.plainText
        }
    }

    private static func size(_ item: ClipItem) -> Int {
        (item.plainText?.utf8.count ?? 0) + (item.rtfData?.count ?? 0) + (item.imageData?.count ?? 0)
    }

    private static func isText(_ item: ClipItem) -> Bool { item.kind != .image && item.kind != .file }

    // MARK: - 用户做的动作

    /// 固定到 Pinboard。手里的先要能存下，才谈得上固定
    func pin(_ item: ClipItem, to pinboard: Pinboard) throws {
        let row = try stored(item)
        try write { row.pinboard = pinboard }
    }

    func unpin(_ item: ClipItem) throws {
        try checkReady()
        try releasing([item]) { item.pinboard = nil }
    }

    func createPinboard(named name: String, sortIndex: Int, pinning item: ClipItem?) throws {
        let row = try item.map(stored)
        let pinboard = Pinboard(name: name, sortIndex: sortIndex)
        try write {
            context.insert(pinboard)
            row?.pinboard = pinboard
        }
    }

    func deletePinboard(_ pinboard: Pinboard) throws {
        try checkReady()
        try releasing(pinboard.items ?? []) { context.delete(pinboard) }
    }

    /// 删除一条，返回撤销时要用的内容
    func delete(_ item: ClipItem) throws -> DeletedClip {
        let heldIndex = held.firstIndex { $0.item === item }
        // 手里那条不在库里，磁盘满着也删得掉
        if heldIndex.map({ held[$0].replaces != nil }) ?? true { try checkReady() }
        var deleted = DeletedClip(item)
        if let index = heldIndex {
            // 库里那条同样的内容一起删，不然它会从底下冒出来
            if let row = held[index].replaces.flatMap(row) {
                deleted.pinboardID = row.pinboard?.persistentModelID
                try remove([row])
            }
            deleted.wasHeld = true
            held.remove(at: index)
            settle()
        } else {
            let row = try stored(item)
            try remove([row])
        }
        return deleted
    }

    /// ⌘Z：重建并落盘。它原来所在的 Pinboard 若在这期间被删了，就回到历史里、不再固定
    func restore(_ deleted: DeletedClip) throws -> ClipItem {
        var deleted = deleted
        deleted.sourceColorHex = SourceColorBackfill.color(forRestored: deleted)
        let item = deleted.makeItem()
        let free = freeSpace
        do {
            try write(adding: [item.rtfData, item.imageData]) {
                if let id = deleted.pinboardID {
                    item.pinboard = try context.fetch(FetchDescriptor<Pinboard>()).first { $0.persistentModelID == id }
                }
                context.insert(item)
            }
        } catch where deleted.wasHeld {
            // 删之前就没存下，回到手里就是恢复原样
            let again = deleted.makeItem()
            hold(again, because: error, free: free)
            return again
        }
        // 保存之后标识才定下来
        index.put(item, isNew: true)
        if deleted.pinboardID != nil, item.pinboard == nil {
            PinReleases.record([item])
        } else if let releasedAt = deleted.releasedAt {
            PinReleases.record([item], at: releasedAt)
        }
        return item
    }

    /// 清空历史：删掉所有没固定到 Pinboard 的，手里的也算。已固定的条目与 Pinboard 本身都保留
    func clearUnpinned() throws {
        do {
            try checkReady()
            let items = try context.fetch(FetchDescriptor<ClipItem>(predicate: #Predicate { $0.pinboard == nil }))
            try remove(items)
        } catch {
            throw failure(error)
        }
        discardHeld()
    }

    /// 「删除所有数据」：条目和 Pinboard 在同一次保存里删，读不出来也算没删成。手里的一起丢掉
    /// - Returns: 库里原来有没有东西
    func removeAll() throws -> Bool {
        let hadContent: Bool
        do {
            try checkReady()
            let items = try context.fetch(FetchDescriptor<ClipItem>())
            let boards = try context.fetch(FetchDescriptor<Pinboard>())
            hadContent = !items.isEmpty || !boards.isEmpty
            let ids = Set(items.map(\.persistentModelID))
            try write {
                items.forEach(context.delete)
                boards.forEach(context.delete)
            }
            index.remove(ids)
        } catch {
            throw failure(error)
        }
        discardHeld()
        return hadContent
    }

    /// 库里什么都没有。读不出来时说不准，不算空
    var isEmpty: Bool {
        (try? context.count(FetchDescriptor<ClipItem>())) == 0 && (try? context.count(FetchDescriptor<Pinboard>())) == 0
    }

    /// 删掉库里的这些条
    func remove(_ items: [ClipItem]) throws {
        let ids = Set(items.map(\.persistentModelID))
        try write { items.forEach(context.delete) }
        index.remove(ids)
    }

    /// 现在能不能动库，不能就抛错，什么都还没碰
    ///
    /// 磁盘一点不剩时，去读对象上还没取出来的字段会直接闪退，`do/catch` 接不住。所以凡是要先读条目或
    /// Pinboard 的动作，读之前都要先过这一关
    func checkReady() throws {
        if let storeURL, freeSpace < Self.ampleSpace, CopyoStore.isStorageFull(at: storeURL) { throw SaveFailure(isStorageFull: true) }
        guard needsSettling else { return }
        // 各读成一条，没撤干净的改动才真正作废。读不成就不能存
        var item = FetchDescriptor<ClipItem>()
        item.fetchLimit = 1
        var board = FetchDescriptor<Pinboard>()
        board.fetchLimit = 1
        do {
            _ = try context.fetch(item)
            _ = try context.fetch(board)
        } catch {
            throw failure(error)
        }
        needsSettling = false
    }

    /// 改库并存盘。主 context 只在这里存。存不成就把这次的改动全部撤掉再抛 `SaveFailure`。
    /// - Parameter blobs: 这次要写进去的大块数据。写不下时 Core Data 不报错而是直接崩溃，所以要先量空间
    func write(adding blobs: [Data?] = [], _ change: () throws -> Void) throws {
        do {
            try CopyoStore.ensureRoom(for: blobs, in: context)
            try checkReady()
            try change()
            try context.save()
            writes += 1
        } catch {
            if context.hasChanges { needsSettling = !context.undoUnsavedChanges() }
            throw failure(error)
        }
    }

    /// 从 Pinboard 里放出来：先记账再落盘，中途退出最多多记一笔，不会漏；没存成就把账也退回去
    private func releasing(_ items: [ClipItem], _ change: () -> Void) throws {
        let before = PinReleases.snapshot()
        PinReleases.record(items)
        do {
            try write(change)
        } catch {
            PinReleases.restore(before)
            throw error
        }
    }

    /// 库里的那一条。还在手里的先存下来
    private func stored(_ item: ClipItem) throws -> ClipItem {
        if let entry = held.first(where: { $0.item === item }) {
            defer { settle() }
            return try keep(entry)
        }
        guard let saved = justSaved.last(where: { $0.item === item }) else { return item }
        guard let row = row(saved.id) else { throw SaveFailure(isStorageFull: false) }
        return row
    }

    private func row(_ id: PersistentIdentifier) -> ClipItem? {
        var descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    private var storeURL: URL? {
        context.container.configurations.first { !$0.isStoredInMemoryOnly }?.url
    }

    private var freeSpace: UInt64 {
        var volume = statfs()
        guard let storeURL, statfs(storeURL.deletingLastPathComponent().path, &volume) == 0 else { return 0 }
        return UInt64(volume.f_bavail) * UInt64(volume.f_bsize)
    }

    /// 没存成的原因。读库先出错时，错误里看不出是空间不足，要去库的旁边试一下
    func failure(_ error: Error) -> SaveFailure {
        if let failure = error as? SaveFailure { return failure }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace { return SaveFailure(isStorageFull: true) }
        return SaveFailure(isStorageFull: storeURL.map(CopyoStore.isStorageFull) ?? false)
    }
}

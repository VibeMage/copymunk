import Foundation
import SwiftData

/// 采集来源。Mac 端能拿到前台应用的名字、bundle ID 与图标主题色；
/// iOS 沙盒里这些一概拿不到，本机保存的条目用 `.local`（界面把来源显示成本地化的「本机」）。
public struct ClipSource: Sendable, Equatable {
    public var appName: String?
    public var bundleID: String?
    /// "#RRGGBB"，见 `HexColor.string(red:green:blue:)`
    public var colorHex: String?

    public init(appName: String? = nil, bundleID: String? = nil, colorHex: String? = nil) {
        self.appName = appName
        self.bundleID = bundleID
        self.colorHex = colorHex
    }

    /// 本机采集：三个字段都留空，来源文案与固定灰由界面给出
    public static let local = ClipSource()
}

/// 保存的结果。命中去重时不会新增条目，而是把已有条目提到最前，
/// 界面据此决定提示「已保存」还是「已在历史里」。
public enum SaveResult {
    case inserted(ClipItem)
    case refreshed(ClipItem)

    public var item: ClipItem {
        switch self {
        case .inserted(let item), .refreshed(let item): return item
        }
    }

    public var isNew: Bool {
        if case .inserted = self { return true }
        return false
    }
}

public enum ClipSaverError: LocalizedError {
    case emptyContent

    public var errorDescription: String? {
        switch self {
        case .emptyContent:
            return "There is nothing to save."
        }
    }
}

/// 入库规则（去重 → 置顶 → 历史上限清理）的跨平台实现，供 iOS 主应用、分享扩展、App Intent 共用。
///
/// Mac 端的 `ClipboardMonitor.insertDeduplicated` 是同一套规则的原始实现，本轮**没有**改成调用这里
/// （Mac 已上架，不值得为复用冒回归风险）。两处规则必须保持一致：改动去重条件或上限策略时两边都要改。
/// 两边都必须先 save 再清理上限：`fetchOffset` 只作用于已落盘的行，未保存的插入会被追加在
/// 结果末尾，先清理就会把刚插入的这条当成超额删掉（Mac 1.2.1 及以前就是这样）。
public enum ClipSaver {
    /// 去重时回看多少条最近记录。与 Mac 端一致：足够挡住「反复复制同一段」，又不必扫全表。
    public static let duplicateScanLimit = 50

    /// 文本 / 富文本 / 链接 / 颜色。类型由 `ClipClassifier` 判定，调用方不需要自己分类。
    /// - Parameter historyLimit: 未固定条目的上限，nil 或 <= 0 表示不限制
    /// - Parameter restored: 撤销删除找回来、没有固定的条目和找回的时间，见 `overflow`
    /// - Parameter onEvicted: 这次保存顺带清掉的旧条目的标识符，见 `enforceHistoryLimit`
    @discardableResult
    public static func save(text: String,
                            rtfData: Data? = nil,
                            source: ClipSource,
                            historyLimit: Int?,
                            restored: [RestoredClip] = [],
                            in context: ModelContext,
                            onEvicted: (([PersistentIdentifier]) -> Void)? = nil) throws -> SaveResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClipSaverError.emptyContent
        }
        let item = ClipItem(kind: ClipClassifier.classify(text: text, hasRTF: rtfData != nil),
                            plainText: text,
                            rtfData: rtfData,
                            sourceAppBundleID: source.bundleID,
                            sourceAppName: source.appName,
                            sourceColorHex: source.colorHex)
        return try insert(item, historyLimit: historyLimit, restored: restored, in: context, onEvicted: onEvicted)
    }

    /// 图片。调用方负责先转成 PNG（iOS 侧用 UIImage.pngData()，Mac 侧用 NSBitmapImageRep）。
    @discardableResult
    public static func save(imagePNG: Data,
                            source: ClipSource,
                            historyLimit: Int?,
                            restored: [RestoredClip] = [],
                            in context: ModelContext,
                            onEvicted: (([PersistentIdentifier]) -> Void)? = nil) throws -> SaveResult {
        guard !imagePNG.isEmpty else { throw ClipSaverError.emptyContent }
        let item = ClipItem(kind: .image,
                            imageData: imagePNG,
                            sourceAppBundleID: source.bundleID,
                            sourceAppName: source.appName,
                            sourceColorHex: source.colorHex)
        // 去重比的是哈希，避免把 externalStorage 里的整张图读进内存
        item.imageHash = ContentHash.sha256(imagePNG)
        return try insert(item, historyLimit: historyLimit, restored: restored, in: context, onEvicted: onEvicted)
    }

    /// 上限设成 `limit` 时会被清掉多少条。口径与 `enforceHistoryLimit` 同一处：固定的不算，0 = 不限。
    /// 界面靠它在改小上限之前把条数告诉用户。
    public static func overflowCount(forLimit limit: Int,
                                     restored: [RestoredClip] = [],
                                     in context: ModelContext) throws -> Int {
        guard limit > 0 else { return 0 }
        guard restored.isEmpty else { return try overflow(beyond: limit, restored: restored, in: context).count }
        let unpinned = #Predicate<ClipItem> { $0.pinboard == nil }
        return max(0, try context.fetchCount(FetchDescriptor<ClipItem>(predicate: unpinned)) - limit)
    }

    /// 上限为 `limit` 时该清掉的条目。
    ///
    /// 撤销删除找回来的（`restored`）从找回那一刻重新算起，规则在 `HistoryTrimming`：它们可能比整份历史
    /// 都旧（原来固定着、板已经删了），按 `createdAt` 排的话，刚找回来，下一次保存就又被清掉了。
    private static func overflow(beyond limit: Int,
                                 restored: [RestoredClip],
                                 in context: ModelContext) throws -> [ClipItem] {
        guard limit > 0 else { return [] }
        let unpinned = #Predicate<ClipItem> { $0.pinboard == nil }
        guard try context.fetchCount(FetchDescriptor<ClipItem>(predicate: unpinned)) > limit else { return [] }
        var descriptor = FetchDescriptor<ClipItem>(predicate: unpinned,
                                                   sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        guard !restored.isEmpty else {
            descriptor.fetchOffset = limit
            return try context.fetch(descriptor)
        }
        let items = try context.fetch(descriptor)
        let entries = items.map { item in
            HistoryTrimming.Entry(createdAt: item.createdAt,
                                  releasedAt: restored.last { $0.id == item.persistentModelID }?.date)
        }
        return HistoryTrimming.overflow(limit: limit, entries: entries).map { items[$0] }
    }

    /// 只删未固定条目、按 createdAt 从旧到新删；固定到 Pinboard 的内容不占历史配额。
    /// 真的删掉东西时会自己 save。
    ///
    /// 返回被清掉那批条目的标识符，**必须在 delete 循环之前取**：`try context.save()` 之后
    /// `persistentModelID` 再也取不回来。调用方拿它去撤掉 Core Spotlight 索引——
    /// 这里只交出标识符、不自己做索引，因为 `CopyoCore` 是跨平台代码（`Package.swift` 声明了
    /// `.macOS(.v14)`），不能引入 CoreSpotlight。
    ///
    /// **这条路径比看上去危险得多**：它挂在 `insert` 里，也就是说**每一次保存都可能静默清掉
    /// 若干条旧记录**，漏掉返回值就等于在系统搜索里留下一批点不开的孤儿。
    @discardableResult
    public static func enforceHistoryLimit(_ limit: Int,
                                           restored: [RestoredClip] = [],
                                           in context: ModelContext) throws -> [PersistentIdentifier] {
        let overflow = try overflow(beyond: limit, restored: restored, in: context)
        guard !overflow.isEmpty else { return [] }
        let evicted = overflow.map(\.persistentModelID)
        for item in overflow {
            context.delete(item)
        }
        try context.save()
        return evicted
    }

    // MARK: - 内部

    /// `onEvicted` 没有并进 `SaveResult`：那个枚举的两个 case 被调用方与测试直接模式匹配，
    /// 给它加载荷会波及一堆和索引毫无关系的调用点。回调把「谁被清掉了」同步交出去就够了。
    private static func insert(_ newItem: ClipItem,
                               historyLimit: Int?,
                               restored: [RestoredClip],
                               in context: ModelContext,
                               onEvicted: (([PersistentIdentifier]) -> Void)?) throws -> SaveResult {
        if let duplicate = try findDuplicate(of: newItem, in: context) {
            let isText = newItem.kind != .image && newItem.kind != .file
            let replacesRTF = isText && duplicate.rtfData != newItem.rtfData
            // 排在所有改动之前：写不下就报错，已有的那一条一个字段都不动
            if replacesRTF { try CopyoStore.ensureRoom(for: [newItem.rtfData], in: context) }
            duplicate.createdAt = Date()
            duplicate.sourceAppBundleID = newItem.sourceAppBundleID
            duplicate.sourceAppName = newItem.sourceAppName
            duplicate.sourceColorHex = newItem.sourceColorHex
            // 同一段文本这次可能带来不同的富文本表示（或不再有），同步最新的；
            // pinboard 不动，用户固定过的条目不会因为再复制一次而掉出 Pinboard
            if isText {
                if replacesRTF { duplicate.rtfData = newItem.rtfData }
                duplicate.kindRaw = newItem.kindRaw
            }
            // 扩展进程与 LSUIElement 应用的 autosave 都不可靠，一律显式保存
            try context.save()
            return .refreshed(duplicate)
        }

        try CopyoStore.ensureRoom(for: [newItem.rtfData, newItem.imageData], in: context)
        context.insert(newItem)
        try context.save()
        if let historyLimit, historyLimit > 0 {
            let evicted = try enforceHistoryLimit(historyLimit, restored: restored, in: context)
            if !evicted.isEmpty { onEvicted?(evicted) }
        }
        return .inserted(newItem)
    }

    private static func findDuplicate(of newItem: ClipItem, in context: ModelContext) throws -> ClipItem? {
        var descriptor = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = duplicateScanLimit
        let recent = try context.fetch(descriptor)

        switch newItem.kind {
        case .image:
            guard let hash = newItem.imageHash else { return nil }
            return recent.first { $0.kind == .image && $0.imageHash == hash }
        case .file:
            let paths = newItem.filePaths
            return recent.first { $0.kind == .file && $0.filePaths == paths }
        default:
            // 文本类之间互相去重：同一段文字这次带富文本、下次不带，仍然算同一条
            let text = newItem.plainText
            return recent.first { $0.kind != .image && $0.kind != .file && $0.plainText == text }
        }
    }
}

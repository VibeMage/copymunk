import Foundation
import SwiftData

/// 删掉的一条，撤销时照这些字段重建。
///
/// 删掉的对象不能再拿来用，撤销是按原字段插一条新的：`createdAt` 不变，排序后回到原位。
/// 给 `ClipItem` 加字段时这里也要跟着加，否则撤销回来的那条会缺一块（`RemovedClipTests` 会查）。
///
/// Mac 版的 `Copyo/Panel/DeletedClip.swift` 是同一件事的原始实现，暂时没有改成用这里。
public struct RemovedClip {
    private let createdAt: Date
    private let kindRaw: String
    private let plainText: String?
    private let rtfData: Data?
    private let imageData: Data?
    private let imageHash: String?
    private let filePaths: [String]
    private let sourceAppBundleID: String?
    private let sourceAppName: String?
    private let sourceColorHex: String?
    private let charCount: Int
    private let pinboardID: PersistentIdentifier?

    /// 必须在 `delete` 之前调用。
    /// - Parameter imageData: 调用方已经用别的 context 读出原图时传进来，省得图片数据挂在 `item` 上不放
    public init(_ item: ClipItem, imageData: Data? = nil) {
        createdAt = item.createdAt
        kindRaw = item.kindRaw
        plainText = item.plainText
        rtfData = item.rtfData.map(Self.copied)
        self.imageData = (imageData ?? item.imageData).map(Self.copied)
        imageHash = item.imageHash
        filePaths = item.filePaths
        sourceAppBundleID = item.sourceAppBundleID
        sourceAppName = item.sourceAppName
        sourceColorHex = item.sourceColorHex
        charCount = item.charCount
        pinboardID = item.pinboard?.persistentModelID
    }

    /// 大块数据在库外的文件里，读出来的 `Data` 可能只是指着那个文件，而删除会把文件一起删掉。
    /// 所以要真的抄一份
    private static func copied(_ data: Data) -> Data {
        data.withUnsafeBytes { Data($0) }
    }

    /// 原图或富文本的格式还没从 iCloud 下载下来就删了：手里的数据不全，重建出来会缺一块，不能给撤销。
    /// 只有带格式的才会存成富文本（见 `ClipClassifier`），所以格式是空的就是还没到
    public var isRestorable: Bool {
        switch ClipKind(rawValue: kindRaw) {
        case .image: imageData?.isEmpty == false
        case .richText: rtfData?.isEmpty == false
        default: true
        }
    }

    /// 整张图和富文本占的字节。文字按条算可以忽略
    private var byteCount: Int { (rtfData?.count ?? 0) + (imageData?.count ?? 0) }

    /// 连着删很多张大图，手里留的原图会越积越多，内存不够时整个 App 会被系统结束。
    /// 所以总大小有上限，超出后先放掉最早删的。最后删的那条不管多大都留着：它本来就已经在内存里了
    /// - Parameter clips: 按删除的先后排
    public static func latest(_ clips: [RemovedClip], within bytes: Int = 100_000_000) -> [RemovedClip] {
        var total = 0
        let kept = clips.reversed().prefix { clip in
            total += clip.byteCount
            return total <= bytes
        }
        return clips.suffix(max(1, kept.count))
    }

    /// 全部重建并落盘，一次保存：要么都回来，要么都没有。原来所在的 Pinboard 已经不在了的，回到历史里。
    ///
    /// 不走 `ClipSaver`：那边会去重、改时间、按上限清理，找回来的就不是原来那条了。
    /// - Throws: 没存成。空间不足时在动手之前就抛；存盘失败时插进去的还留在 `context` 里，**调用方要负责撤掉**
    @discardableResult
    public static func restore(_ clips: [RemovedClip], into context: ModelContext) throws -> [ClipItem] {
        try CopyoStore.ensureRoom(for: clips.flatMap { [$0.rtfData, $0.imageData] }, in: context)
        // 从现有的板里找，不用 `model(for:)`：板已经删掉时它给的是失效对象，不是 nil
        let boards = try context.fetch(FetchDescriptor<Pinboard>())
        let items = clips.map { clip in
            let item = ClipItem(kind: .text,
                                plainText: clip.plainText,
                                rtfData: clip.rtfData,
                                imageData: clip.imageData,
                                filePaths: clip.filePaths,
                                sourceAppBundleID: clip.sourceAppBundleID,
                                sourceAppName: clip.sourceAppName,
                                sourceColorHex: clip.sourceColorHex)
            item.createdAt = clip.createdAt
            item.kindRaw = clip.kindRaw
            item.imageHash = clip.imageHash
            item.charCount = clip.charCount
            context.insert(item)
            item.pinboard = clip.pinboardID.flatMap { id in boards.first { $0.persistentModelID == id } }
            return item
        }
        try context.save()
        return items
    }
}

/// 撤销删除找回来的一条，和找回的时刻。清历史上限时用，见 `ClipSaver.overflowCount`
///
/// 故意不做成以标识符为键的字典：`PersistentIdentifier` 存出去再解码回来，`==` 相等但 `hashValue` 变了，
/// 在 Dictionary / Set 里查不到（macOS 27 实测），只能逐个比。条数很少，慢不了
public struct RestoredClip {
    public let id: PersistentIdentifier
    public let date: Date

    public init(id: PersistentIdentifier, date: Date) {
        self.id = id
        self.date = date
    }
}

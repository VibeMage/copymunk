import CopyoCore
import Foundation
import SwiftData

/// 面板里删掉的一张卡，⌘Z 撤销时照这些字段重建（design-spec 4.1.6 末段）。
/// 删掉的对象不能再拿来用，撤销是按原字段插一条新的：createdAt 不变，排序后回到原位。
struct DeletedClip {
    let createdAt: Date
    let kind: ClipKind
    let plainText: String?
    let rtfData: Data?
    let imageData: Data?
    let imageHash: String?
    let filePaths: [String]
    let sourceAppBundleID: String?
    let sourceAppName: String?
    let sourceColorHex: String?
    let pinboardID: PersistentIdentifier?
    /// 删掉时它在轨道里的位置；撤销后当前卡回到这里
    let index: Int

    @MainActor
    init(_ item: ClipItem, index: Int) {
        createdAt = item.createdAt
        kind = item.kind
        plainText = item.plainText
        rtfData = item.rtfData
        imageData = item.imageData
        imageHash = item.imageHash
        filePaths = item.filePaths
        sourceAppBundleID = item.sourceAppBundleID
        sourceAppName = item.sourceAppName
        sourceColorHex = item.sourceColorHex
        pinboardID = item.pinboard?.persistentModelID
        self.index = index
    }

    /// 重建并落盘。它原来所在的 Pinboard 若在这期间被删了，就回到历史里、不再固定
    @MainActor
    func restore(into context: ModelContext) {
        let item = ClipItem(kind: kind,
                            plainText: plainText,
                            rtfData: rtfData,
                            imageData: imageData,
                            filePaths: filePaths,
                            sourceAppBundleID: sourceAppBundleID,
                            sourceAppName: sourceAppName,
                            sourceColorHex: sourceColorHex)
        item.createdAt = createdAt
        item.imageHash = imageHash
        if let pinboardID {
            item.pinboard = (try? context.fetch(FetchDescriptor<Pinboard>()))?.first { $0.persistentModelID == pinboardID }
        }
        context.insert(item)
        try? context.save()
    }
}

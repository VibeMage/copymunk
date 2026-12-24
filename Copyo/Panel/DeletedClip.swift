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
    var sourceColorHex: String?
    var pinboardID: PersistentIdentifier?
    /// 从 Pinboard 里放出来的时间（PinReleases）。重建的是新的一条，要替它续上
    let releasedAt: Date?
    /// 删的时候它还没存进库（HistoryStore.held）
    var wasHeld = false

    @MainActor
    init(_ item: ClipItem) {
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
        releasedAt = PinReleases.date(for: item)
    }

    /// 照原样重建，还没进库
    func makeItem() -> ClipItem {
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
        return item
    }
}

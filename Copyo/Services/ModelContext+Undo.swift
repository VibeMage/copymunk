import CopyoCore
import Foundation
import SwiftData

extension ModelContext {
    /// 保存失败之后把没存进去的改动全部撤掉，界面跟着变回库里的样子。
    ///
    /// 光调 `rollback()` 不够（iPhone 版实测，这里与它是同一份做法）：它只是丢掉「有待保存的改动」这件事，对象上已经改过的值
    /// 原样留着，卡片会一直停在「已固定」「新名字」上。所以另开一个 context 读出库里真正存着的值，
    /// 逐个写回来；写回走的是属性 setter，正画着它的视图也就收到了通知。
    ///
    /// 写回的旧值也算「待保存的改动」，不能就这么留着：别的设备随后改了同一条，下一次存盘会拿旧值把它盖掉。
    /// 所以当场再存一次。存成了，待保存的就没有了；又没存成也不要紧，对象的底稿这时已经是旧值，
    /// 再 `rollback()` 只会停在旧值上，同样什么都不剩。
    ///
    /// - Returns: 撤没撤干净。磁盘一点不剩时连读库也报错，下面说的那次取数就没做成：`hasChanges` 是 false，
    ///   看着很干净，下一次存盘却会把刚说过「没存成」的改动一起写进去。返回 false 时，下次动库之前必须先读成一次
    @MainActor
    func undoUnsavedChanges() -> Bool {
        let changed = changedModelsArray
        insertedModelsArray.forEach { delete($0) }
        processPendingChanges()
        rollback()
        // 必须先取一次数再往下走：撤掉的插入和删除要到下次取数才真正作废，不取就存，
        // 刚说过「没存成」的删除会真的删下去；`@Query` 也是这时才知道，不取的话列表里会留着一张
        // 库里没有的卡片。取什么不要紧，各取一条就够。取数失败的话，后面就不能再存
        var item = FetchDescriptor<ClipItem>()
        item.fetchLimit = 1
        var board = FetchDescriptor<Pinboard>()
        board.fetchLimit = 1
        var settled = (try? fetch(item)) != nil && (try? fetch(board)) != nil
        let stored = ModelContext(container)
        var restoredRTF: [Data?] = []
        for model in changed {
            let id = model.persistentModelID
            if let item = model as? ClipItem {
                var descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.persistentModelID == id })
                descriptor.fetchLimit = 1
                guard let found = try? stored.fetch(descriptor) else {
                    settled = false
                    continue
                }
                guard let saved = found.first else { continue }
                item.pinboard = saved.pinboard.flatMap { self.model(for: $0.persistentModelID) as? Pinboard }
                item.createdAt = saved.createdAt
                item.kindRaw = saved.kindRaw
                if item.rtfData != saved.rtfData {
                    item.rtfData = saved.rtfData
                    restoredRTF.append(saved.rtfData)
                }
                item.sourceAppBundleID = saved.sourceAppBundleID
                item.sourceAppName = saved.sourceAppName
                item.sourceColorHex = saved.sourceColorHex
            } else if let board = model as? Pinboard {
                var descriptor = FetchDescriptor<Pinboard>(predicate: #Predicate { $0.persistentModelID == id })
                descriptor.fetchLimit = 1
                guard let found = try? stored.fetch(descriptor) else {
                    settled = false
                    continue
                }
                guard let saved = found.first else { continue }
                board.name = saved.name
                board.iconName = saved.iconName
                board.colorHex = saved.colorHex
            }
        }
        // 写不下大块富文本时再存就是闪退（见 `CopyoStore.ensureRoom`），只能留着旧值待下次一起存。
        // 很难走到：`HistoryStore` 在改动之前已经确认过写得下，要在那之后、这里之前磁盘才被别的东西写满
        guard (try? CopyoStore.ensureRoom(for: restoredRTF, in: self)) != nil else { return settled }
        do {
            guard settled else {
                rollback()
                return false
            }
            try save()
            return true
        } catch {
            rollback()
            return false
        }
    }
}

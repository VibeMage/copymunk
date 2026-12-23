import CopyoCore
import Foundation
import SwiftData

extension ModelContext {
    /// 保存失败之后把没存进去的改动全部撤掉，界面跟着变回库里的样子。
    ///
    /// 光调 `rollback()` 不够（26.4 模拟器实测）：它只是丢掉「有待保存的改动」这件事，对象上已经改过的值
    /// 原样留着，卡片会一直停在「已固定」「新名字」上。所以另开一个 context 读出库里真正存着的值，
    /// 逐个写回来；写回走的是属性 setter，正画着它的视图也就收到了通知。
    ///
    /// 写回之后**不能**再撤一次：保存失败时那份改过的值已经被当成新的底稿，再撤就又退回到它。
    /// 留下的「待保存改动」与库里一模一样，之后随哪次保存写下去都不改变任何东西。
    @MainActor
    func undoUnsavedChanges() {
        let changed = changedModelsArray
        insertedModelsArray.forEach { delete($0) }
        processPendingChanges()
        rollback()
        // 撤掉的插入要等这个 context 下次取数，`@Query` 才会知道；不取的话列表里会一直留着
        // 一张库里没有的卡片（26.4 模拟器实测）。取什么不要紧，各取一条就够
        defer {
            var item = FetchDescriptor<ClipItem>()
            item.fetchLimit = 1
            _ = try? fetch(item)
            var board = FetchDescriptor<Pinboard>()
            board.fetchLimit = 1
            _ = try? fetch(board)
        }
        guard !changed.isEmpty else { return }
        let stored = ModelContext(container)
        for model in changed {
            let id = model.persistentModelID
            if let item = model as? ClipItem {
                var descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.persistentModelID == id })
                descriptor.fetchLimit = 1
                guard let saved = try? stored.fetch(descriptor).first else { continue }
                item.pinboard = saved.pinboard.flatMap { self.model(for: $0.persistentModelID) as? Pinboard }
                item.createdAt = saved.createdAt
                item.kindRaw = saved.kindRaw
                item.rtfData = saved.rtfData
                item.sourceAppBundleID = saved.sourceAppBundleID
                item.sourceAppName = saved.sourceAppName
                item.sourceColorHex = saved.sourceColorHex
            } else if let board = model as? Pinboard {
                var descriptor = FetchDescriptor<Pinboard>(predicate: #Predicate { $0.persistentModelID == id })
                descriptor.fetchLimit = 1
                guard let saved = try? stored.fetch(descriptor).first else { continue }
                board.name = saved.name
                board.iconName = saved.iconName
                board.colorHex = saved.colorHex
            }
        }
    }
}

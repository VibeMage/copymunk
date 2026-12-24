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
    /// 写回的旧值也算「待保存的改动」，不能就这么留着：别的设备随后改了同一条，下一次存盘会拿旧值把它盖掉。
    /// 所以当场再存一次。存成了，待保存的就没有了；又没存成就再 `rollback()`，
    /// 对象的底稿这时已经是旧值，只会停在旧值上。
    ///
    /// 磁盘一点空间都不剩时连取数都会失败，这时撤不干净，`hasChanges` 却可能已经是 false：
    /// 刚说过「没存成」的清空，会在下一次存成时真的清掉。所以没撤干净就记下来，
    /// 由 `prepareToSave()` 在下一次改动之前接着撤。
    @MainActor
    func undoUnsavedChanges() {
        // 上一次没撤干净的也还得管
        let changed = changedModelsArray + (UnfinishedUndo.current(in: self)?.changed ?? [])
        insertedModelsArray.forEach { delete($0) }
        processPendingChanges()
        rollback()
        finishUndo(of: changed)
    }

    /// 主 App 每次往库里写之前都要先过这一关，而且要排在读写任何对象之前。抛错就等于没存成，什么都别动。
    @MainActor
    func prepareToSave() throws {
        try CopyoStore.ensureNotFull(for: self)
        guard let unfinished = UnfinishedUndo.current(in: self) else { return }
        guard finishUndo(of: unfinished.changed) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 返回撤干净了没有，没有就记着
    @MainActor @discardableResult
    private func finishUndo(of changed: [any PersistentModel]) -> Bool {
        let finished = settleUndo(of: changed)
        UnfinishedUndo.last = finished ? nil : UnfinishedUndo(context: self, changed: changed)
        // 没作废的插入会让 `hasChanges` 一直是 true，自动保存不经过 `prepareToSave()` 就会把它存进去
        autosaveEnabled = finished
        return finished
    }

    @MainActor
    private func settleUndo(of changed: [any PersistentModel]) -> Bool {
        // 必须先取一次数再往下走：撤掉的插入和删除要到下次取数才真正作废，不取就存，
        // 刚说过「没存成」的删除会真的删下去；`@Query` 也是这时才知道，不取的话列表里会留着一张
        // 库里没有的卡片。取什么不要紧，各取一条就够。取数失败的话，后面就不能再存，
        // 也不能往下读字段
        var item = FetchDescriptor<ClipItem>()
        item.fetchLimit = 1
        var board = FetchDescriptor<Pinboard>()
        board.fetchLimit = 1
        guard (try? fetch(item)) != nil, (try? fetch(board)) != nil else { return false }
        var settled = true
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
        // 很难走到：`ClipSaver` 在改动之前已经确认过写得下，要在那之后、这里之前磁盘才被别的东西写满
        guard (try? CopyoStore.ensureRoom(for: restoredRTF, in: self)) != nil else { return false }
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

/// 没撤干净的那一次。主上下文同时只有一个，换了新库（`AppModel.adopt`）旧的就不用管了
@MainActor
private struct UnfinishedUndo {
    static var last: UnfinishedUndo?

    weak var context: ModelContext?
    /// 界面上还停在没存成的样子，要写回旧值的那些
    let changed: [any PersistentModel]

    static func current(in context: ModelContext) -> UnfinishedUndo? {
        last?.context === context ? last : nil
    }
}

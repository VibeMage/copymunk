import AppKit
import CopyoCore
import SwiftData

/// 历史上限：该清哪些，以及在设置里把上限改小时先问一声。
/// 问的时候报的条数和真正删掉的出自同一处（`overflow`），复制时的自动清理走的也是它。
@MainActor
enum HistoryLimit {
    /// 只在用户主动选过时才有值。不要给它注册默认值，也不要绕过 `current` 直接读：
    /// 没选过时读出来是 0，会被当成「无限制」
    static let key = "historyLimit"

    /// 实际生效的上限，0 = 无限制。规则与 iPhone 版同一份（HistoryRetention）：
    /// 没选过、又用过 iCloud 同步的不裁，这台 Mac 的删除会传出去，把手机上多出来的一起删掉
    static var current: Int { effective(chosen: UserDefaults.standard.object(forKey: key) as? Int) }

    static func effective(chosen: Int?) -> Int {
        HistoryRetention.limit(chosen: chosen, everMirrored: DataEraser.hasEverMirrored)
    }

    /// 这台 Mac 上的删除会不会传到别的设备。只看这次会话挂没挂镜像不够：
    /// 刚打开 iCloud、还没重启时，这次的删除会在重启后补传
    static var deletionsReachOtherDevices: Bool {
        AppDelegate.shared?.cloudKitActive == true
            || (SyncMode.current == .icloud && CloudSyncStatus.hasCloudKitEntitlement)
    }

    /// 上限为 `limit` 时该清掉的条目。只算未固定的，固定内容不占历史配额；
    /// 从 Pinboard 里放出来的从那一刻重新算起，不会下一次复制就被清掉（HistoryTrimming）
    static func overflow(limit: Int, in context: ModelContext) throws -> [ClipItem] {
        // 0 = 无限制。不清就不用对账：对账要把整份历史的标识取一遍，几千条时每次复制都要多花几十毫秒
        guard limit > 0 else { return [] }
        PinReleases.reconcile(in: context)
        let unpinned = #Predicate<ClipItem> { $0.pinboard == nil }
        guard try context.count(FetchDescriptor<ClipItem>(predicate: unpinned)) > limit else { return [] }
        var descriptor = FetchDescriptor<ClipItem>(predicate: unpinned,
                                                   sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        guard PinReleases.isEmpty else {
            let items = try context.fetch(descriptor)
            return HistoryTrimming.overflow(limit: limit, entries: PinReleases.entries(for: items)).map { items[$0] }
        }
        descriptor.fetchOffset = limit
        return try context.fetch(descriptor)
    }

    /// 用户在设置里选了一个上限：现在就要删东西，或者改小之后会删到别的设备上的，先问（HistoryRetention.asksBeforeChanging），
    /// 点了头才写下新上限并立刻清理。其他情况直接生效。
    /// 取消、没删成时上限和历史都不变
    static func change(to limit: Int, in context: ModelContext) {
        guard limit != UserDefaults.standard.object(forKey: key) as? Int else { return }
        // 演示模式和历史打不开时，这里数的是内存里那份：数出来不用删，写下的上限却会在下次清掉真正的历史
        guard !MacDemoData.isEnabled else { return NSSound.beep() }
        if let app = AppDelegate.shared, app.storeUnavailable { return app.explainStoreUnavailable() }
        // 不管改大改小都先过这一关，再数。上次清空没成又没撤干净时，第一次数条数会把那些条目当成已删除，
        // 数出来是空的，就会不问直接写下新上限
        guard canSaveSetting() else { return }
        do {
            let items = try overflow(limit: limit, in: context)
            if HistoryRetention.asksBeforeChanging(to: limit, from: current, clipsToDelete: items.count,
                                                   deletionsReachOtherDevices: deletionsReachOtherDevices) {
                guard confirm(deleting: items.count) else { return }
                // 框开着的时候磁盘可能又满了
                try AppDelegate.shared?.history.checkReady()
            }
            if !items.isEmpty {
                // 只删问过的那些。确认框开着时又复制进来的，等下一次复制再按新上限清；
                // 这期间被别的设备删掉或固定住的跳过
                try AppDelegate.shared?.history.remove(items.filter { $0.modelContext != nil && $0.pinboard == nil })
            }
            UserDefaults.standard.set(limit, forKey: key)
        } catch {
            HistoryClearing.explainFailure(AppDelegate.shared?.history.failure(error) ?? error)
        }
    }

    /// 新上限、新的同步方式存不存得下，存不下就说明。设置和历史在同一块盘上，盘满时设置也写不进文件，而且不报错：
    /// 这次开着时读到的是新值，腾出空间也不会补写，下次打开又变回旧上限，第一次复制就把多出来的都删掉
    static func canSaveSetting() -> Bool {
        do {
            // 历史打不开时用的是内存库，看不出磁盘满没满，要去真正的库旁边试
            if let app = AppDelegate.shared, app.storeUnavailable, let url = app.storeURL, CopyoStore.isStorageFull(at: url) {
                throw HistoryStore.SaveFailure(isStorageFull: true)
            }
            try AppDelegate.shared?.history.checkReady()
            return true
        } catch {
            HistoryClearing.explainFailure(error, title: String(localized: "Couldn’t save"))
            return false
        }
    }

    /// 选过上限（不是「无限制」）的 Mac 打开 iCloud 同步之后，下一次复制就会按这个上限清，
    /// 其他设备上更早的内容也跟着没了。所以在设置里切到 iCloud 之前先问一次。
    /// 这份构建没有 iCloud 权限时反正传不出去，不问
    static var needsConfirmationForICloud: Bool { chosenCap != nil && CloudSyncStatus.hasCloudKitEntitlement }

    private static var chosenCap: Int? {
        (UserDefaults.standard.object(forKey: key) as? Int).flatMap { $0 > 0 ? $0 : nil }
    }

    /// 返回 false 就是取消或者没存下，同步方式和上限都不要动。选「保留全部内容」时这台 Mac 的上限改成「无限制」
    static func confirmTurningOnICloud() -> Bool {
        guard let cap = chosenCap else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete older clips from your other devices too?")
        alert.informativeText = [
            String(localized: "This Mac keeps only the newest \(cap) clips. Once iCloud Sync is on, older ones will also be deleted from your other devices. Pinned clips are kept. This can’t be undone."),
            String(localized: "If you choose Keep Everything, this Mac’s limit changes to Unlimited."),
        ].joinedSentences()
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Keep Everything"))
        alert.addButton(withTitle: String(localized: "Use This Limit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick(cancelAt: 2)
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // 上限没存下就不能接着换：下次打开时 iCloud 开着、上限还是旧的，会把别的设备上的也删掉
            guard canSaveSetting() else { return false }
            UserDefaults.standard.set(0, forKey: key)
            return true
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    /// - Parameter count: 现在就要删几条。0 = 这台 Mac 上还没有要删的，但其他设备上更早的内容会按新上限删
    private static func confirm(deleting count: Int) -> Bool {
        var parts = [count > 0
            ? String(localized: "Your history is over the new limit. Pinned clips are kept. This can’t be undone.")
            : String(localized: "When the limit is exceeded, the oldest unpinned entries are removed automatically. Anything pinned to a Pinboard is unaffected.")]
        if deletionsReachOtherDevices {
            parts.append(String(localized: "iCloud Sync is on, so they will be deleted from your other devices too."))
            parts.append(String(localized: "This includes older clips that are still downloading from iCloud."))
        }
        let alert = NSAlert()
        alert.messageText = count > 0
            ? String(localized: "Delete the oldest \(count) clips?")
            : String(localized: "Delete older clips from your other devices too?")
        alert.informativeText = parts.joinedSentences()
        alert.alertStyle = .warning
        alert.addButton(withTitle: count > 0 ? String(localized: "Delete") : String(localized: "Use This Limit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick()
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

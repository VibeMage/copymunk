import AppKit

/// 「清空历史」的删除逻辑，菜单栏的 `NSAlert` 与设置 · 历史页的 `.confirmationDialog` 共用这一份。
///
/// 两个入口的确认框保留各自的原生形态（第八节第 21 条），但删什么、删完清不清缩略图缓存、没删成怎么说
/// 只能有一处说了算（7.5.15）：此前两份各写一遍，设置页那份在 fetch 失败时连缓存都不清，
/// 已经悄悄分叉过一次。
@MainActor
enum HistoryClearing {
    /// 删掉所有没固定到 Pinboard 的条目。已固定的条目与 Pinboard 本身都保留——
    /// 要连它们一起删走「删除所有数据」。
    static func clearUnpinned() {
        guard let history = AppDelegate.shared?.history else { return }
        do {
            try history.clearUnpinned()
        } catch {
            return explainFailure(error)
        }
        // 条目删了，缩略图就不该还留在内存里
        ThumbnailCache.removeAll()
    }

    /// 没做成，说清楚为什么。默认的标题说的是没删掉（清空、改小上限时问过了却没删成），「删除所有数据」在 AppDelegate 里自己弹，标题是同一句；
    /// 改上限时还没删就发现存不下的，由调用方给另一句
    static func explainFailure(_ error: Error?,
                               title: String = String(localized: "Copymunk could not delete your clipboard history.")) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = failureReason(error)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    static func failureReason(_ error: Error?) -> String {
        (error as? HistoryStore.SaveFailure)?.isStorageFull == true
            ? StoreTrouble.storageFull
            : String(localized: "Nothing was deleted. Try again, and if it keeps failing, quit Copymunk from the menu bar icon and open it again.")
    }
}

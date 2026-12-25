import AppKit
import CopyoCore

/// 历史为什么打不开。面板和设置页开着的时候原因也会变，所以要能被 SwiftUI 观察到
@MainActor @Observable
final class StoreTrouble {
    /// 空间不足时好好的历史也打不开：该让用户腾空间，不能给「备份并重新开始」
    fileprivate(set) var isStorageFull = false

    /// 面板和设置页里「打不开你的历史」下面的那一句
    var explanation: String {
        isStorageFull ? Self.storageFull : String(localized: "New clips won’t be saved until this is fixed.")
    }

    static var storageFull: String {
        String(localized: "This Mac is out of storage. Free up some space, then try again.")
    }
}

/// 历史打不开时对用户说什么、能做什么。只有「重试」和「备份并重新开始」两条路，
/// 都不删除任何东西；标题、说明和两个按钮的字句与 iPhone 版一致。
extension AppDelegate {
    /// 刚才没打开历史：看看是不是因为空间不足
    func checkStorage() {
        // 第一次运行就没有空间：连放历史的文件夹都建不出来，那就看它的上一级
        let url = storeURL ?? URL.applicationSupportDirectory.appendingPathComponent(CopyoStore.storeName)
        storeTrouble.isStorageFull = CopyoStore.isStorageFull(at: url)
    }

    /// 启动时发现打不开，以及用户这时去清空、删除历史，都落到这里。
    /// - Parameter retried: 刚重试过仍然打不开：不再给「重试」，免得同一个框没完没了（面板里那个一直在）。
    ///   空间不足时照样给：用户多半会让框开着，去访达里腾出空间再回来点
    func explainStoreUnavailable(retried: Bool = false) {
        rememberAppBehind()
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Can’t open your history")
        alert.informativeText = [
            String(localized: "New clips won’t be saved until this is fixed."),
            storeTrouble.isStorageFull ? StoreTrouble.storageFull : String(localized: "The history file has not been deleted, and syncing is paused. If trying again doesn’t help, you can move the file to a backup folder and start a new history."),
        ].joinedSentences()
        var actions: [() -> Void] = []
        func add(_ title: String, _ action: @escaping () -> Void) {
            alert.addButton(withTitle: title)
            actions.append(action)
        }
        if !retried || storeTrouble.isStorageFull {
            add(String(localized: "Try Again")) { self.retryStore() }
        }
        add(String(localized: "Not Now")) { self.returnToAppBehind() }
        // 回车留给「重试」（刚重试过就没有默认按钮），两样都不会动到历史
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        if storeURL != nil, !storeTrouble.isStorageFull {
            add(String(localized: "Back Up and Start Over")) { self.backUpAndStartOver() }
        }
        NSApp.activate(ignoringOtherApps: true)
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if actions.indices.contains(index) { actions[index]() }
    }

    func retryStore() {
        rememberAppBehind()
        if reopenStore() {
            // 打不开时欠着的那句，现在能说了
            if !announceEraseIfOwed() { panelController.show(returningTo: appBehind) }
        } else {
            explainStoreUnavailable(retried: true)
        }
    }

    func backUpAndStartOver() {
        guard let storeURL else { return }
        rememberAppBehind()
        let confirm = NSAlert()
        confirm.messageText = String(localized: "Back up this history and start over?")
        confirm.informativeText = String(localized: "Copymunk moves the history file and its images to a backup folder, then creates a new history. Nothing is deleted, but Copymunk won’t show what is in the backup.")
        confirm.addButton(withTitle: String(localized: "Back Up and Start Over"))
        confirm.addButton(withTitle: String(localized: "Cancel"))
        confirm.requireClick()
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return returnToAppBehind() }
        // 确认框开着的时候可能已经能打开了（比如磁盘刚腾出空间），那就不要把好好的历史移走
        if reopenStore() {
            if !announceEraseIfOwed() { panelController.show(returningTo: appBehind) }
            return
        }
        // 也可能这时才写满：同样什么都不能换
        if storeTrouble.isStorageFull { return explainStoreUnavailable() }

        // 换标识要赶在换库之前：新库一打开就会跑一轮同步。中途进程没了也不会用空历史盖掉旧快照
        let snapshotID = SyncService.startNewSnapshotFile()
        let backup: URL
        do {
            backup = try CopyoStore.startOver(at: storeURL) {
                if !reopenStore() { throw CocoaError(.fileReadUnknown) }
            }
        } catch CopyoStore.StartOverError.leftInBackup(let backup, _) {
            // 旧历史不在原处了，原处是一份还没打开的新库：标识不能换回去
            return explainLeftInBackup(backup)
        } catch {
            SyncService.resumeSnapshotFile(snapshotID)
            // 新历史建不出来多半是空间不足
            checkStorage()
            if storeTrouble.isStorageFull { return explainStoreUnavailable() }
            let failed = NSAlert()
            failed.alertStyle = .critical
            failed.messageText = String(localized: "Copymunk could not back up your history.")
            failed.informativeText = String(localized: "Nothing was deleted. Try again, and if it keeps failing, quit Copymunk from the menu bar icon and open it again.")
            NSApp.activate(ignoringOtherApps: true)
            failed.runModal()
            return returnToAppBehind()
        }

        let done = NSAlert()
        done.messageText = String(localized: "Your old history was backed up")
        done.informativeText = Self.displayPath(backup)
        if !offerToShow(backup, with: done) {
            panelController.show(returningTo: appBehind)
        }
    }

    /// 新历史打不开，旧的也没能换回来。必须说清楚它在哪，不然用户会以为历史没了
    private func explainLeftInBackup(_ backup: URL) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Couldn’t start over")
        alert.informativeText = String(localized: "Your old history was moved to a backup on this Mac and couldn’t be moved back. It hasn’t been deleted.")
            + "\n\n" + Self.displayPath(backup)
        if !offerToShow(backup, with: alert) {
            returnToAppBehind()
        }
    }

    /// 弹出带「在访达中显示」的框，返回用户是不是选了它
    private func offerToShow(_ backup: URL, with alert: NSAlert) -> Bool {
        alert.addButton(withTitle: String(localized: "Got It"))
        alert.addButton(withTitle: String(localized: "Show in Finder"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([backup])
        return true
    }

    private static func displayPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    /// 记下弹框之前用户在用的 App。几个框会接连弹出，后面几个弹出时前台已经是 Copymunk，不能覆盖掉第一次记的
    func rememberAppBehind() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            appBehind = front
        } else if panelController.isVisible {
            // 从面板里点的：前台是 Copymunk，面板自己记着之前那个
            appBehind = panelController.previousApp
        }
    }

    /// 走完了又没有窗口留下时，把焦点还回去，否则用户要再点一下原来的 App 才能打字
    func returnToAppBehind() {
        // 设置窗口开着：焦点该留在它上面
        guard !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) else { return }
        appBehind?.activate(options: [])
    }
}

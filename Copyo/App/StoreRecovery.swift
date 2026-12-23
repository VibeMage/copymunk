import AppKit
import CopyoCore

/// 历史打不开时对用户说什么、能做什么。只有「重试」和「备份并重新开始」两条路，
/// 都不删除任何东西；标题、说明和两个按钮的字句与 iPhone 版一致。
extension AppDelegate {
    /// 启动时发现打不开，以及用户这时去清空、删除历史，都落到这里。
    /// - Parameter retried: 刚重试过仍然打不开：不再给「重试」，免得同一个框没完没了（面板里那个一直在）
    func explainStoreUnavailable(retried: Bool = false) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Can’t open your history")
        alert.informativeText = [
            String(localized: "New clips won’t be saved until this is fixed."),
            String(localized: "The history file has not been deleted, and syncing is paused. If trying again doesn’t help, you can move the file to a backup folder and start a new history."),
        ].joined(separator: " ")
        var actions: [() -> Void] = []
        func add(_ title: String, _ action: @escaping () -> Void) {
            alert.addButton(withTitle: title)
            actions.append(action)
        }
        if !retried {
            add(String(localized: "Try Again")) { self.retryStore() }
        }
        add(String(localized: "Not Now")) {}
        // 回车留给「重试」（刚重试过就没有默认按钮），两样都不会动到历史
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        if storeURL != nil {
            add(String(localized: "Back Up and Start Over")) { self.backUpAndStartOver() }
        }
        NSApp.activate(ignoringOtherApps: true)
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if actions.indices.contains(index) { actions[index]() }
    }

    func retryStore() {
        if reopenStore() {
            panelController.show()
        } else {
            explainStoreUnavailable(retried: true)
        }
    }

    func backUpAndStartOver() {
        guard let storeURL else { return }
        let confirm = NSAlert()
        confirm.messageText = String(localized: "Back up this history and start over?")
        confirm.informativeText = String(localized: "Copymunk moves the history file and its images to a backup folder, then creates a new history. Nothing is deleted, but Copymunk won’t show what is in the backup.")
        confirm.addButton(withTitle: String(localized: "Back Up and Start Over"))
        confirm.addButton(withTitle: String(localized: "Cancel"))
        confirm.requireClick()
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        // 确认框开着的时候可能已经能打开了（比如磁盘刚腾出空间），那就不要把好好的历史移走
        if reopenStore() { return panelController.show() }

        let backup: URL
        do {
            backup = try CopyoStore.setAsideStore(at: storeURL)
        } catch {
            let failed = NSAlert()
            failed.alertStyle = .critical
            failed.messageText = String(localized: "Copymunk could not back up your history.")
            failed.informativeText = String(localized: "Nothing was deleted. Try again, and if it keeps failing, quit Copymunk from the menu bar icon and open it again.")
            NSApp.activate(ignoringOtherApps: true)
            failed.runModal()
            return
        }
        SyncService.startNewSnapshotFile()
        let reopened = reopenStore()

        let done = NSAlert()
        done.messageText = String(localized: "Your old history was backed up")
        done.informativeText = (backup.path as NSString).abbreviatingWithTildeInPath
        done.addButton(withTitle: String(localized: "Got It"))
        done.addButton(withTitle: String(localized: "Show in Finder"))
        NSApp.activate(ignoringOtherApps: true)
        if done.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([backup])
        }
        if reopened {
            panelController.show()
        } else {
            explainStoreUnavailable(retried: true)
        }
    }
}

import AppKit
import CopyoCore
import SwiftData
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) static var shared: AppDelegate?

    private(set) var container: ModelContainer!
    private(set) var history: HistoryStore!
    private(set) var monitor: ClipboardMonitor!
    private(set) var pasteService: PasteService!
    private(set) var panelController: PanelController!
    private(set) var syncService: SyncService!
    /// 本次启动的容器是不是真的挂上了 CloudKit 镜像。
    /// 设置页据此判断「改完同步方式还需不需要重启」——尤其是从 iCloud 切走的时候，
    /// 不重启的话这次会话仍然在往 iCloud 上传。
    private(set) var cloudKitActive = false
    /// 这次启动解析出来的数据库位置。defaultStoreURL() 会建目录、还会跑一次旧库搬迁，
    /// 不适合在「删除所有数据」的对话框里反复调用，所以启动时存下来。
    private(set) var storeURL: URL?
    let cloudSyncHealth = CloudSyncHealth()
    /// 这次启动清没清「删除所有数据」留下的库文件
    private var scrubOutcome = StoreScrub.Outcome.notNeeded
    /// 磁盘上的历史打不开，container 只是撑住界面的空内存库。这期间不记录、不同步，
    /// 面板、菜单栏和设置里凡是会动到历史的地方都改为说明这件事。演示模式不算
    private(set) var storeUnavailable = false
    /// 打不开是不是因为空间不足。每次重试没成都重新判断：原因可能已经变了
    let storeTrouble = StoreTrouble()
    /// 系统让不让读剪贴板。菜单栏、面板和设置都看它
    let clipboardAccess = ClipboardAccess()
    /// 确认框（历史打不开、清空历史、删除所有数据）是从哪个 App 上弹出来的，走完之后焦点还给它（见 rememberAppBehind）
    var appBehind: NSRunningApplication?
    private let hotkey = HotkeyManager()
    /// 当前保存的全局快捷键的注册结果（含冲突探测，见 HotkeyManager.register）。
    /// 启动时就冲突的话，设置 · 快捷键页据此亮警示
    private(set) var hotkeyStatus: HotkeyStatus = .active
    private var statusItem: NSStatusItem!
    private var settingsController: SettingsWindowController?
    private var legacyColorRewrite: DispatchWorkItem?
    private var cloudIndexRefresh: DispatchWorkItem?
    /// 上一次应用到状态项的可见性，见 updateStatusItemVisibility
    private var appliedStatusItemVisibility: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self

        // 历史上限不注册默认值：注册了就分不出「选了 500」和「没选过」（HistoryLimit.current）
        UserDefaults.standard.register(defaults: [
            "plainTextPaste": false,
        ])
        Preferences.registerDefaults()

        let demo = MacDemoData.isEnabled
        // 同步方式决定容器怎么建，必须在建库之前定下来（老配置的迁移也在这里发生）。
        // 演示模式不同步，也不去动真实偏好里的同步状态
        let syncMode = demo ? .off : SyncMode.migrateIfNeeded()
        if !demo {
            // 迁移之后立刻记「这份库镜像过 CloudKit」。「删除所有数据」靠它判断能不能删
            // 库文件——删掉的同时也会删掉服务器变更令牌，而云端那份还在。
            DataEraser.markMirroredIfNeeded()
            // 上一次启动留下的 iCloud 错误到此为止，这一轮的真实结果在下面重新记录；
            // 不清的话用户换回 iCloud 时会看到一条早就修好的旧错误
            CloudSyncStatus.clearErrors()
            cloudSyncHealth.start()
        }

        do {
            // -demoData：内存容器 + 设计稿样例，绝不碰真实数据库（design-spec 7.5.13）
            container = demo ? Self.makeInMemoryContainer() : try openStore(syncMode: syncMode)
        } catch {
            // 数据库打不开：用一个空的内存库撑住界面，但不记录、不同步，并且明说（见 storeUnavailable）。
            // 照常运行的话，新复制的内容退出就丢，空库还会盖掉同步文件夹里能用来恢复的那份快照
            container = Self.makeInMemoryContainer()
            storeUnavailable = true
            checkStorage()
        }
        if demo {
            MacDemoData.populate(into: container.mainContext)
        }
        startServices()

        setupStatusItem()
        MainMenu.install()
        // 设置 · 通用里的「在菜单栏显示图标」随改随生效
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusItemVisibility() }
        }

        hotkey.onHotkey = { [weak self] in
            Task { @MainActor in
                self?.panelController.toggle()
            }
        }
        hotkeyStatus = hotkey.register(HotkeyConfig.load())

        // 自动化/截图辅助：-forceDark / -forceLight 强制深色 / 浅色外观；-showSettings 直接打开设置窗口；
        // -showPanel 启动即拉起面板（拍商店截图时用，省得去模拟 ⇧⌘V——
        // 全局快捷键走 Carbon，模拟按键要给控制方开辅助功能权限）
        if ProcessInfo.processInfo.arguments.contains("-forceDark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        } else if ProcessInfo.processInfo.arguments.contains("-forceLight") {
            NSApp.appearance = NSAppearance(named: .aqua)
        }
        if ProcessInfo.processInfo.arguments.contains("-showSettings") {
            openSettings()
        }
        if ProcessInfo.processInfo.arguments.contains("-showPanel") {
            panelController.show()
        }
#if DEBUG
        DebugSnapshot.runIfRequested()
#endif

        if storeUnavailable {
            explainStoreUnavailable()
        }

        // 首次启动：LSUIElement 应用没有窗口也没有 Dock 图标，
        // 不主动引导的话用户根本不知道快捷键的存在（演示模式不弹，也不置真实的完成标记）
        if !demo && !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
            showWelcome()
        }

        // 「删除所有数据」会让应用自己退出再起来。LSUIElement 没有 Dock 图标也没有窗口，
        // 不给一句交代的话用户只看到菜单栏图标消失又出现，会以为崩了、然后再按一次。
        // 每次删除最多说一次，说哪句看清库的结果（见 ScrubRequest.Notice）：历史里已经有新内容时不能说都删了
        if !demo { announceEraseIfOwed() }
    }

    /// - Returns: 用户是不是点了「在访达中显示」。那时焦点归访达
    @discardableResult
    func announceEraseIfOwed() -> Bool {
        guard let notice = DataEraser.scrubRequest.takeNotice(after: scrubOutcome, historyOpened: !storeUnavailable) else { return false }
        let finishesLater = String(localized: "Quit Copymunk from the menu bar icon and open it again — it finishes clearing the database file on the next launch.")
        let done = NSAlert()
        var details: [String?] = []
        var nothingLeft = true
        switch notice {
        case .everythingDeleted:
            done.messageText = String(localized: "Everything on this Mac was deleted.")
        case .everythingDeletedFileRemains:
            done.messageText = String(localized: "Everything on this Mac was deleted.")
            details = [finishesLater]
        case .newerClipsKept:
            done.messageText = String(localized: "Copymunk finished clearing the database file. Clips you saved after deleting are kept.")
            nothingLeft = false
        case .leftoversRemain:
            done.messageText = String(localized: "Copymunk couldn’t finish clearing the database file.")
            details = [String(localized: "Clips you saved after deleting are all still here. Free up some space on this Mac, then quit Copymunk from the menu bar icon and open it again to finish.")]
            nothingLeft = false
        }
        // 重启之前同步文件夹删得怎么样，和不重启时当场说的是同一句
        details.append(Self.eraseNote(DataEraser.takeSyncFolderResult()))
        done.informativeText = details.compactMap { $0 }.joinedSentences()
        return runEraseResult(done, nothingElseLeft: nothingLeft)
    }

    // MARK: - 数据库与依赖它的服务

    /// 打开磁盘上的历史，打不开就抛错。启动时用一次；打不开时，「重试」和「备份并重新开始」再用
    private func openStore(syncMode: SyncMode) throws -> ModelContainer {
        let storeURL = try CopyoStore.defaultStoreURL()
        self.storeURL = storeURL
        // 「删除所有数据」的收尾：SQLite 不会把释放的页清零，行删掉了正文还能从文件里
        // 捞出来（实测 400 条擦除后还剩 83 条可读，-wal 里另有 240 条）。容器一建起来
        // 就没有关闭的 API，所以只能趁现在、在 makeContainer 之前把库文件整个删掉重建。
        // 重试打开历史时也会走到这里，那时没有要删的，不能盖掉启动时的结果
        let scrubbed = DataEraser.scrubIfRequested(storeAt: storeURL)
        if scrubbed != .notNeeded { scrubOutcome = scrubbed }
        // 没有 iCloud entitlement 时 SwiftData 照样能建出 CloudKit 容器，只是一个字节都传不出去，
        // 下面的 catch 永远抓不到，所以必须自己先判一次并把原因写给设置页。
        let wantsCloudKit = syncMode == .icloud && CloudSyncStatus.hasCloudKitEntitlement
        if syncMode == .icloud && !wantsCloudKit {
            CloudSyncStatus.record(containerError: String(localized: "This copy of Copymunk is not signed for iCloud sync."))
        }
        let opened: ModelContainer
        do {
            opened = try Self.makeReadableContainer(url: storeURL, cloudKit: wantsCloudKit)
            cloudKitActive = wantsCloudKit
            if wantsCloudKit {
                // 这份库被 CloudKit 镜像打开过。「删除所有数据」要靠它判断云端是不是
                // 有一份这次会话够不着的副本——够不着的时候既不能吹「一起删了」，
                // 也不能删库文件。
                UserDefaults.standard.set(true, forKey: DataEraser.everMirroredKey)
            }
        } catch where wantsCloudKit {
            // CloudKit 镜像建不起来（数据库结构不满足 CloudKit 要求、容器不可用等）：
            // 退回同一个文件的本地容器，历史一条不少，只是这次启动不同步；
            // 原因记下来给设置页显示，绝不能因此崩溃或落到内存库。
            CloudSyncStatus.record(containerError: error.localizedDescription)
            opened = try Self.makeReadableContainer(url: storeURL, cloudKit: false)
        }
        return opened
    }

    /// 建好容器，再真的读一次：文件头完好、里面的页坏了时容器照样建得出来，历史却一条都读不到。
    /// 读不出来就抛错。autoreleasepool 保证抛出去之前这个半开着的容器已经释放、文件已经关上，
    /// 接着才能把坏库移走
    private static func makeReadableContainer(url: URL, cloudKit: Bool) throws -> ModelContainer {
        try autoreleasepool {
            let container = try CopyoStore.makeContainer(url: url, cloudKit: cloudKit)
            try CopyoStore.checkReadable(container)
            return container
        }
    }

    /// 历史打不开之后再试一次。成功就把界面和服务整套换到真正的历史上，不用重启 App
    func reopenStore() -> Bool {
        // 说明框能叠着弹，后点的那个「重试」不能把正在用的库再清一遍，也不能再建一份容器
        guard storeUnavailable else { return true }
        CloudSyncStatus.clearErrors()
        guard let opened = try? openStore(syncMode: SyncMode.current) else {
            checkStorage()
            return false
        }
        panelController.hideImmediately()
        // 设置窗口拿着旧的内存库，下次打开时重建
        settingsController?.close()
        settingsController = nil
        container = opened
        storeUnavailable = false
        startServices()
        return true
    }

    private static func makeInMemoryContainer() -> ModelContainer {
        let schema = Schema(CopyoSchema.models)
        // cloudKitDatabase 必须显式 .none，理由同 CopyoStore.makeContainer：默认 .automatic 签了 entitlement 就镜像，
        // 内存库照样会从 iCloud 拉回真实历史（-demoData 搜得到上周的条目），演示数据和删改也会被推上去
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try! ModelContainer(for: schema, configurations: config)
    }

    /// 按当前的 container 建好依赖它的服务并开始工作。启动时一次，历史重新打开之后再一次
    private func startServices() {
        let demo = MacDemoData.isEnabled
        history = HistoryStore(context: container.mainContext)
        history.onChange = { [weak self] in self?.updateStatusItemAppearance() }
        monitor = ClipboardMonitor(history: history, access: clipboardAccess)
        pasteService = PasteService(monitor: monitor)
        panelController = PanelController(container: container, history: history, pasteService: pasteService)
        syncService = SyncService(context: container.mainContext)

        // -demoData 是拍截图用的内存库：不采集真实剪贴板、不同步，否则真实内容会混进截图、
        // 样例数据也可能被快照同步写到别的 Mac 上。历史打不开时同样都不做
        if !demo && !storeUnavailable {
            SourceColorMigration.runIfNeeded(context: container.mainContext, history: history)
            PinReleases.reconcile(in: container.mainContext)
            SourceColorBackfill.resume(history: history)
            monitor.start()
            syncService.updateActivation()
        }

        if demo {
            // 演示模式不改动本机的 APNs 注册状态
        } else if cloudKitActive {
            // CloudKit 的远程变更靠静默推送下发。Copyo 是常驻菜单栏的应用，
            // 一开就是好几天，不注册推送的话别的设备改了什么只有下次启动才看得到。
            // 按 Apple 文档（Syncing a Core Data store with CloudKit），下行数据由系统
            // 在后台完成，应用不需要把 didReceiveRemoteNotification 转发给容器。
            NSApplication.shared.registerForRemoteNotifications()
            cloudSyncHealth.accountMayHaveChanged()
            observeRemoteChangesForLegacyColors()
        } else {
            // 这次会话不镜像到 CloudKit，就不该继续挂着推送注册。隐私政策里把 iCloud
            // 那一段的推送写成「iCloud 方式专有」，不撤销的话那句话是假的。
            // 注意它只撤销本机的 APNs 注册：CloudKit 自己在私有数据库里建的
            // CKDatabaseSubscription 不受影响，Copyo 没有删除它的途径。
            NSApplication.shared.unregisterForRemoteNotifications()
        }
    }

    /// iCloud 导入一批会连着来好几次通知，攒一秒对一次账。这一秒里索引不算最新
    private func noteCloudChange() {
        history?.expectExternalChange()
        guard cloudIndexRefresh == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.cloudIndexRefresh = nil
            self?.history?.noteExternalChange()
        }
        cloudIndexRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// iCloud 镜像异步导入的行不经过启动时那次迁移：新加入的 Mac 迟到的历史、还在跑旧版本的设备
    /// 继续写出的行，都可能带着旧的烤死回退色（第八节第 30 条）。远端变更合并进来后去抖 2 秒再扫一遍。
    private func observeRemoteChangesForLegacyColors() {
        NotificationCenter.default.addObserver(forName: Notification.Name("NSPersistentStoreRemoteChangeNotification"),
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noteCloudChange()
                self?.legacyColorRewrite?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, let history else { return }
                    SourceColorMigration.rewriteLegacyRows(in: container.mainContext, history: history)
                }
                self?.legacyColorRewrite = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            }
        }
    }

    /// 推送注册失败：iCloud 同步本身还能用，只是变更要等下次启动才拉得下来，
    /// 记下来让设置页把这个降级说清楚。
    func application(_ application: NSApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        CloudSyncStatus.record(pushError: error.localizedDescription)
    }

    func application(_ application: NSApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        CloudSyncStatus.record(pushError: "")
    }

    // MARK: - 退出

    /// 菜单、⌘Q、几条重启自己的路、注销和关机最后都走 NSApp.terminate，都经过这里
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 确认框还开着时又来一次：等用户先答完。其实框开着时 AppKit 自己就会拒绝退出请求，到不了这里，
        // 所以这时注销、关机会被这个框挡住（已知，还没修）。不能靠改窗口的 preventsApplicationTerminationWhenModal 来放行：
        // ⌘Q 打开的框照样挡住，重启前打开的框再按一次 ⌘Q 会被当成同意退出，没存下的就丢了
        if isAskingToQuit { return Self.isSystemQuitting ? .terminateNow : .terminateCancel }
        return confirmLosingUnsaved() ? .terminateNow : .terminateCancel
    }

    private var isAskingToQuit = false
    /// 已经问过了、马上就要退出
    private var quitConfirmed = false
    /// 注销、关机时最多等用户这么久。系统自己等一个 App 大约一分钟，超过就会报它「中断了关机」
    private static let systemQuitPatience: TimeInterval = 15

    /// 注销、重启、关机发来的退出请求会写明原因，菜单和 ⌘Q 的没有
    private static var isSystemQuitting: Bool {
        NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
    }

    /// 还有没存下的就问一次。返回 true 是可以退出：都存下了，或者用户说不要了
    func confirmLosingUnsaved() -> Bool {
        guard !quitConfirmed, let history else { return true }
        monitor?.saveBeforeQuitting()
        history.retry()
        let count = history.countLostByQuitting
        guard count > 0 else { return true }

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "\(count) clips will be lost if you quit now")
        alert.informativeText = history.unsavedReason
        alert.addButton(withTitle: String(localized: "Quit Copymunk"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick()
        appBehind = nil
        rememberAppBehind()
        NSApp.activate(ignoringOtherApps: true)
        var countdown: Timer?
        if Self.isSystemQuitting {
            let timer = Timer(timeInterval: Self.systemQuitPatience, repeats: false) { _ in
                MainActor.assumeIsolated {
                    NSApp.stopModal(withCode: .abort)
                    // 模态循环处理完一个事件才会去看要不要停
                    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                        NSApp.postEvent(event, atStart: true)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            countdown = timer
        }
        isAskingToQuit = true
        // 到时间没人理也照常退出
        let quits = alert.runModal() != .alertSecondButtonReturn
        isAskingToQuit = false
        countdown?.invalidate()
        if !quits { returnToAppBehind() }
        return quits
    }

    /// 接下来要退出再打开自己：先问过没存下的，再派重启的子进程，否则取消了退出，子进程还在外面等着
    func prepareToRelaunch() -> Bool {
        guard confirmLosingUnsaved() else { return false }
        quitConfirmed = true
        return true
    }

    /// 入库要先等内容稳定下来（ClipboardMonitor.quietPeriod），图片还可能正在转码，刚复制完就退出的话那一条还没写。
    /// 平时 applicationShouldTerminate 里已经存过一遍，这里补上问话期间又复制的。
    /// 没在记录时它什么都不做；「删除所有数据」已经对齐过基线，删除前复制的不会又记回来
    func applicationWillTerminate(_ notification: Notification) {
        monitor?.saveBeforeQuitting()
    }

    /// 用户在 Applications 里再次双击 Copyo 时呼出面板（否则毫无反应，会以为应用坏了）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        panelController.show()
        return false
    }

    /// 首启欢迎。完整的引导页顺延到 1.3（design-spec 第八节第 47 条），本轮只中文化并更新键位。
    /// 两种构建风味的面板现在都有齿轮（第 15 条），文案不再分两套。
    /// 默认的 ⇧⌘V 正是别的剪贴板工具常用的组合，首启就冲突是现实场景：探测出按下去收不到（7.5.1），
    /// 第一条就改成点菜单栏图标（「在菜单栏显示图标」默认开着，第一句也已经指明了它在哪）
    private func showWelcome() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Welcome to Copymunk")
        if hotkeyStatus == .active {
            alert.informativeText = String(localized: """
            Copymunk lives in the menu bar (the chipmunk icon in the top-right corner).

            • Press \(HotkeyConfig.load().displayString) anytime to bring up the clipboard panel
            • Everything you copy is saved automatically — type to search
            • Pick an item and press Return to put it back on the clipboard, then paste it yourself with ⌘V. ⇧Return copies it as plain text
            • Open Settings from the gear in the panel, or by right-clicking the menu bar icon
            """)
        } else {
            alert.informativeText = String(localized: """
            Copymunk lives in the menu bar (the chipmunk icon in the top-right corner).

            • Click the menu bar icon anytime to bring up the clipboard panel
            • Everything you copy is saved automatically — type to search
            • Pick an item and press Return to put it back on the clipboard, then paste it yourself with ⌘V. ⇧Return copies it as plain text
            • Open Settings from the gear in the panel, or by right-clicking the menu bar icon
            """)
        }
        alert.addButton(withTitle: String(localized: "Try It Now"))
        alert.addButton(withTitle: String(localized: "Got It"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            panelController.show()
        }
    }

    /// 按当前保存的组合重新注册，也就重新探测一遍冲突。
    /// 设置里改了快捷键后调用；不是 `.active` 时调用方负责回滚到旧组合（第八节第 19 条）
    @discardableResult
    func reloadHotkey() -> HotkeyStatus {
        hotkeyStatus = hotkey.register(HotkeyConfig.load())
        return hotkeyStatus
    }

    /// 录制新组合期间让出当前组合（HotkeyManager.suspend），录完或取消后由 reloadHotkey() 注册回来
    func suspendHotkey() {
        hotkey.suspend()
    }

    // MARK: - 菜单栏

    /// 「在菜单栏显示图标」关掉时隐藏状态项（第八节第 11(a) 条）。入口还剩全局快捷键与
    /// 「在访达里再次打开 Copyo」（→ applicationShouldHandleReopen → 面板 → 齿轮），不会被锁在门外。
    ///
    /// 不能拿 `statusItem.isVisible` 本身做比较：给它赋值时 AppKit 会把可见性写进偏好，
    /// 并且在赋值完成**之前**就同步发出 `UserDefaults.didChangeNotification`——这时 isVisible 还是旧值，
    /// 观察者会再赋一次，无限递归到栈溢出（自测实测，拨一下开关应用就崩）。所以比的是自己记下的上一次结果。
    private func updateStatusItemVisibility() {
        let visible = UserDefaults.standard.bool(forKey: Preferences.showMenuBarIconKey)
        guard visible != appliedStatusItemVisibility else { return }
        appliedStatusItemVisibility = visible
        statusItem.isVisible = visible
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            // 自定义模板图标（纯黑+透明），系统按明暗模式自动反色
            let icon = NSImage(named: "MenuBarIcon")
            icon?.isTemplate = true
            icon?.accessibilityDescription = "Copymunk"
            button.image = icon ?? NSImage(systemSymbolName: "doc.on.clipboard.fill",
                                           accessibilityDescription: "Copymunk")
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        clipboardAccess.onChange = { [weak self] in self?.updateStatusItemAppearance() }
        updateStatusItemAppearance()
        updateStatusItemVisibility()
    }

    /// 没法记录、或者记了存不下时图标变淡，不打开面板也看得出来。只是看着淡，照样能点
    private func updateStatusItemAppearance() {
        statusItem?.button?.appearsDisabled = clipboardAccess.stopsRecording || history.hasUnsaved
    }

    @objc private func statusItemClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showStatusMenu()
        } else {
            panelController.toggle()
        }
    }

    private func showStatusMenu() {
        let menu = NSMenu()

        if history.hasUnsaved {
            let unsavedItem = NSMenuItem(title: String(localized: "Latest Clips Not Saved – Try Again"),
                                         action: #selector(retrySaving), keyEquivalent: "")
            unsavedItem.target = self
            menu.addItem(unsavedItem)
            menu.addItem(.separator())
        } else if clipboardAccess.stopsRecording {
            let accessItem = NSMenuItem(title: String(localized: "Not Recording – Open System Settings…"),
                                        action: #selector(openClipboardAccessSettings), keyEquivalent: "")
            accessItem.target = self
            menu.addItem(accessItem)
            menu.addItem(.separator())
        }

        let openItem = NSMenuItem(title: String(localized: "Open Copymunk"), action: #selector(openPanel), keyEquivalent: "")
        // 探测出当前组合按下去 Copyo 收不到（被系统快捷键或别的 App 独占占用），就不再标注它（7.5.1）。
        // 状态是最近一次注册时的结果（启动、换绑、打开设置 · 快捷键页时更新），这里不为弹个菜单去重注册
        if hotkeyStatus == .active {
            let config = HotkeyConfig.load()
            openItem.keyEquivalent = config.keyEquivalentCharacter ?? ""
            openItem.keyEquivalentModifierMask = config.cocoaModifiers
        }
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        // 演示模式下不给这两项：「删除所有数据」要写真实偏好里的擦除标记、再不带 -demoData 地重启，
        // 下次启动会把真实数据库删掉
        if !MacDemoData.isEnabled {
            let clearItem = NSMenuItem(title: String(localized: "Clear History…"), action: #selector(clearHistory), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)

            let eraseItem = NSMenuItem(title: String(localized: "Delete All Data…"), action: #selector(deleteAllData), keyEquivalent: "")
            eraseItem.target = self
            menu.addItem(eraseItem)
        }

        let settingsItem = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openSettings as () -> Void), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: String(localized: "Quit Copymunk"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        // 临时挂载菜单以支持右键弹出，弹出后立即移除，保持左键点击直接开面板
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openClipboardAccessSettings() {
        ClipboardAccess.openSystemSettings()
    }

    /// 还是存不下就打开面板，那里写着原因
    @objc private func retrySaving() {
        history.retry()
        if history.hasUnsaved { panelController.show() }
    }

    @objc private func openPanel() {
        panelController.show()
    }

    /// 为了换同步方式重启自己。重启回来直接停在同步页，否则 LSUIElement 应用回来
    /// 什么都不显示，跟没反应一样。
    ///
    /// 派不出子进程时绝不能退出，只能如实报告——设置本身已经由 @AppStorage 写进
    /// UserDefaults 了，所以无论用户什么时候手动重开，生效的都是新方式。
    @discardableResult
    func restartForSyncChange() -> Bool {
        guard prepareToRelaunch() else { return false }
        guard PasteService.relaunch(arguments: ["-showSettings",
                                                "-settingsTab", String(SettingsTab.sync.rawValue)]) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Copymunk could not restart itself.")
            alert.informativeText = String(localized: "Quit Copymunk from the menu bar icon and open it again. Your new sync setting is already saved.")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            quitConfirmed = false
            return false
        }
        return true
    }

    @objc func openSettings() {
        openSettings(tab: nil)
    }

    /// 打开设置并停在指定页（面板顶栏的同步格点进来要直达「同步」）
    func openSettings(tab: SettingsTab?) {
        if settingsController == nil {
            settingsController = SettingsWindowController(container: container)
        }
        settingsController?.show(tab: tab)
    }

    @objc private func clearHistory() {
        guard !storeUnavailable else { return explainStoreUnavailable() }
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear History?")
        alert.informativeText = String(localized: "This deletes every clipboard entry that isn’t pinned to a Pinboard. Pinned entries and Pinboards are kept — use Delete All Data to remove those too. This action cannot be undone.")
        alert.addButton(withTitle: String(localized: "Clear"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick()
        alert.alertStyle = .warning
        // 上一次记的可能是很久以前的 App，这次认不出来就谁也不还
        appBehind = nil
        rememberAppBehind()
        defer { returnToAppBehind() }
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // 菜单栏与设置页两个入口保留各自的原生确认形态，删除逻辑只有一份（第八节第 21 条、7.5.15）
        HistoryClearing.clearUnpinned()
    }

    /// 「删除所有数据」。设置页也调它——两条路必须是同一个流程，而且 SwiftUI 在一个
    /// alert 的动作里再弹第二个 alert 会被直接吞掉，失败时就什么都不显示。NSAlert 没这问题。
    @objc func deleteAllData() {
        // 设置 · 历史页也走这里。演示模式下整条路都不能碰（理由同菜单栏那两项）
        guard !MacDemoData.isEnabled else {
            NSSound.beep()
            return
        }
        // 打不开的库里还装着历史，这时「删除」会在下次启动时把它整个删掉，没有备份的机会
        guard !storeUnavailable else { return explainStoreUnavailable() }
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete All Data?")
        alert.informativeText = DataEraser.confirmationMessage
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "Delete All"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick()
        appBehind = nil
        rememberAppBehind()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return returnToAppBehind() }
        report(DataEraser.eraseAll())
    }

    /// 擦除结果一律要有回声：菜单栏这条路没有窗口，什么都不说的话用户会再按一次
    private func report(_ result: DataEraser.Result) {
        guard result.outcome != .relaunching else { return }   // 进程马上就没了，弹窗没意义；重启之后再说
        let alert = NSAlert()
        switch result.outcome {
        case .relaunching:
            return
        case .failed:
            alert.alertStyle = .critical
            alert.messageText = String(localized: "Copymunk could not delete your clipboard history.")
            alert.informativeText = HistoryClearing.failureReason(result.error)
        case .cloudWipePending:
            alert.messageText = String(localized: "Everything on this Mac was deleted.")
            alert.informativeText = String(localized: "Copymunk is sending the deletion to your iCloud private database. Keep Copymunk open and signed in to iCloud. Copymunk cannot tell you when this has finished.")
        case .icloudCopyRemains:
            alert.messageText = String(localized: "Everything on this Mac was deleted.")
            alert.informativeText = [String(localized: "The copy in your iCloud private database was not touched, because iCloud sync is off."), DataEraser.howToClearICloud].joinedSentences()
        case .relaunchFailed:
            alert.messageText = String(localized: "Everything on this Mac was deleted.")
            alert.informativeText = String(localized: "Quit Copymunk from the menu bar icon and open it again — it finishes clearing the database file on the next launch.")
        }
        if let note = Self.eraseNote(result.syncFolder) {
            alert.informativeText = [alert.informativeText, note].joinedSentences()
        }
        if result.outcome == .failed {
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            returnToAppBehind()
        } else if !runEraseResult(alert) {
            returnToAppBehind()
        }
    }

    /// 同步文件夹里还留着东西时要补的那一句，没有就是 nil
    private static func eraseNote(_ result: SyncService.EraseResult) -> String? {
        switch result {
        case .notApplicable, .erased:
            nil
        case .imagesRemain:
            String(localized: "Some images were left in your sync folder. Copymunk could not delete them, or could not tell whether your other Macs still use them.")
        case .noAccess:
            String(localized: "Copymunk could not reach your sync folder, so the copy there was not deleted. Choose the folder again in Settings, or delete it yourself.")
        }
    }

    /// 说删除的结果。旧历史的备份有没删掉的，就不能说「都删了」：换掉标题，列出还剩哪些
    /// - Parameter nothingElseLeft: 删除之后没存过东西，才能说「其他内容都删了」
    /// - Returns: 用户是不是点了「在访达中显示」。那时焦点归访达
    @discardableResult
    private func runEraseResult(_ alert: NSAlert, nothingElseLeft: Bool = true) -> Bool {
        let left = DataEraser.backupsLeft
        if !left.isEmpty {
            // 标题要换掉。原来那句说的是清理成没成、之后存的还在不在，不能丢，挪到正文里
            let onlyOldHistoryLeft = nothingElseLeft && DataEraser.scrubRequest.knowsBackupsLeft
            let result = onlyOldHistoryLeft ? "" : alert.messageText
            alert.alertStyle = .critical
            alert.messageText = String(localized: "Some history backups were not deleted")
            let paths = left.map { ($0.path as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
            let note = onlyOldHistoryLeft
                ? String(localized: "Everything else on this Mac was deleted. These backups still contain your old history, so delete them yourself in Finder:\n\(paths)")
                : String(localized: "These backups may still contain your old history. Decide for yourself whether to delete them:\n\(paths)")
            let details = [result, alert.informativeText].filter { !$0.isEmpty }.joinedSentences()
            alert.informativeText = (onlyOldHistoryLeft ? [note, details] : [details, note])
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            alert.addButton(withTitle: String(localized: "Got It"))
            alert.addButton(withTitle: String(localized: "Show in Finder"))
        }
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        NSWorkspace.shared.activateFileViewerSelecting(left)
        return true
    }

    /// CloudKit 那一路的后半程，由设置页那一行的按钮调用
    @objc func finishErasing() {
        guard !storeUnavailable else { return explainStoreUnavailable() }
        let alert = NSAlert()
        alert.messageText = String(localized: "Finish erasing this Mac?")
        alert.informativeText = String(localized: "Copymunk restarts and clears the database file. Clips you saved after deleting are kept. Anything the deletion has not reached in your iCloud private database stays there and will come back to this Mac.")
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "Restart Copymunk"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, prepareToRelaunch() else { return }
        guard DataEraser.finishScrub() == false else { return }
        quitConfirmed = false
        let failed = NSAlert()
        failed.messageText = String(localized: "Copymunk could not restart itself.")
        failed.informativeText = String(localized: "Quit Copymunk from the menu bar icon and open it again — it finishes clearing the database file on the next launch.")
        NSApp.activate(ignoringOtherApps: true)
        failed.runModal()
    }
}

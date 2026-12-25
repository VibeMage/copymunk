import AppKit
import CopyoCore
import SwiftData

/// 「删除所有数据」。和「清空历史记录」不同：这里连固定内容和 Pinboard 一起删，
/// 还要管 delete + save 够不着的几处——磁盘上的残留、同步文件夹里的那份、
/// 以及擦完之后别的设备会不会把旧内容再灌回来。
enum DataEraser {
    /// 刚才那次擦除对同步文件夹的结果（SyncService.EraseResult）。重启会丢掉进程里的结果，
    /// 而同步这时已经关了，面板和设置页都不会再提，所以要带到重启后的弹窗里说
    private static let syncFolderResultKey = "justErasedSyncFolder"
    /// 擦除时这次会话正挂着 CloudKit 镜像：删除已经排进导出队列，但我们无从知道它
    /// 什么时候推完。置位期间设置页挂一行说明，从 iCloud 切走时也换一段更重的提示。
    static let cloudWipePendingKey = ScrubRequest.cloudWipePendingKey
    /// 删掉的内容 iCloud 上可能还有，用户再打开 iCloud 同步有可能整份导回来。什么时候置上、清掉见 `ScrubRequest`
    static let icloudCopyMayRemainKey = ScrubRequest.icloudCopyMayRemainKey
    /// 这份库被 CloudKit 镜像打开过。1.0 (2) 之后的启动才记得下，
    /// 老用户靠 CopyoStore.hasCloudKitArtifacts 认。
    static let everMirroredKey = "hasEverMirroredToCloudKit"

    enum Outcome: Equatable {
        /// 什么都没删：fetch 或 save 失败
        case failed
        /// 本机删干净了，正在重启去做文件级清除
        case relaunching
        /// 本机删干净了，但这次会话挂着 CloudKit 镜像：必须留在原容器里把删除推上去，
        /// 所以既不重启也不删库文件
        case cloudWipePending
        /// 本机删干净了，但 iCloud 上那份这次会话够不着，库文件也不能删
        case icloudCopyRemains
        /// 本机删干净了，但重启没派出去；标记留着，下次启动照样清库文件
        case relaunchFailed
    }

    struct Result {
        var outcome: Outcome
        /// 本机写进同步文件夹的那份删得怎么样
        var syncFolder = SyncService.EraseResult.notApplicable
        /// `.failed` 的原因
        var error: Error?
    }

    /// 这份库有没有被 CloudKit 镜像打开过。
    ///
    /// 只认 UserDefaults 这一个信号。本来想用磁盘上的痕迹兜底，实测行不通：
    /// `<库名>_ckAssets` 目录、`ANSCKRECORDZONEMETADATA` / `ANSCKDATABASEMETADATA`
    /// 的行，在一个 syncMode=off、容器压根没带 CloudKit 的全新库里也照样都有，
    /// 区分不出来——留着只会让擦除文件那条路永远走不到。
    ///
    /// 已知缺口：1.0 (1) 时开过 iCloud、在升级到 1.0 (2) **之前**就关掉的用户没有这个
    /// 标记，擦除会删掉库文件（连同服务器变更令牌）。他们之后再打开 iCloud 同步时，
    /// 容器会当成新库把整个 zone 导回来。下面的 markMirroredIfNeeded 覆盖了「升级时
    /// 还开着」的那部分，剩下的窄缝只能认。
    static var hasEverMirrored: Bool {
        UserDefaults.standard.bool(forKey: everMirroredKey)
    }

    /// 启动时调用：只要这次选的是 iCloud，或者老版本的 `icloudSync` 开关开过，
    /// 就把「镜像过」记下来。比等容器建成功再记更早、也更保守——容器建失败
    /// （没登录、没 entitlement）不代表云端那份不存在。
    static func markMirroredIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: everMirroredKey) else { return }
        if SyncMode.current == .icloud || defaults.bool(forKey: "icloudSync") {
            defaults.set(true, forKey: everMirroredKey)
        }
    }

    /// 删完之后能不能删库文件重建。只有「既没有活着的镜像、也没有一份够不着的 iCloud
    /// 副本」时才可以——否则删掉文件等于把服务器上那份变成永远删不掉的孤儿。
    @MainActor
    static var willRelaunch: Bool {
        AppDelegate.shared?.cloudKitActive != true && !hasEverMirrored
    }

    /// 怎么把 iCloud 上那份也清掉。设置页的提醒、删除前后的框说的是同一句：选了 iCloud 要重开才挂得上，
    /// 还没同步回来的内容删不到
    static var howToClearICloud: String {
        String(localized: "To remove what is in iCloud too, turn iCloud sync on, reopen Copymunk, give it a few minutes to sync, delete all data, then click “Finish Erasing This Mac” in Sync settings.")
    }

    /// 设置页那条提醒的全文。iCloud 已经挂上的，步骤里不能再叫人打开、重新打开
    @MainActor
    static var icloudReminder: String {
        let isOn = AppDelegate.shared?.cloudKitActive == true
        return [
            isOn ? String(localized: "iCloud may still have some of the clips you deleted, and they can come back to this Mac.")
                : String(localized: "iCloud may still have some of the clips you deleted, and turning iCloud sync on can bring them back."),
            isOn ? String(localized: "To remove them from iCloud too, give Copymunk a few minutes to sync, delete all data, then click “Finish Erasing This Mac” in Sync settings.")
                : howToClearICloud,
        ].joinedSentences()
    }

    /// iCloud 挂着时，删除传得怎么样了。设置页和删除之后的框说的是同一句
    @MainActor
    static var sendingNote: String {
        // 已经导出成功过的，之后账号退出也不影响那次删除；还在报错的说不准，仍算没传完
        let health = AppDelegate.shared?.cloudSyncHealth
        let isSent = UserDefaults.standard.bool(forKey: ScrubRequest.cloudWipeSentKey) && health?.faults.isEmpty == true
        return health?.problem != nil && !isSent
            ? String(localized: "Copymunk can’t send the deletion to iCloud right now. Check the iCloud status in Sync settings, and keep Copymunk open so it can try again.")
            : String(localized: "Copymunk is sending the deletion to your iCloud private database. Keep Copymunk open and signed in to iCloud. Copymunk cannot tell you when this has finished.")
    }

    /// 确认框正文。iCloud 那两句、文件夹那句、重启那句都是承诺，只能在成立的情况下出现。
    @MainActor
    static var confirmationMessage: String {
        var parts = [String(localized: "This deletes every clipboard entry and every Pinboard, including everything pinned to them. This action cannot be undone.")]
        if !backups.isEmpty {
            parts.append(String(localized: "It also deletes the backups Copymunk made when it could not open your history."))
        }
        if AppDelegate.shared?.cloudKitActive == true {
            // 镜像活着 = 删除会进导出队列。但「容器建得起来」不等于「传得出去」：
            // hasCloudKitEntitlement 只是签名检查，没登录 iCloud 账号时队列会一直堆着，
            // 所以这句话只说「排进队列」，不把到达说死。
            parts.append(String(localized: "The same deletion is queued for your iCloud private database and your other Macs. Keep Copymunk open and signed in to iCloud until it finishes — Copymunk cannot tell you when that is."))
        } else if hasEverMirrored {
            // 这是默认设置下最容易踩的一格：用过 iCloud、后来关掉了，云端那份还在，
            // 而这次会话一个字节都推不动。不说的话用户会以为已经删干净了。
            parts.append(String(localized: "This Mac has synced with iCloud before. Copymunk cannot touch the iCloud copy while sync is off."))
            parts.append(howToClearICloud)
        }
        if SyncMode.current == .folder {
            parts.append(String(localized: "Copymunk deletes the snapshots and images it put in your sync folder, and turns Shared Folder sync off: folder sync has no way to tell your other Macs to delete anything, so leaving it on would copy their history straight back. What those Macs put in the folder stays until you delete it yourself."))
        }
        if willRelaunch {
            // 应用会自己退出再起来。LSUIElement 没有 Dock 图标也没有窗口，
            // 事先不说一声，菜单栏图标一消失就是一份崩溃报告。
            parts.append(String(localized: "Copymunk will restart itself to finish clearing the database file."))
        }
        return parts.joinedSentences()
    }

    /// 「备份并重新开始」留在库旁边的旧历史
    @MainActor
    static var backups: [URL] {
        guard let url = AppDelegate.shared?.storeURL else { return [] }
        return (try? CopyoStore.backups(ofStoreAt: url)) ?? []
    }

    /// 点「删除所有数据」时没删掉、现在还在的备份
    @MainActor
    static var backupsLeft: [URL] { scrubRequest.backupsLeft(among: backups) }

    /// 取出重启之前存下的同步文件夹结果。取一次就清掉，只说一次
    static func takeSyncFolderResult() -> SyncService.EraseResult {
        defer { UserDefaults.standard.removeObject(forKey: syncFolderResultKey) }
        return UserDefaults.standard.string(forKey: syncFolderResultKey)
            .flatMap(SyncService.EraseResult.init) ?? .notApplicable
    }

    @MainActor
    static func eraseAll() -> Result {
        guard let app = AppDelegate.shared else { return Result(outcome: .failed) }

        // 面板的 @State 里攥着 ClipItem（pendingPinItem），删完再往它身上写就是写已删对象。
        // hide() 是带动画的、而且面板没开时直接返回，所以这里走同步那条路，
        // 并且额外发一次通知让面板把这些瞬时状态清掉——宿主视图与进程同寿命，不会重建。
        app.panelController.hideImmediately()
        NotificationCenter.default.post(name: .copyoDidEraseAll, object: nil)
        // 0.3s 的轮询挂在 .common 模式上，确认框弹着的时候照样在跑；
        // 后台转码的那一条也可能正要落库
        app.monitor.stop()
        app.monitor.invalidatePendingCaptures()

        // 条目和 Pinboard 一次删完，要么全删掉，要么一样不少：分两次存的话，第二次没成时条目已经没了，
        // 框里却说「什么都没删」。
        // 这里绝不能用 try? 吞掉：失败的话行还原样在盘上、也还在用户的 iCloud 私有
        // 数据库里，不报出来用户会以为擦干净了。复制了还没存下的也只在删成之后才丢。
        let hadContent: Bool
        do {
            hadContent = try app.history.removeAll()
        } catch {
            app.monitor.start()
            return Result(outcome: .failed, error: error)
        }

        let erasedAt = Date()

        // 旧历史的备份一起删。删不掉的不在这里报：说结果的地方（重启之后那句也是）自己再看一遍还剩哪些
        for backup in backups { try? CopyoStore.removeBackup(at: backup) }

        // 缓存只在内存里，但键是 imageHash，相同字节的新条目会命中旧缩略图
        ThumbnailCache.removeAll()

        var result = Result(outcome: .relaunching)
        // 同步文件夹要在关掉同步之前清：eraseExportedSnapshot 自己会判 mode
        if SyncMode.current == .folder {
            result.syncFolder = app.syncService.eraseExportedSnapshot()
            // 快照协议没有删除动作：别的 Mac 下一轮会把它们的全部历史重新送过来，
            // 按完「删除所有数据」30 秒就被填回去。所以擦除同时把文件夹同步关掉。
            //
            // 这里故意不做「按时间戳设一个导入下限」那种方案：下限是本机的墙上时钟，
            // 而过滤比的是条目创建设备写下的 createdAt，对方时钟慢几分钟就会把人家
            // 真正的新内容静默丢掉。syncCursors 一个都不能清——清掉等于把每台设备的
            // 游标退回 .distantPast，下一轮把所有快照整份重新导入。syncSeenItems 同样要留着：
            // 刚同步出去的最后几条比游标晚，没有这份记录就会从别的 Mac 回来。
            UserDefaults.standard.set(SyncMode.off.rawValue, forKey: SyncMode.defaultsKey)
        }
        app.syncService.updateActivation()

        // 剪贴板上那条最敏感的内容还躺在那儿，不对齐基线的话下一次轮询立刻重新记下来
        app.monitor.ignoreNextChange()
        app.monitor.start()

        let defaults = UserDefaults.standard

        // 挂着 CloudKit 的会话绝不能重启去删库文件：待推送的删除就记在这个文件的
        // ANSCKRECORDMETADATA 里（ZNEEDSCLOUDDELETE），文件一删，服务器上那份就
        // 永远没人去删了。宁可留下本地残留，也不能留下云端副本。
        if app.cloudKitActive {
            let health = app.cloudSyncHealth
            let inSync = health.accountStatus == .available && health.faults.isReachingICloud
            scrubRequest.erasedKeepingStore(at: app.storeURL, sendingToICloud: true, wasEmpty: !hadContent,
                                            inSync: inSync, date: erasedAt)
            result.outcome = .cloudWipePending
            return result
        }
        // 用过 iCloud、现在关着：云端那份这次会话够不着，而库文件里装着服务器变更
        // 令牌——删掉它，用户下次打开 iCloud 同步时容器会当成全新的库，把整个 zone
        // 原样导回来。本地残留是「取证手段才捞得到」的坏，整份历史复活是确定的坏。
        if hasEverMirrored {
            scrubRequest.erasedKeepingStore(at: app.storeURL, sendingToICloud: false)
            result.outcome = .icloudCopyRemains
            return result
        }

        // 只在真要重启的这条路上记「重启后要说一句」：另外两条路当场就弹了结果对话框
        scrubRequest.erased(storeAt: app.storeURL)
        defaults.set(result.syncFolder.rawValue, forKey: syncFolderResultKey)
        guard PasteService.relaunch(arguments: [restartedArgument, "-showSettings",
                                                "-settingsTab", String(SettingsTab.history.rawValue)]) else {
            // 要清哪份库的记录留着：下次启动——用户自己退出再打开也算——照样清理，
            // 清掉反而等于把唯一的文件级清除永久取消。这期间存进来的内容不会被删（见 StoreScrub）。
            // 其他两样清掉：这条路当场就弹结果对话框说了。下次启动时可能已经有新内容，不能再说一遍都删了
            scrubRequest.toldAlready()
            defaults.removeObject(forKey: syncFolderResultKey)
            result.outcome = .relaunchFailed
            return result
        }
        return result   // 走不到：relaunch 成功时进程已经终止
    }

    /// 要清哪份库、重启后说哪句话，都记在这里
    static var scrubRequest: ScrubRequest { ScrubRequest(defaults: .standard) }

    /// 为了清库自己重启时带的启动参数
    private static let restartedArgument = "-finishErasing"

    /// 启动时、建容器之前调用，把留下的请求做完
    static func scrubIfRequested(storeAt url: URL) -> StoreScrub.Outcome {
        scrubRequest.run(storeAt: url, justRestarted: ProcessInfo.processInfo.arguments.contains(restartedArgument),
                         usedICloud: hasEverMirrored || SyncMode.current == .icloud)
    }

    /// CloudKit 那一路的后半程：删库文件重建；删除之后又存过东西的话，内容都留着，只清残留（见 StoreScrub）。
    ///
    /// Copyo 观测不到导出队列有没有排空——SwiftData 不暴露底下的
    /// NSPersistentCloudKitContainer，也没有任何受支持的方式去问它。所以这一步只能
    /// 由用户在认为推完之后自己按，界面上把这件事直说。
    @MainActor
    static func finishScrub() -> Bool {
        let app = AppDelegate.shared
        scrubRequest.finishErasing(storeAt: app?.storeURL, iCloud: app?.cloudKitActive == true ? app?.cloudSyncHealth.faults : nil)
        let relaunching = PasteService.relaunch(arguments: [restartedArgument, "-showSettings",
                                                            "-settingsTab", String(SettingsTab.sync.rawValue)])
        // 没重启成时当场就说了，理由同 eraseAll
        if !relaunching { scrubRequest.toldAlready() }
        return relaunching
    }
}

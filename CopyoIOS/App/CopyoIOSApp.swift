import CoreSpotlight
import CopyoCore
import SwiftData
import SwiftUI

@main
struct CopyoIOSApp: App {
    @State private var model: AppModel
    @State private var reopening: Task<Bool, Never>?
    @Environment(\.scenePhase) private var scenePhase

    private let launch: LaunchOptions

    init() {
        // 默认值要先注册：建库时就会读 cloudSyncEnabled
        IOSSettings.registerDefaults()
        let launch = LaunchOptions.current
        self.launch = launch
        // 演示 / 截图模式的总闸要在**建库之前**合上：`-simulateQuickSave` 会在第一次 active
        // 就走完整条保存链路，晚一步样例条目（包括那条验证码）就进了开发者本人的
        // Spotlight 索引，而且截图进程退出后还留在那儿。
        SpotlightIndexer.isSuspended = launch.useDemoData
        _model = State(initialValue: AppModel(bootstrap: StoreBootstrap.make(launch: launch), launch: launch))
    }

    var body: some Scene {
        WindowGroup {
            RootView(reopenLibrary: reopenLibrary, openNewLibrary: openNewLibrary)
                .environment(model)
                .modelContainer(model.container)
                .onChange(of: model.libraryFailure == nil) { _, readable in
                    if !readable { closeLibrary() }
                }
                .preferredColorScheme(launch.demoColorScheme)
                // 系统搜索结果被点开。冷启动时系统也是把这条 activity 交到这里，
                // 所以冷启、热启、以及「当前停在别的标签上」三种情况共用同一条路径；
                // 真正的导航落点由 `HistoryContent` 消费 `model.pendingDetailItemID` 完成。
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    model.openClipFromSpotlight(activity)
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // 通道 A：只有回到前台才有机会读剪贴板，iOS 不给后台监听
            guard phase == .active else { return }
            // 打不开的原因可能已经过去（设备刚解锁、腾出了空间），先静默再试一次
            guard !model.isLibraryUnavailable else {
                Task { if await !reopenLibrary(), isInForeground { activate() } }
                return
            }
            activate()
        }
    }

    /// 重新开库要花一会儿，这期间可能已经切走了。只有真正在前台时系统才给读剪贴板，用户按过的一键保存
    /// 不能提前用掉。正在切走、控制中心拉下来都不算：回来时 `scenePhase` 会再变成 `.active`，那时再做
    private var isInForeground: Bool { UIApplication.shared.applicationState == .active }

    private func activate() {
        model.handleScenePhaseActive()
        // 通道 C 的补读：控件的 perform 可能晚于这次激活才把请求写进 App Group
        model.retryPendingQuickSaveShortly()
    }

    /// 重新开库，并逐条读过一遍：平时的检查查不出长文本那部分的损坏，只用它的话会换回正常界面、
    /// 历史页一取又失败，两个页面来回跳。回到前台和用户点「重试」可能撞在一起，只做一次
    private func reopenLibrary() async -> Bool {
        if let reopening { return await reopening.value }
        // 刚刚自动恢复，用户又点到了正在收起的「重试」：已经好了，不再开第二份
        guard model.isLibraryUnavailable else { return true }
        let task = Task {
            let background = BackgroundTime()
            defer { background.end() }
            let bootstrap = StoreBootstrap.make(launch: launch)
            guard !bootstrap.isLibraryUnavailable else {
                model.isStorageFull = bootstrap.isStorageFull
                return false
            }
            do {
                try await CopyoStore.checkEveryClipReadable(bootstrap.container)
            } catch {
                model.isStorageFull = StoreBootstrap.unavailable(error, at: model.brokenStoreURL).isStorageFull
                return false
            }
            adopt(bootstrap)
            return true
        }
        reopening = task
        defer { reopening = nil }
        return await task.value
    }

    /// 旧库刚移走，在原处开一份新的。里面是空的，不用逐条读
    private func openNewLibrary() -> Bool {
        let bootstrap = StoreBootstrap.make(launch: launch)
        guard !bootstrap.isLibraryUnavailable else {
            model.isStorageFull = bootstrap.isStorageFull
            return false
        }
        adopt(bootstrap)
        return true
    }

    /// 换一个全新的 `AppModel`：容器、采集、同步状态都绑在旧的那个上，
    /// 逐个替换容易漏；打不开时旧的那个手上本来就没有值得留的东西
    private func adopt(_ bootstrap: StoreBootstrap) {
        let reopened = AppModel(bootstrap: bootstrap, launch: launch)
        // 打不开时从系统搜索点进来的那一条，换好之后接着打开
        reopened.pendingDetailItemID = model.pendingDetailItemID
        reopened.undoRetry.takeOver(from: model.undoRetry)
        reopened.undoRetry.resume()
        model = reopened
        WidgetRefresher.reloadRecentClips()
        // 补上一直没做的那次激活：打不开期间没读过剪贴板，此刻手上那份正好补存
        if isInForeground { activate() }
    }

    /// 用着用着才发现库读不出来：换成「打不开」那一页，不然历史看上去是空的
    private func closeLibrary() {
        guard !model.isLibraryUnavailable, let error = model.libraryFailure else { return }
        let closed = AppModel(bootstrap: .unavailable(error, at: try? CopyoStore.appGroupStoreURL()), launch: launch)
        closed.pendingDetailItemID = model.pendingDetailItemID
        // 库打不开时先不问，等重新开好了再弹
        closed.undoRetry.takeOver(from: model.undoRetry)
        model = closed
    }
}

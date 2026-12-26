import CoreSpotlight
import Observation
import CopyoCore
import SwiftData
import SwiftUI
import UIKit

/// 三个标签。原始值同时当 `-demoScreen` 的落点与 TabView 的 selection。
enum CopyoTab: String, Hashable, CaseIterable {
    case history
    case pinboard
    case settings

    var title: String {
        switch self {
        case .history: String(localized: "History")
        case .pinboard: String(localized: "Pinboard")
        case .settings: String(localized: "Settings")
        }
    }

    var symbol: String {
        switch self {
        case .history: "clock.arrow.circlepath"
        case .pinboard: "pin.fill"
        case .settings: "gearshape.fill"
        }
    }
}

/// iPad 侧栏选中项。`history(nil)` 是「全部历史」，带 kind 时是按类型筛选。
enum SidebarSelection: Hashable {
    case history(ClipKind?)
    case pinboard(PersistentIdentifier)
    case settings
}

/// 全应用共用的状态与动作。所有界面都从 environment 拿它，
/// 复制 / 固定 / 删除的实现只此一份——这几个动作在历史、Pinboard、详情、iPad 网格里都会出现，
/// 分散实现必然会在轻提示、触感、去重标记这些细节上走形。
@MainActor
@Observable
final class AppModel {

    // MARK: - 基础设施

    let container: ModelContainer
    let syncStatus: SyncStatusMonitor
    let toast = ToastCenter()
    let capture: PasteboardCapture
    let launch: LaunchOptions

    var modelContext: ModelContext { container.mainContext }

    /// 库打不开，`container` 是空的占位。根视图据此换成 `LibraryUnavailableScreen`，采集全部暂停。
    /// 本对象不会自己恢复：重新开库成功后由 `CopyoIOSApp` 换一个新的 `AppModel`
    let isLibraryUnavailable: Bool
    let brokenStoreURL: URL?
    /// 打不开是因为空间不足。每次重试没成都会更新：原因可能已经变了
    var isStorageFull: Bool

    // MARK: - 导航

    var selectedTab: CopyoTab = .history
    var sidebarSelection: SidebarSelection? = .history(nil)
    /// 截图模式落到的界面；正常启动为 nil
    let demoRoute: DemoRoute?
    /// 引导是否还要显示（引导代理调 `completeOnboarding()` 关掉）
    var showsOnboarding = false

    /// 要打开详情页的那一条（目前只有系统搜索结果会写它）。
    ///
    /// 详情页是从 `HistoryContent` 私有的 `@State detailItem` 推出来的，应用外面够不着，
    /// 所以沿用截图路由那套形状：外部写状态、界面自己读走并清空。写入方是
    /// `openClipFromSpotlight(_:)`，消费方是 `HistoryContent.openPendingDetailIfNeeded()`。
    var pendingDetailItemID: PersistentIdentifier?

    /// 程序自己换了页面时加一。各界面据此收起自己的预览和确认框：它们说的是上一页的内容，
    /// 而且会盖住用户刚点的那一条
    private(set) var pageJumps = 0

    // MARK: - 历史页共享状态

    /// 顶部搜索框直接绑的关键词。**这一条不做任何延迟**——输入框必须跟手，
    /// 慢半拍用户会以为字没打进去。真正驱动取数的是下面防抖过的 `debouncedSearchText`。
    var searchText = "" {
        didSet { scheduleSearchDebounce(from: oldValue) }
    }

    /// 防抖之后的搜索词（首尾空白已去掉）。历史页的 `@Query` predicate 用它来建：
    /// 直接拿 `searchText` 建的话，条目上万时每敲一个字母就重建一次 predicate 并重扫一遍库，
    /// 打字会明显顿住——ROADMAP 与 docs/ios-plan.md §3.2 记的就是这条缺陷。
    private(set) var debouncedSearchText = ""

    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?

    /// 防抖窗口。250ms 是分界：再短挡不住连打，再长则按下最后一个字母到列表刷新之间
    /// 会出现肉眼可见的停顿，读起来像卡了一下，而不像「在等你打完」。
    private static let searchDebounceDelay: Duration = .milliseconds(250)

    /// iPad 侧栏搜索框的关键词。regular 宽度下 ⌘F 由侧栏接管，
    /// 输入时同步写进 `searchText`，历史页不必关心关键词是从侧栏还是自己的搜索栏来的。
    var sidebarSearchText = "" {
        didSet { searchText = sidebarSearchText }
    }
    /// 类型筛选（nil = 全部）
    var kindFilter: ClipKind?
    /// 刚插入的条目，历史页据此做一次高亮插入动效
    private(set) var highlightedItemID: PersistentIdentifier?
    /// 每次请求高亮都换一个：同一条目再存一次时 ID 不变，历史页靠它才知道要再亮一次
    private(set) var highlightToken = UUID()

    /// 历史页此刻是否在屏幕上、按什么类型筛（nil = 不在屏幕上）。由 `HistoryScreen` 自己报告，
    /// 只在这里读，不驱动任何界面，所以不参与观察
    struct HistoryOnScreen: Equatable {
        var kind: ClipKind?
        /// 列表是否停在顶部：新条目插在最前面，停在中段时它插在视口上方，高亮看不到
        var atTop = true
        /// 是否按时间排：只有按时间，新条目才一定在最前面（iPad 可以改排序）
        var newestFirst = true
    }
    @ObservationIgnored var historyOnScreen: HistoryOnScreen?

    func highlight(_ item: ClipItem) {
        highlightedItemID = item.persistentModelID
        highlightToken = UUID()
    }

    /// 「新建 Pinboard」Alert 的开关。触发点分散在多处（Pinboard 列表右上的 `+`、空态按钮、
    /// iPad 侧栏 PINBOARD 分组头的 `+`、任意卡片长按菜单里 `PinboardPickerMenu` 的「新建 Pinboard…」），
    /// Alert 本身只由 `RootView` 挂一处——两套布局各挂一个的话，
    /// iPad 上回落到 Pinboard 列表时会有两个宿主绑同一个标志。
    var presentsNewPinboard = false

    // MARK: - 剪贴板横幅（通道 A 的兜底）

    var pasteBannerVisible = false
    /// 横幅粘贴按钮那一轮「已保存 → 0.4s 后收起」。新的一轮开始前先取消旧的，
    /// 免得旧任务把后来重新亮起的横幅收掉（Codex 复盘 I）
    @ObservationIgnored private var pasteBannerTask: Task<Void, Never>?
    /// 横幅的「代次」：每亮一次新横幅、每点一次粘贴、每手动关一次都 +1。异步保存回来之后
    /// 只有代次没变才碰横幅——取消任务管不住那个不响应取消的 provider 加载，旧请求回来仍可能
    /// 把新横幅设成「已保存」再也收不掉，或把后来亮起的新横幅收掉（Codex 复盘第二轮 #4）
    @ObservationIgnored private var pasteBannerGeneration = 0
    /// 自动读取最近存下的那条与时刻，用来识别「一键保存补读到的是刚被自动读取存下的」
    @ObservationIgnored private var lastForegroundSave: (id: PersistentIdentifier, at: Date)?
    /// 最近一条说「没存下」或教人怎么存的提示。存成之后它还在就收掉，免得和「已保存」互相矛盾。
    /// 认标识不认文案：这期间换成了别的提示（比如带「撤销」的），就不归它管
    @ObservationIgnored private var captureHint: UUID?
    /// 横幅上的粘贴按钮已经存下内容，原位换成「已保存」再收起
    var pasteBannerSaved = false

    /// 「不想每次都点允许粘贴？」提示卡。只在**连续弹过两次框**之后出现（弹没弹框靠读取耗时判断，
    /// 见 `PasteboardCapture.timedRead`），用户改成「允许」后下一次读取变成瞬时，它自己消失；
    /// 点 × 则永不再出。从没被弹框打扰过的用户永远看不到它。
    var allowPasteTipVisible = false

    // MARK: - 系统搜索索引

    /// 整库重建 / 对账都跑在这一个任务里，起新的之前先取消旧的——与 `searchDebounceTask`、
    /// `ToastCenter.show` 同一套写法。上万条的重建会跨好几帧，不取消就会两份同时写索引。
    @ObservationIgnored private var spotlightTask: Task<Void, Never>?

    /// 上一次对账的时刻。**只存在内存里**，因此每次冷启动都必定对一遍——
    /// 进程不在的这段时间里 CloudKit 可能镜像进来一批新增与删除，而那些变更在应用这一侧
    /// 一个调用点都没有。
    @ObservationIgnored private var lastSpotlightReconcile: Date?

    /// 节流窗口。对账要读一遍整库，每次回前台都跑太重；5 分钟足够跟上
    /// 「在 Mac 上存了几条，拿起手机看看」这种真实节奏。
    private static let spotlightReconcileInterval: TimeInterval = 300

    // MARK: - 生命周期

    init(bootstrap: StoreBootstrap, launch: LaunchOptions = .current) {
        self.container = bootstrap.container
        self.isLibraryUnavailable = bootstrap.isLibraryUnavailable
        self.brokenStoreURL = bootstrap.brokenStoreURL
        self.isStorageFull = bootstrap.isStorageFull
        self.launch = launch
        // 演示 / 截图模式不碰小组件：一轮截图会把应用拉起几十次，每次都发一遍刷新请求，
        // 当天真正需要刷新时配额就没了。合在这里就够——`DemoData.populate` 是直接往上下文里
        // 插对象的，不经过任何一个刷新挂点（`SpotlightIndexer` 那道闸必须更早，
        // 因为一键保存会在建库之后立刻走完整条保存链路）。
        WidgetRefresher.isSuspended = launch.useDemoData
        self.demoRoute = launch.demoRoute
        if launch.useDemoData {
            // 设计 01 是「已同步」，01c（横幅）是「同步中」，01b（空态 · 首次启动）是「未同步」——
            // 空态的「开启 iCloud 同步」按钮只在同步没开成时出现，拍 01b 得给它一个关着的状态
            let demoStatus: SyncStatus = switch launch.demoRoute {
            case .historyBanner: .syncing
            case .historyEmpty: .off(.disabledInSettings)
            default: .synced(Date(timeIntervalSinceNow: -120))
            }
            self.syncStatus = SyncStatusMonitor(demoStatus: demoStatus)
        } else {
            self.syncStatus = SyncStatusMonitor(cloudKitActive: bootstrap.cloudKitActive,
                                                offReason: bootstrap.offReason)
        }
        self.capture = PasteboardCapture(context: bootstrap.container.mainContext,
                                         isPaused: bootstrap.isLibraryUnavailable)

        // history-empty 要的是「有样例库但一条都没有」，所以只建内存容器、不灌样例
        if launch.useDemoData, launch.demoRoute != .historyEmpty {
            DemoData.populate(in: bootstrap.container.mainContext)
        }
        showsOnboarding = !(launch.skipOnboarding || IOSSettings.onboardingCompleted)
        if let route = launch.demoRoute {
            applyDemoRoute(route)
        }
        capture.onOutcome = { [weak self] outcome, source in
            self?.handle(outcome, from: source)
            self?.refreshAllowPasteTip()
        }
        ClipImages.onExportFailed = { [weak self] id in
            // 取不到也可能是这一条刚被删掉，那就什么都不说
            if let self, let item = try? self.clip(with: id) { self.sayWhyImageFailed(item) }
        }
        refreshAllowPasteTip()
        // 通道 C 的截图入口：-simulateQuickSave 在这里预置请求，随后第一次 active 就会消费掉
        QuickSaveCoordinator.primeIfSimulated(launch)
        // 「iCloud → 已同步 / 未同步」可以发生在任何时刻，不一定碰上回前台或本机保存，
        // 那两处是原来仅有的抄写时机。落定的结果一出来就抄（值没变不写，见下面的去重）
        syncStatus.onStatusChange = { [weak self] _ in self?.refreshWidgetSyncStateIfResolved() }
        syncStatus.start()
    }

    /// `-demoScreen` 的分发：只设标签与引导开关这类跨界面状态，
    /// 界面自身的细节状态（打开哪张详情、哪个 sheet）由各界面代理在自己的 View 里读 `demoRoute` 决定。
    private func applyDemoRoute(_ route: DemoRoute) {
        selectedTab = route.tab
        showsOnboarding = route.onboardingPage != nil
        switch route {
        case .historyBanner:
            pasteBannerVisible = true
        case .historyPasteTip:
            allowPasteTipVisible = true
        case .historySaved:
            // 钉住不收：截图在启动几秒后才拍
            toast.show(String(localized: "Saved"), sticky: true)
        case .historyEmpty:
            break
        default:
            break
        }
        switch route.tab {
        case .history:
            sidebarSelection = .history(nil)
        case .pinboard:
            // 一个板都没有时回落到历史，侧栏不会停在空选中上
            if let id = PersistentIdentifier.firstPinboardID(in: modelContext) {
                sidebarSelection = .pinboard(id)
            } else {
                sidebarSelection = .history(nil)
            }
        case .settings:
            sidebarSelection = .settings
        }
    }

    /// 场景回到前台：先消费扩展进程留下的那两条明确请求（一键保存、小组件点按复制），
    /// 再做通道 A 的例行检查。顺序不能反——那两条都是用户亲手按下的动作，
    /// 即使用户关了「回到前台自动读取」也要照做。
    ///
    /// 一键保存**排在演示模式的短路之前**：`-simulateQuickSave` 就是靠它在模拟器上走通整条链路，
    /// 这时数据落在内存容器里（见 StoreBootstrap），仍然不会碰真实库。
    func handleScenePhaseActive() {
        // 库打不开：不读剪贴板，也不做任何对账——拿空的占位库去和 Spotlight 账本比，
        // 会把整份索引当成「库里已经没有」撤掉。用户亲手按下的那两条仍要给个说法
        guard !isLibraryUnavailable else {
            if !consumePendingQuickSave() { consumePendingWidgetCopy() }
            return
        }
        // 账号状态与本次激活走哪条采集通道无关，放在最前面，
        // 免得被一键保存的提前 return 顺带跳过（那次激活的胶囊会停在上一次的状态）
        if !launch.useDemoData {
            Task {
                await syncStatus.refreshAccountStatus()
                refreshWidgetSyncStateIfResolved()
            }
        }
        if consumePendingQuickSave() { return }
        // 小组件的「点按复制」与一键保存都是用户明确按下的动作，一样排在演示短路与通道 A 之前。
        // 两者实际上不可能同时待办（用户不会在同一次激活前既按控件又点小组件），
        // 先后顺序只是为了让每一次激活至多被一条明确动作接管。
        if consumePendingWidgetCopy() { return }
        guard !launch.useDemoData else { return }
        // 被一键保存接管的那次激活（上面那行 return）会跳过对账。无所谓：一键保存自己那条
        // 已经在保存时索引过了，而对账本来就是节流的例行维护，下一次激活会补上。
        reconcileSpotlightIfNeeded()
        refreshWidgetsIfLibraryChanged()
        // 引导还盖在屏幕上时不做通道 A 的采集：用户还没看到「Copyo 会读剪贴板」这句话，
        // 这时弹系统「想从 X 粘贴」既突兀又可能把不相干的内容（验证码、口令）直接存进历史。
        // 一键保存是用户明确按下的动作，所以排在这条门禁之前。
        guard !showsOnboarding else { return }
        capture.checkOnForeground()
    }

    /// 扩展进程按下按钮与主应用激活**没有定序保证**：Intent 的 perform 可能晚于这次 active 才落地，
    /// 那一按就会被静默丢弃。场景激活后再补一次消费兜住这个竞态
    /// （30 秒有效期由 `QuickSaveCoordinator` 保证补读不会读到一次很久以前的按下）。
    ///
    /// 名字只提了一键保存，实际上小组件的「点按复制」也走同一条补读——它有同一个竞态。
    /// 改名要连带改 `CopyoIOSApp` 里的调用点，不在本次改动范围内。
    func retryPendingQuickSaveShortly() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if consumePendingQuickSave() { return }
            consumePendingWidgetCopy()
        }
    }

    /// 通道 C：SaveClipboardIntent 在 App Group 里留了个时间戳，主应用激活时消费它。
    /// 具体规则（有效期、为什么忽略自动读取开关）在 `QuickSaveCoordinator`。
    @discardableResult
    func consumePendingQuickSave() -> Bool {
        QuickSaveCoordinator.consume(with: capture)
    }

    /// 小组件「点按复制」：`CopyClipIntent` 只在 App Group 里留了条目标识符，真正的写剪贴板在这里。
    ///
    /// 必须走 `copy(_:)` 而不是直接写 `UIPasteboard`——它会顺手 `capture.markSeen()`。
    /// 少了那一步，下次回前台通道 A 会把刚写出去的内容再入库一遍，命中去重的 `.refreshed` 分支
    /// 并原地改 `createdAt`，这条内容就会在历史里往上跳一格。完整推演见 `CopyClipIntent`。
    ///
    /// 演示 / 截图模式一律不消费：小组件写的是真实 suite，而这一轮跑的是内存容器里的样例数据，
    /// 标识符对不上，真去复制只会得到一句「这条不在了」的轻提示落进截图里。
    @discardableResult
    func consumePendingWidgetCopy() -> Bool {
        guard !launch.useDemoData else { return false }
        guard let clipID = QuickSaveCoordinator.consumeCopyRequest() else { return false }
        guard !isLibraryUnavailable else {
            toast.show(String(localized: "Can't open your history"),
                       symbol: "exclamationmark.triangle.fill", kind: .warning, long: true)
            return true
        }
        // 解不开或库里已经没有：都是「小组件上那一格已经过期了」，给一句话，不要静默什么都不做
        guard let id = SpotlightIndexer.modelID(from: clipID) else {
            sayClipIsGone()
            return true
        }
        if let item = findClip(with: id) { copy(item) }
        return true
    }

    // MARK: - 库打不开

    /// 复核过、确实读不出来的错误。`CopyoIOSApp` 看到它就换成「打不开」那一页
    private(set) var libraryFailure: Error?
    /// 换一个就让各处的 `@Query` 重新取一遍，见 `LibraryReadCheck`
    private(set) var libraryEpoch = 0
    @ObservationIgnored private var isCheckingLibrary = false
    /// 一分钟内连着几次「逐条读都没问题，界面却又报错」，和最后一次的时刻
    @ObservationIgnored private var libraryChecksPassed = (count: 0, last: Date.distantPast)

    /// 界面上的 `@Query` 报错了。它把失败显示成「一条都没有」，不管的话用户以为历史没了。
    ///
    /// 可能只是一时的（设备刚锁上、库正忙），所以过一秒在后台用全新的 context 把每一条都读一遍再下结论。
    /// 读得出来就让界面重取。连着三次都是读得出来、界面却照样报错，就不再重取，当作打不开：
    /// 每次重取都会把用户退回第一层，不能没完没了
    func libraryReadFailed(_ error: Error) async {
        // 正在复核时别处也报错的不用管：读得出来的话所有界面都会重取
        guard !isLibraryUnavailable, !launch.useDemoData, libraryFailure == nil, !isCheckingLibrary else { return }
        isCheckingLibrary = true
        defer { isCheckingLibrary = false }
        if Date().timeIntervalSince(libraryChecksPassed.last) > 60 { libraryChecksPassed.count = 0 }
        try? await Task.sleep(for: .seconds(libraryChecksPassed.count == 0 ? 1 : 5))
        while true {
            // 在后台时读不出来不能说明什么，等回到前台
            while UIApplication.shared.applicationState == .background { try? await Task.sleep(for: .seconds(1)) }
            let background = BackgroundTime()
            defer { background.end() }
            do {
                try await CopyoStore.checkEveryClipReadable(container)
                break
            } catch {
                // 查的途中进了后台，也不算数
                guard UIApplication.shared.applicationState != .background else { continue }
                libraryFailure = error
                return
            }
        }
        libraryChecksPassed = (libraryChecksPassed.count + 1, Date())
        if libraryChecksPassed.count < 3 { libraryEpoch += 1 } else { libraryFailure = error }
    }

    /// 用户点了什么，但库一时读不出来：不能说成「这条不在了」。这次的动作没做，说一声，再去复核
    private func sayLibraryIsUnreadable(_ error: Error) {
        let full = isDiskFull
        toast.show(full ? Self.outOfStorage : String(localized: "Can't open your history"),
                   symbol: "exclamationmark.triangle.fill", kind: .warning, long: true)
        Task { await libraryReadFailed(error) }
    }

    // MARK: - 搜索防抖

    /// 程序写入关键词的场景（`-demoScreen history-search` 写完下一帧就截图）走这条：
    /// 写完立刻生效，不能让截图撞上一个还没落地的防抖任务、拍到筛选前的满屏列表。
    func applySearchText(_ text: String) {
        searchText = text
        // 上一行的 didSet 已经排了一次防抖，这里把它取消掉再直接落值
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        debouncedSearchText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 取消上一个再起一个——与 `ToastCenter.show` 同一套写法。
    private func scheduleSearchDebounce(from oldValue: String) {
        guard searchText != oldValue else { return }
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // 只补了空格、或者防抖值本来就等于它：别惊动界面，那是一次白重建 @Query
        guard trimmed != debouncedSearchText else { return }
        // 清空必须**立刻**生效：点了搜索框上的 ✕ 就是要马上看回整个列表，
        // 这一下再压 250ms 会被读成卡顿，而不是防抖。
        guard !trimmed.isEmpty else {
            debouncedSearchText = ""
            return
        }
        searchDebounceTask = Task { [trimmed] in
            try? await Task.sleep(for: Self.searchDebounceDelay)
            guard !Task.isCancelled else { return }
            self.debouncedSearchText = trimmed
        }
    }

    // MARK: - 采集结果 → 提示

    /// 一次采集的结果只给**一份**主反馈（维护者 2026-09-27 真机反馈 + Codex 复盘）：
    /// - 自动读取：系统已经在顶部说了「粘贴自 X」，新卡片也会亮一下插在最前面——再弹「已保存」
    ///   就是同一件事说三遍，而且和系统横幅叠在一起。条目**看得到**时只高亮 + 触感 + 旁白；
    ///   在别的页、被筛掉、在搜索里时看不到高亮，才补一条底部提示
    /// - 一键保存：用户刚按下按钮，结果（已保存 / 已保存过 / 没有可保存的内容）必须说清楚
    /// - 横幅粘贴按钮：横幅自己原位换成「已保存」再收起（`handlePasteControl`），不再叠提示；
    ///   这里也**不**先把横幅关掉——原来公共分支先关，原位的「已保存」永远出不来（Codex 复盘 D）
    private func handle(_ outcome: PasteboardCapture.Outcome, from source: PasteboardCapture.Source) {
        switch outcome {
        case .saved(let item):
            toast.dismiss(captureHint)
            highlight(item)
            if source != .pasteControl { pasteBannerVisible = false }
            // 通道 A、通道 C、横幅粘贴三条路的入库都会走到这里（`PasteboardCapture.finish`
            // 把每一次结果都回调上来），所以小组件的刷新挂在这一处就够，
            // 不必像 Spotlight 那样在 `PasteboardCapture` 的两个保存出口各挂一次——
            // 而且只有这里拿得到 `syncStatus`，那份状态要和内容同一时刻抄过去（见 `refreshWidgets`）。
            // 带上 `createdAt`：刚存下的这条就是最新的那条，记下来下次回前台才不会重刷一遍
            refreshWidgets(newestClipAt: item.createdAt)
            feedback(.success)
            if source == .foreground { lastForegroundSave = (item.persistentModelID, Date()) }
            let saved = String(localized: "Saved")
            switch source {
            case .pasteControl:
                toast.announce(saved)
            case .quickSave:
                toast.show(saved)
            case .foreground:
                // 例行读取不顶掉还能点的「撤销」：删完切出去看一眼再回来，那条提示还在
                if isVisibleInHistory(item) || toast.current?.action != nil { toast.announce(saved) } else { toast.show(saved) }
            }
        case .duplicate(let item):
            toast.dismiss(captureHint)
            highlight(item)
            if source != .pasteControl { pasteBannerVisible = false }
            // 去重命中也要刷：`ClipSaver` 的 `.refreshed` 分支原地把 `createdAt` 改成了现在，
            // 这条内容刚刚跳到了历史最前面，小组件上那一格跟着换人
            refreshWidgets(newestClipAt: item.createdAt)
            // 与新条目同一套规则，只是文案换成「已保存过」：一键保存必须说出来（高亮环可能在
            // 可视区外，不说这一按就像什么都没发生）；横幅那条只播报（横幅原位已经换成「已保存」，
            // 原来这里连旁白都没有）；自动读取看得到就只高亮，看不到才补提示
            // 一键保存与自动读取没有定序：扩展进程的按下有时晚于这次激活才落地，前台那次自动读取
            // 先把内容存下了，补读的一键保存再读到的就是「重复」。对用户来说这一按确实存下了东西，
            // 说「已保存过」是错的——几秒内由自动读取刚存下的那条，一律按「已保存」说
            let savedJustNow = lastForegroundSave.map {
                $0.id == item.persistentModelID && Date().timeIntervalSince($0.at) < 5
            } ?? false
            let already = savedJustNow ? String(localized: "Saved") : String(localized: "Already saved")
            switch source {
            case .pasteControl:
                toast.announce(already)
            case .quickSave:
                toast.show(already)
            case .foreground:
                if isVisibleInHistory(item) || toast.current?.action != nil { toast.announce(already) } else { toast.show(already) }
            }
        case .needsBanner:
            pasteBannerGeneration += 1
            pasteBannerVisible = true
            pasteBannerSaved = false
            // 一键保存时读取被拒：横幅亮在历史页，人却可能在别处——按了按钮总得知道接下来怎么办
            if source == .quickSave, historyOnScreen == nil {
                captureHint = toast.show(String(localized: "Open History and tap Paste to save it"),
                                         symbol: "doc.on.clipboard", kind: .info, long: true)
            }
        case .libraryUnavailable:
            captureHint = toast.show(String(localized: "Not saved. Can't open your history."),
                                     symbol: "exclamationmark.triangle.fill", kind: .warning, long: true)
        case .failed(let error):
            sayNotSaved(error)
            captureHint = toast.current?.id
        case .empty:
            // 通道 A 的例行采集不吭声；用户亲手按下的必须有反馈
            if source.isExplicit {
                captureHint = toast.show(String(localized: "Nothing to save"), symbol: "doc.on.clipboard", kind: .info, long: true)
            }
        case .unchanged:
            break
        }
    }

    /// 刚存下的这条此刻能不能在历史页上直接看到（高亮只在看得到时才算反馈）
    private func isVisibleInHistory(_ item: ClipItem) -> Bool {
        guard let screen = historyOnScreen, !showsOnboarding else { return false }
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // 拿不到肯定的「看得见」就当看不见，宁可多一条提示也不能一点反馈都没有
        guard screen.atTop, screen.newestFirst else { return false }
        // 与列表同一个筛选口径：「文本」筛选下富文本也在列表里，用 == 会把它判成看不见
        return KindPresentation.matches(item, filter: screen.kind)
    }

    // MARK: - 横幅

    /// 横幅里的系统粘贴按钮交回来的内容。走这条路不需要「从其他 App 粘贴」的授权。
    func handlePasteControl(itemProviders: [NSItemProvider]) {
        pasteBannerTask?.cancel()
        pasteBannerGeneration += 1
        let generation = pasteBannerGeneration
        pasteBannerTask = Task {
            // 内容本身照存（用户点了系统按钮，这份授权要兑现）；只是回来之后动不动横幅要看代次
            let outcome = await capture.save(itemProviders: itemProviders)
            guard generation == pasteBannerGeneration else { return }
            switch outcome {
            case .saved, .duplicate:
                // 设计 01c：原位换成「已保存」，0.4s 后收起
                pasteBannerSaved = true
                try? await Task.sleep(for: .milliseconds(400))
                guard generation == pasteBannerGeneration else { return }
                withAnimation(CopyoTheme.springAnimation) {
                    pasteBannerVisible = false
                    pasteBannerSaved = false
                }
            default:
                break
            }
        }
    }

    // MARK: - 「允许粘贴」提示卡

    private func refreshAllowPasteTip() {
        // 演示模式不碰真实的计数；截图路由自己点亮它
        guard !launch.useDemoData else { return }
        let visible = IOSSettings.autoReadOnForeground
            && !IOSSettings.allowPasteTipDismissed
            && IOSSettings.promptedPasteReads >= 2
            && IOSSettings.lastPasteReadPrompted
        guard visible != allowPasteTipVisible else { return }
        withAnimation(CopyoTheme.springAnimation) { allowPasteTipVisible = visible }
    }

    /// 用户去过系统设置里 Copyo 那一页（提示卡或 04d 引导页的按钮）：先收起。改成「允许」了下次读取
    /// 是瞬时的，它不会再出现；没改的话下一次弹框又会把它点亮——那时用户确实还在被打扰
    func openedPasteSettingsFromTip() {
        IOSSettings.lastPasteReadPrompted = false
        withAnimation(CopyoTheme.springAnimation) { allowPasteTipVisible = false }
    }

    func dismissAllowPasteTip() {
        IOSSettings.allowPasteTipDismissed = true
        withAnimation(CopyoTheme.springAnimation) { allowPasteTipVisible = false }
    }

    func dismissPasteBanner() {
        pasteBannerGeneration += 1
        // 用户手动关掉横幅 = 这份内容不想要了，记下 changeCount 免得下次回前台又弹一次
        capture.markSeen()
        withAnimation(CopyoTheme.springAnimation) { pasteBannerVisible = false }
    }

    // MARK: - 条目动作

    /// 界面上的动作都要先过这一关，**排在读这一条的任何字段之前**。
    ///
    /// 长按菜单开着的时候，这一条可能被别的设备删掉。菜单不会自己收起，手上的对象也不会变成 nil，
    /// 接着去读它、改它，SwiftData 会直接闪退。返回 false 时提示已经给过了
    func confirmExists(_ item: ClipItem) -> Bool {
        findClip(with: item.persistentModelID) != nil
    }

    /// 按标识符找用户点的那一条。返回 nil 时提示已经给过了
    func findClip(with id: PersistentIdentifier) -> ClipItem? {
        do {
            if let item = try clip(with: id) { return item }
            sayClipIsGone()
        } catch {
            sayLibraryIsUnreadable(error)
        }
        return nil
    }

    /// 改 Pinboard、往里固定之前也一样：菜单或确认框开着时，它可能被别的设备删掉
    /// - Parameter keepingUndo: 不是用户点了什么才发现的，只是页面自己要退出：正带着「撤销」的提示就别顶掉，
    ///   它一没，刚删的那一条就再也找不回来了
    func confirmExists(_ board: Pinboard, keepingUndo: Bool = false) -> Bool {
        let id = board.persistentModelID
        do {
            if try modelContext.fetch(FetchDescriptor<Pinboard>()).contains(where: { $0.persistentModelID == id }) { return true }
            leaveSidebarSelection(of: id)
            if keepingUndo, toast.current?.action != nil { return false }
            toast.show(String(localized: "That pinboard is no longer in Copymunk."), symbol: "questionmark.circle", kind: .info, long: true)
        } catch {
            sayLibraryIsUnreadable(error)
        }
        return false
    }

    func sayClipIsGone() {
        toast.show(String(localized: "That clip is no longer in Copymunk."), symbol: "questionmark.circle", kind: .info, long: true)
    }

    /// 复制、分享、拖出去时图还没到
    func sayImageIsMissing() {
        toast.show(String(localized: "This image hasn't finished downloading from iCloud."), symbol: "icloud.and.arrow.down", kind: .info, long: true)
    }

    /// 图片给不出去：还没下载完，或者数据在、但解不开
    func sayWhyImageFailed(_ item: ClipItem) {
        let data = ClipImages.readData(item.persistentModelID, in: container) ?? item.imageData ?? Data()
        if data.isEmpty { sayImageIsMissing() } else { sayImageIsUnreadable() }
    }

    /// 只有标识时用这个：分享按钮不留着条目，它可能刚被别处删掉
    func sayWhyImageFailed(_ id: PersistentIdentifier) {
        if let item = findClip(with: id) { sayWhyImageFailed(item) }
    }

    private func sayImageIsUnreadable() {
        toast.show(String(localized: "Copymunk couldn't read that image."), symbol: "exclamationmark.triangle.fill", kind: .warning, long: true)
    }

    func copy(_ item: ClipItem) {
        guard confirmExists(item) else { return }
        guard item.kind != .image else { return copyImage(item) }
        cancelImageCopy()
        switch ClipboardWriter.write(item) {
        case .written:
            capture.markSeen()
            toast.show(String(localized: "Copied"))
            feedback(.success)
        case .unsupported:
            toast.show(String(localized: "Mac only"), symbol: "desktopcomputer", kind: .info, long: true)
        case .empty:
            break
        }
    }

    /// 正在后台转格式、还没写进剪贴板的那张图
    @ObservationIgnored private var imageCopy: (id: PersistentIdentifier, task: Task<Void, Never>, progress: Task<Void, Never>)?

    /// 现在存的都是 PNG，直接写。Mac 早期版本存的是 JPEG / TIFF，大图转一次要好几秒，放到后台做
    private func copyImage(_ item: ClipItem) {
        let id = item.persistentModelID
        // 还在转同一张时又点了一下：接着转，不从头再来
        guard imageCopy?.id != id else { return }
        cancelImageCopy()
        // 还没落盘的条目别的 context 看不到，只能从它自己身上取
        guard let data = ClipImages.readData(id, in: container) ?? item.imageData, !data.isEmpty else {
            return sayImageIsMissing()
        }
        guard !ClipImages.isPNG(data) else { return finishImageCopy(data) }

        let changeCount = UIPasteboard.general.changeCount
        // 点完就切去别的 App 粘贴的，让它转完再睡
        let background = BackgroundTime()
        let progress = Task {
            // 转得快的不闪提示
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            toast.showProgress(String(localized: "Preparing image…"))
        }
        let task = Task {
            defer { background.end() }
            let png = await ClipImages.Converter.shared.png(from: data)
            progress.cancel()
            // 这期间又复制了别的：以后点的为准
            guard !Task.isCancelled else { return }
            imageCopy = nil
            // 在别的 App 里复制过了，也不能盖掉
            guard UIPasteboard.general.changeCount == changeCount else { return toast.dismissProgress() }
            finishImageCopy(png)
        }
        imageCopy = (id, task, progress)
    }

    private func finishImageCopy(_ png: Data?) {
        guard let png, UIImage(data: png) != nil else {
            return sayImageIsUnreadable()
        }
        ClipboardWriter.write(png: png)
        capture.markSeen()
        toast.show(String(localized: "Copied"))
        feedback(.success)
    }

    private func cancelImageCopy() {
        imageCopy?.task.cancel()
        // 它是另起的任务，不会跟着上面那个一起取消
        imageCopy?.progress.cancel()
        imageCopy = nil
        toast.dismissProgress()
    }

    func copyPlainText(_ item: ClipItem) {
        guard confirmExists(item) else { return }
        // 图片没有纯文本，照普通复制走，说的也是「已复制」
        guard item.kind != .image else { return copyImage(item) }
        cancelImageCopy()
        switch ClipboardWriter.writePlainText(item) {
        case .written:
            capture.markSeen()
            toast.show(String(localized: "Copied as plain text"))
            feedback(.success)
        case .unsupported:
            toast.show(String(localized: "Mac only"), symbol: "desktopcomputer", kind: .info, long: true)
        case .empty:
            break
        }
    }

    /// Pinboard 内容页的「全部复制为纯文本」：多条拼成一段写进剪贴板。
    /// 走 AppModel 而不是界面直接写 `UIPasteboard`，才能顺带 `markSeen()`——
    /// 少了这一步，下次回前台会把自己刚写进去的内容再存一遍。
    func copyAllAsPlainText(_ items: [ClipItem]) {
        // 菜单开着时别的设备删掉的不能再读，见 `confirmExists`
        let stored: Set<PersistentIdentifier>
        do {
            stored = Set(try modelContext.fetchIdentifiers(FetchDescriptor<ClipItem>()))
        } catch {
            return sayLibraryIsUnreadable(error)
        }
        let text = items
            .filter { stored.contains($0.persistentModelID) }
            .compactMap(Self.copyableText)
            .joined(separator: "\n\n")
        guard !text.isEmpty else { return }
        cancelImageCopy()
        UIPasteboard.general.string = text
        capture.markSeen()
        toast.show(String(localized: "Copied as plain text"))
        feedback(.success)
    }

    /// 「全部复制为纯文本」会从这一条里取的文字。图片没有
    static func copyableText(of item: ClipItem) -> String? {
        let body = (item.plainText ?? item.displayTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    func pin(_ item: ClipItem, to board: Pinboard) {
        guard canSave(), confirmExists(item), confirmExists(board) else { return }
        item.pinboard = board
        guard save() else { return }
        didPin(item)
    }

    /// 新建一个板并把条目放进去。一次保存：存不进去时不会留下一个空板
    func pin(_ item: ClipItem, toNewPinboardNamed name: String) {
        guard canSave(), confirmExists(item) else { return }
        item.pinboard = insertPinboard(named: name)
        guard save() else { return }
        didPin(item)
    }

    private func didPin(_ item: ClipItem) {
        // 板名是索引关键词之一（见 `SpotlightIndexer.keywords`），归属一变就得重写那一条
        SpotlightIndexer.index(item)
        // 固定与否只在小尺寸小组件那一格（最新一条）的图钉上看得见，所以这次刷新多半画面不变。
        // 仍然照发：要判断「这一条是不是最近的那一条」本身就得再查一次库，而固定 / 取消固定
        // 是低频的手动动作，白发几次远好过让那枚图钉一直停在旧状态上。`unpin` 同理。
        refreshWidgets()
        toast.show(String(localized: "Pinned"), symbol: "pin.fill")
        feedback(.success)
    }

    /// 右滑固定：没指定目标时进默认 Pinboard，没有默认就进第一个，一个都没有就现建一个。
    func pinToDefault(_ item: ClipItem) {
        if let board = defaultPinboard() {
            pin(item, to: board)
        } else {
            pin(item, toNewPinboardNamed: String(localized: "Pinboard"))
        }
    }

    func unpin(_ item: ClipItem) {
        guard canSave(), confirmExists(item) else { return }
        item.pinboard = nil
        guard save() else { return }
        SpotlightIndexer.index(item)
        refreshWidgets()
        toast.show(String(localized: "Unpinned"), symbol: "pin.slash")
    }

    /// 返回这一条是不是没有了（本来就已经不在也算）。没删成时条目还在，提示也已经给过了
    @discardableResult
    func delete(_ item: ClipItem) -> Bool {
        guard canSave() else { return false }
        guard confirmExists(item) else { return true }
        // 标识符要在 delete 之前取：save 之后 `persistentModelID` 再也拿不回来，
        // 系统索引里那一条就成了孤儿，点开只剩一句「这条不在了」
        let id = item.persistentModelID
        let imageKey = ClipImages.key(for: item)
        // 撤销要用的也得在 delete 之前抄好
        let removed = RemovedClip(item, imageData: item.kind == .image ? ClipImages.readData(id, in: container) : nil)
        modelContext.delete(item)
        guard save() else { return false }
        ClipImages.forget(imageKey)
        SpotlightIndexer.remove([id])
        refreshWidgets()
        // 这一条数据不全、找不回来时，前面还能撤销的几条照样留着
        let restorable = removed.isRestorable ? RemovedClip.latest(removedClips + [removed]) : removedClips
        if restorable.isEmpty {
            toast.show(String(localized: "Deleted"), symbol: "trash.fill")
        } else {
            offerUndo(restorable)
        }
        feedback(.success)
        return true
    }

    // MARK: - 撤销删除

    /// 刚删掉、还能撤销的。只在那条带「撤销」的提示还在的时候留着，提示一没就放掉：
    /// 里面有整张图片，而且用户删掉的东西不该在内存里长留。总大小也有上限，见 `RemovedClip.latest`
    @ObservationIgnored private var removedClips: [RemovedClip] = []

    /// 提示还没消失又删了一条时，`clips` 是连同前面的一起，一次撤销全部找回。
    /// 提示上写的是还能找回几条：大图删多了最早的几条已经放掉，还有没下载完就删的，都不能算进去
    private func offerUndo(_ clips: [RemovedClip]) {
        // 用插值而不是 `String(format:)`：各语言的单复数在目录里，插值才会按条数挑
        let deleted = clips.count == 1 ? String(localized: "Deleted") : String(localized: "Deleted \(clips.count) clips")
        toast.show(deleted, symbol: "trash.fill",
                   action: .init(title: String(localized: "Undo")) { [weak self] in self?.undoDelete() },
                   onEnd: { [weak self] in self?.removedClips = [] })
        // 排在 show 后面：它会先给上一条收尾，把这里清空
        removedClips = clips
    }

    /// 存进库里才算恢复。没存成就把数据交给 `UndoRetry`：弹框说明原因，一直留到重试成功或用户点「取消」
    private func undoDelete() {
        let clips = removedClips
        guard !clips.isEmpty else { return }
        if let error = restore(clips) {
            // 先接过去再收提示：提示一收，`removedClips` 就清空了
            undoRetry.keep(clips, reason: notSavedText(error))
            toast.dismiss()
        }
    }

    /// 上次撤销没存成的，见 `UndoRetry`
    @ObservationIgnored private(set) lazy var undoRetry = UndoRetry { [weak self] clips in
        guard let self else { return nil }
        return self.restore(clips).map(self.notSavedText)
    }

    /// - Returns: 没存成的原因。nil 就是都回来了
    private func restore(_ clips: [RemovedClip]) -> Error? {
        let items: [ClipItem]
        do {
            try modelContext.prepareToSave()
            items = try RemovedClip.restore(clips, into: modelContext)
        } catch {
            modelContext.undoUnsavedChanges()
            return error
        }
        // 演示数据只在内存里，不往真实的设置里写
        if !launch.useDemoData { CopyoAppGroup.noteRestored(items, in: modelContext) }
        SpotlightIndexer.index(items)
        refreshWidgets()
        toast.show(String(localized: "Restored"), symbol: "arrow.uturn.backward.circle.fill")
        feedback(.success)
        return nil
    }

    /// 清空历史。只删没固定进 Pinboard 的条目，与 Mac 端「清空历史」的口径一致
    func clearHistory() {
        guard canSave() else { return }
        let descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.pinboard == nil })
        guard let items = try? modelContext.fetch(descriptor) else { return sayNotSaved() }
        // 标识符要在 delete 之前收好：save 之后 `persistentModelID` 取不回来，
        // 系统索引里这一整批就成了点不开的孤儿，要等 30 天的过期兜底才消失
        let indexed = items.map(\.persistentModelID)
        let imageKeys = items.filter { $0.kind == .image }.map(ClipImages.key(for:))
        for item in items { modelContext.delete(item) }
        guard save() else { return }
        imageKeys.forEach(ClipImages.forget)
        SpotlightIndexer.remove(indexed)
        // 清空多半是为了抹掉敏感内容，主屏上不能还留着它
        refreshWidgets()
        toast.show(String(localized: "History cleared"), symbol: "trash.fill")
    }

    func shareItems(for item: ClipItem) -> [Any] {
        ClipboardWriter.shareItems(for: item)
    }

    // MARK: - Pinboard

    func pinboards() -> [Pinboard] {
        let descriptor = FetchDescriptor<Pinboard>(sortBy: [SortDescriptor(\.sortIndex), SortDescriptor(\.createdAt)])
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    func defaultPinboard() -> Pinboard? {
        let boards = pinboards()
        if let name = IOSSettings.defaultPinboardName,
           let match = boards.first(where: { $0.name == name }) {
            return match
        }
        return boards.first
    }

    /// 没存成时返回 nil，提示已经给过了
    func createPinboard(named name: String, iconName: String? = nil, colorHex: String? = nil) -> Pinboard? {
        guard canSave() else { return nil }
        let board = insertPinboard(named: name, iconName: iconName, colorHex: colorHex)
        guard save() else { return nil }
        toast.show(String(localized: "Pinboard created"), symbol: "pin.fill")
        return board
    }

    /// 改图标与颜色。这两样没有成功提示，改完当场就看得到
    func setAppearance(of board: Pinboard, iconName: String? = nil, colorHex: String? = nil) {
        guard canSave(), confirmExists(board) else { return }
        if let iconName { board.iconName = iconName }
        if let colorHex { board.colorHex = colorHex }
        save()
    }

    func rename(_ board: Pinboard, to newName: String) {
        guard canSave(), confirmExists(board) else { return }
        let oldName = board.name
        board.name = newName
        guard save() else { return }
        // 默认板设置按名字匹配，改名不跟着迁移的话这个板就悄悄不再是默认板了
        if IOSSettings.defaultPinboardName == oldName {
            IOSSettings.defaultPinboardName = newName
        }
        // 板名是 Spotlight 的索引关键词之一，改完要把这个板里的条目重新索引一遍——
        // 不补的话系统搜索里搜旧板名照样能搜到这些条目、搜新板名反而搜不到，
        // 而且要一直错到下一次整库续期（`SpotlightIndexer.refreshInterval`，两周）
        SpotlightIndexer.index(board.items ?? [])
        toast.show(String(localized: "Renamed"), symbol: "pencil")
    }

    private func insertPinboard(named name: String, iconName: String? = nil, colorHex: String? = nil) -> Pinboard {
        let nextIndex = (pinboards().map(\.sortIndex).max() ?? -1) + 1
        let board = Pinboard(name: name, sortIndex: nextIndex, iconName: iconName, colorHex: colorHex)
        modelContext.insert(board)
        return board
    }

    /// 任意界面的「新建 Pinboard…」：先切到 Pinboard 标签，再让列表把 Alert 弹出来。
    /// iPhone 上这样点完就能看到输入框；iPad 侧栏没有「列表」这个选中项，
    /// Alert 会等到用户下次打开 Pinboard 列表时才出现。
    func requestNewPinboard() {
        selectedTab = .pinboard
        presentsNewPinboard = true
    }

    /// 返回有没有删成。没删成时板和里面的条目都原样还在
    @discardableResult
    func delete(_ board: Pinboard) -> Bool {
        guard canSave(), confirmExists(board) else { return false }
        let id = board.persistentModelID
        let name = board.name
        // 关系是 nullify：删板不删条目，条目回到历史。
        // 所以这里**不能**把它们从索引里删掉，要反过来重索引一遍：索引里记着板名
        // （见 `SpotlightIndexer.keywords`），板没了那几条的关键词就是错的。
        // 名单要在删板之前收好，删完 `board.items` 就没了。
        let released = board.items ?? []
        modelContext.delete(board)
        guard save() else { return false }
        // 默认板设置存的是名字，删掉后不清就会匹配到别的同名板
        if name == IOSSettings.defaultPinboardName {
            IOSSettings.defaultPinboardName = nil
        }
        SpotlightIndexer.index(released)
        // 小组件那一份取的是「不带任何条件的最新 N 条」，固定与否本来就都在里面，
        // 而 nullify 既不删条目也不改 `createdAt`，所以**换不了人**。
        // 要刷是因为 `ClipSnapshot.isPinned` 变了——小尺寸上那枚图钉该没了。
        refreshWidgets()
        leaveSidebarSelection(of: id)
        toast.show(String(localized: "Pinboard deleted"), symbol: "trash.fill")
        return true
    }

    /// iPad 分栏：侧栏还选着已经没了的板的话，detail 列会继续拿着一个已失效的模型对象重算 body，
    /// 读 name / items 时命中 SwiftData 的「model instance was invalidated」。复位到历史。
    private func leaveSidebarSelection(of id: PersistentIdentifier) {
        guard sidebarSelection == .pinboard(id) else { return }
        sidebarSelection = .history(nil)
        selectedTab = .history
    }

    // MARK: - 设置

    func completeOnboarding() {
        IOSSettings.onboardingCompleted = true
        // 首次启动时引导盖在屏幕上，通道 A 的例行采集被门禁挡掉，「只记账不读取」那一步也就没做。
        // 不在这里补记的话，用户看完引导出去复制的**第一条**会被当成「首次运行」只记账、不入库——
        // 刚被告知「回到 Copyo 就会自动保存」，第一次试就失败。读 changeCount 不会弹授权框
        if IOSSettings.lastPasteboardChangeCount == nil {
            capture.markSeen()
        }
        withAnimation(CopyoTheme.springAnimation) { showsOnboarding = false }
    }

    /// 改小历史上限前要用户点头的那一问。上限要等点了头才写下，取消就等于什么都没发生
    struct HistoryLimitRequest: Equatable {
        let limit: Int
        /// 会被删掉多少条（固定的不算）。0 = 这台设备上还没有要删的，但其他设备上更早的内容会按新上限删
        let clipsToDelete: Int
    }
    private(set) var historyLimitRequest: HistoryLimitRequest?
    /// 确认框开着没有。与上面那一条分开：框收起的动画里标题还要用到条数，一起清掉会闪成「0 条」
    var asksAboutHistoryLimit = false

    /// 用户在设置里选了一个上限：现在就要删东西，或者改小之后会删到别的设备上的，先问
    /// （`HistoryRetention.asksBeforeChanging`）。其他情况直接生效
    func requestHistoryLimit(_ limit: Int) {
        do {
            // 「不限」不用删东西，也要先过这一关：设置和历史在同一块盘上，盘满时设置同样写不进去，
            // 界面上看着是「不限」，过几秒读回来还是旧上限，下一次保存照样删。
            // 其他上限要先过这一关再数：没撤干净的清空还算着数，会数成 0 条，不问就往下删了
            try modelContext.prepareToSave()
            guard limit != HistoryRetention.unlimited else {
                IOSSettings.historyLimit = limit
                return
            }
            let count = try ClipSaver.overflowCount(forLimit: limit, restored: CopyoAppGroup.restoredClips, in: modelContext)
            guard !HistoryRetention.asksBeforeChanging(to: limit, from: IOSSettings.historyLimit, clipsToDelete: count,
                                                       deletionsReachOtherDevices: deletionsReachOtherDevices) else {
                historyLimitRequest = HistoryLimitRequest(limit: limit, clipsToDelete: count)
                asksAboutHistoryLimit = true
                return
            }
            applyHistoryLimit(limit)
        } catch {
            // 数不出会删几条就不能动手
            sayNotSaved(error)
        }
    }

    /// 这台设备上的删除会不会传到别的设备。只看开关不够：刚关掉、还没重开时镜像仍挂着，
    /// 照样传出去；刚打开、还没重开时，这次的删除会在下次启动后补传
    var deletionsReachOtherDevices: Bool {
        syncStatus.cloudKitActive || (IOSSettings.cloudSyncEnabled && CloudKitEntitlement.isPresent)
    }

    /// 打开 iCloud 同步前要不要先问，要问的话返回用户选过的上限。
    ///
    /// 选过上限的设备一打开同步，下一次保存就会按这个上限清，其他设备上更早的内容也跟着没了。
    /// 规则与 Mac 版 `HistoryLimit.confirmTurningOnICloud` 相同：没选过、选的是「不限」不问；
    /// 这份构建没有 iCloud 权限时反正传不出去，也不问
    static func limitToConfirmForSync(chosen: Int?) -> Int? {
        guard let chosen, chosen > 0, CloudKitEntitlement.isPresent else { return nil }
        return chosen
    }

    /// 会删东西的地方都要带上的那句：其他设备上也会一起删。传不出去时是 nil
    var otherDevicesNote: String? {
        guard deletionsReachOtherDevices else { return nil }
        // 开关已经关了，但镜像要到重开才真的停。这时说「同步已开启」与眼前的开关对不上
        guard IOSSettings.cloudSyncEnabled else {
            return String(localized: "iCloud keeps syncing until you reopen Copymunk, so they will be deleted from your other devices too.")
        }
        return String(localized: "iCloud Sync is on, so they will be deleted from your other devices too.")
    }

    /// 用户在确认框里点了删除。框开着的时候 iCloud 可能又同步进来一批，所以再数一次：
    /// 比框里写的多就用新的条数重新问，用户同意的不是这个数
    func confirmHistoryLimit(_ request: HistoryLimitRequest) {
        if (try? modelContext.prepareToSave()) != nil,
           let count = try? ClipSaver.overflowCount(forLimit: request.limit, restored: CopyoAppGroup.restoredClips, in: modelContext),
           count <= request.clipsToDelete {
            return applyHistoryLimit(request.limit)
        }
        // 等这个框收起来再弹，点按钮的当下它还没关
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            requestHistoryLimit(request.limit)
        }
    }

    /// 立刻生效，不必等下一次采集。会删东西，界面走 `requestHistoryLimit(_:)`
    private func applyHistoryLimit(_ limit: Int) {
        guard canSave() else { return }
        do {
            SpotlightIndexer.remove(try ClipSaver.enforceHistoryLimit(limit, restored: CopyoAppGroup.restoredClips, in: modelContext))
        } catch {
            // 没删成就不能把上限也改了：设置写着 100、库里还是 600 条
            modelContext.undoUnsavedChanges()
            sayNotSaved(error)
            return
        }
        IOSSettings.historyLimit = limit
        // 这里**故意不刷新小组件**：上限清理删的永远是最旧的那一批，而上限的可选值最小是 100
        //（见 `IOSSettings.historyLimitOptions`），小组件显示的最近 1 / 4 条一条都动不到。
        // 发一次注定画面不变的刷新，白占 WidgetKit 每天那四五十次的配额。
    }

    /// 拨 iCloud 同步开关。没存成就不改，提示已经给过。
    ///
    /// 设置和历史在同一块盘上，盘满时设置写不进文件，也不报错：界面上看着关了，
    /// 下次打开又是开的，以为只留在这台设备上的内容会接着上传。所以先确认写得进去
    @discardableResult
    func setCloudSync(_ enabled: Bool) -> Bool {
        guard canSave() else { return false }
        IOSSettings.cloudSyncEnabled = enabled
        return true
    }

    /// 设置页的系统搜索开关。没存成就不改，也不动索引，理由同 `setCloudSync(_:)`：
    /// 清空了索引、开关却没关上的话，下次打开又会把整个历史写回去。
    ///
    /// 开 → 把现有历史整库写进索引（对账那条路自己会判断出「账本是空的，该整库重建」）；
    /// 关 → **立刻**清空索引。「以后不再加」不等于「现在看不到」，用户按下这一下要的是后者。
    func setSpotlightIndexing(_ enabled: Bool) {
        guard canSave() else { return }
        IOSSettings.spotlightIndexingEnabled = enabled
        spotlightTask?.cancel()
        spotlightTask = nil
        // 演示 / 截图模式一律不碰真实索引（`SpotlightIndexer.isSuspended` 也挡了一道，
        // 这里再挡是为了连轻提示都不要出现在截图里）
        guard !launch.useDemoData else { return }
        guard enabled else {
            SpotlightIndexer.disable()
            lastSpotlightReconcile = nil
            toast.show(String(localized: "Removed from system search"), symbol: "magnifyingglass", kind: .info)
            return
        }
        toast.show(String(localized: "Adding clips to system search"), symbol: "magnifyingglass", kind: .info)
        spotlightTask = Task { @MainActor in
            // 只有跑完整趟才记时刻：中途被取消（用户又把开关拨回去、或回前台触发了新一轮）
            // 时账本没写全，记成功会让下面那道 5 分钟节流把没建完的那一截一直挡在外面。
            if await SpotlightIndexer.reconcile(in: modelContext) {
                lastSpotlightReconcile = Date()
            }
        }
    }

    // MARK: - 系统搜索

    /// Spotlight 结果被点开。`NSUserActivity` 里带的就是我们写进索引的那个 `uniqueIdentifier`。
    ///
    /// 历史页的 `@Query` 现在是**带条件**的（类型 + 搜索词），用户点进来的那一条很可能
    /// 根本不在 `items` 里，所以不能去可见列表里找它——由 `clip(with:)` 走上下文取回。
    /// 顺手把筛选与搜索词清掉：否则从详情页退回来是一张搜不到这条内容的列表，看着像数据丢了。
    ///
    /// `selectSidebar` 一次对齐标签、侧栏选中与类型筛选三者。iPad 上只写 `selectedTab`
    /// 是不够的——`delete(_ board:)` 记着的正是「侧栏停在失效选中上」引发的
    /// 「model instance was invalidated」，这里同样要求两套导航状态一致。
    func openClipFromSpotlight(_ activity: NSUserActivity) {
        guard let raw = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let id = SpotlightIndexer.modelID(from: raw) else { return }
        closePopups()
        selectSidebar(.history(nil))
        // iPad 的搜索框绑在侧栏上，只清 searchText 的话侧栏里那行字还在
        sidebarSearchText = ""
        // 立刻落防抖值：这一帧之后界面就要按「无筛选」重建 @Query，不能再等 250ms
        applySearchText("")
        pendingDetailItemID = id
    }

    private func closePopups() {
        pageJumps += 1
        presentsNewPinboard = false
        asksAboutHistoryLimit = false
        // 系统的分享面板没有可以关掉它的绑定，只能从 UIKit 收
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            var top = scene.keyWindow?.rootViewController
            while let next = top?.presentedViewController {
                // 对打开它的那一方说。对它自己说的话，上面又开了一层（存储到文件）时只会收掉上面那层
                if next is UIActivityViewController { next.presentingViewController?.dismiss(animated: false); break }
                top = next
            }
        }
    }

    /// 按标识符取回条目。nil 就是真的没有了（已删除，或换过 store 文件）；库读不出来时抛错，不能当成没有。
    ///
    /// **不能用 `modelContext.model(for:)`**：它返回的是非可选值，条目已删时给的是一个失效实例
    /// 而不是 nil，详情页一读属性就撞上 SwiftData 的「model instance was invalidated」——
    /// `SplitDetailColumn` 对 Pinboard 记的是同一条教训。
    func clip(with id: PersistentIdentifier) throws -> ClipItem? {
        var descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        if let match = try modelContext.fetch(descriptor).first { return match }
        // 兜底整库扫一遍：按标识符建的 predicate 一旦翻译不出来就是「一条都不匹配」，
        // 静默退化成「这条不见了」。这一支只在上面没命中时才跑，而没命中本来就是少数情况。
        return try modelContext.fetch(FetchDescriptor<ClipItem>()).first { $0.persistentModelID == id }
    }

    // MARK: - 主屏小组件

    /// 库变了：让小组件重取一次时间线，并把**此刻**的同步状态抄进 App Group。
    ///
    /// 状态要顺路抄过去，是因为小组件进程问不出来——`CopyoWidgets.entitlements` 里只有 App Group，
    /// 没有 iCloud 容器也没有 `aps-environment`，`CKContainer` 在那边一句都问不了。
    /// 抄在这一刻而不是另起一条对 `syncStatus` 的订阅：小组件马上就要按这一刻的库内容重画，
    /// 两个值取自同一个瞬间，它头上那句「已同步」说的才是这批内容的状态。
    ///
    /// 代价写明白：分享扩展与 `SaveContentIntent` 写库时主应用没有运行，那两条路只刷新时间线、
    /// 抄不了状态。所以 `CopyoAppGroup.widgetSyncState` 自带有效期，过期就返回 nil、
    /// 小组件干脆不显示那一格。
    /// - Parameter newestClipAt: 这次变更之后最新条目的时刻，知道就传——
    ///   传了 `refreshWidgetsIfLibraryChanged` 下次回前台才不会把同一份变更当成新的再刷一遍。
    private func refreshWidgets(newestClipAt: Date? = nil) {
        // 演示 / 截图模式在这里**必须再挡一道**：`WidgetRefresher.isSuspended` 只拦刷新请求，
        // 拦不住下面那行写 UserDefaults。而它写的是 `CopyoAppGroup.defaults`（真实 suite），
        // 不是 `-demoData` 换过的那个一次性演示 suite——截图跑的往往是 `-localOnly`，
        // 一路写下来就把开发者本人的小组件钉在「未同步」上，而且要钉满一个有效期。
        // LaunchOptions 承诺的是「全部只影响演示状态、不改任何持久化设置」。
        //
        // `-localOnly` 要**单独挡**：它和 `-demoData` 是两个互不相干的开关，
        // 离线冒烟与没有 iCloud 账号的 CI 跑的正是「只加 -localOnly」这一种。
        // 那种启动下 `currentWidgetSyncState` 会算出 `.off` 并写进真实 suite，
        // 开发者本人主屏上的小组件就被钉在「未同步」，还要钉满 24 小时的有效期。
        guard !launch.useDemoData, !launch.localOnly else { return }
        if let newestClipAt { lastWidgetNewestClipAt = newestClipAt }
        // 还没落定（iCloud / 同步中）时不动那一格：写 nil 会把上次的结果连同时间戳一起抹掉
        if let resolved = currentWidgetSyncState { CopyoAppGroup.widgetSyncState = resolved }
        WidgetRefresher.reloadRecentClips()
    }

    /// 上一次刷新小组件时，库里最新那条的时刻。**只存在内存里**，所以每次冷启动都会对一次——
    /// 进程不在的这段时间里正是最可能有东西镜像进来的时候。
    @ObservationIgnored private var lastWidgetNewestClipAt: Date?

    /// 回前台时补一次刷新。
    ///
    /// **这是 Mac 上复制的内容进入小组件的唯一通路。** 那些条目是 CloudKit 镜像进来的，
    /// 在应用这一侧一个调用点都没有——`SpotlightIndexer.reconcile` 记的是同一件事。
    /// 少了这一步，「Mac 剪贴板随身带着」这条主线上的内容永远进不了主屏那一格：
    /// 用户在 Mac 上复制、拿起手机，小组件还停在上次自己在手机上存的那条上。
    ///
    /// 先查一次最新条目再决定发不发。`fetchLimit = 1` 的查询比一次注定画面不变的刷新便宜得多，
    /// 而回前台是个高频事件，无条件刷会把 WidgetKit 每天那四五十次配额直接吃光。
    ///
    /// 只看「最新那条变没变」，所以 Mac 上删掉一条**不是最新的**内容时，中尺寸上那一格会留到
    /// 下一次真正的变更为止。要做全也只能像 `SpotlightIndexer.reconcile` 那样整库对账，
    /// 而那是为了「删掉的验证码不能留在锁屏搜索里」才值得的代价，这里没有那个量级的风险。
    private func refreshWidgetsIfLibraryChanged() {
        var descriptor = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = 1
        let newest = (try? modelContext.fetch(descriptor))?.first?.createdAt
        guard newest != lastWidgetNewestClipAt else { return }
        lastWidgetNewestClipAt = newest
        refreshWidgets()
    }

    /// 账号状态解析回来之后补抄一次同步状态。
    ///
    /// `SyncStatusMonitor.init` 在账号查询回来之前一律给「同步中」——那是一次异步查询，
    /// 而同一次激活里 `refreshWidgetsIfLibraryChanged()` 是**同步**跑完的：冷启动时
    /// `lastWidgetNewestClipAt` 还是 nil，只要库非空就必定刷一次，于是抄进 App Group 的
    /// 正是那个还没落定的「同步中」。此后只有本机库发生变更才会再抄一次，
    /// 而「只在 Mac 上复制、手机只用来看」恰恰是这个小组件最主要的用法，那条路上
    /// 一次本机变更都没有——不补这一下，同步一切正常的用户在中尺寸小组件上
    /// 永远看到「同步中…」，直到 24 小时有效期把那一格整个抹掉。
    ///
    /// 只在值真的变了才写并重取时间线：回前台是高频事件，WidgetKit 每天那四五十次
    /// 后台刷新配额经不起每次激活都花一次。
    private func refreshWidgetSyncStateIfResolved() {
        guard !launch.useDemoData, !launch.localOnly else { return }
        // 还没落定（中性的「iCloud」）就不抄：小组件那一格只有三个词，没有「等第一次同步」
        guard let resolved = currentWidgetSyncState else { return }
        guard CopyoAppGroup.widgetSyncState != resolved else { return }
        CopyoAppGroup.widgetSyncState = resolved
        WidgetRefresher.reloadRecentClips()
    }

    /// 胶囊的状态压成小组件那一格放得下的词。`.off` 的具体原因（没登录 / 关了开关 /
    /// 这份构建没签 entitlement）在小组件上摆不下，一律并成「未同步」。
    ///
    /// **只抄落定的结果**（已同步 / 未同步）。「iCloud」还没有结论；「同步中」是转瞬即逝的，
    /// 抄过去就可能在主屏上一挂一整天——小组件的时间线不会跟着它每秒刷新
    private var currentWidgetSyncState: WidgetSyncState? {
        switch syncStatus.status {
        case .idle, .syncing: nil
        case .synced: .synced
        case .off: .off
        }
    }

    // MARK: - 内部

    /// 对账：拿库里的实际内容和账本对一遍，补上 CloudKit 镜像带来的新增与删除——
    /// 那两类变更在应用这一侧没有任何调用点可挂（见 `SpotlightIndexer.reconcile`）。
    private func reconcileSpotlightIfNeeded() {
        guard SpotlightIndexer.isEnabled else { return }
        if let last = lastSpotlightReconcile,
           Date().timeIntervalSince(last) < Self.spotlightReconcileInterval { return }
        spotlightTask?.cancel()
        spotlightTask = Task { @MainActor in
            // 同上：没跑完就不记，让下一次回前台重来一趟
            if await SpotlightIndexer.reconcile(in: modelContext) {
                lastSpotlightReconcile = Date()
            }
        }
    }

    /// 存盘。没存成就把这次的改动全部撤掉再提示，返回 false：调用方必须就此打住，不能再报成功。
    /// 不撤的话界面上已经是改过的样子，而主上下文会自动保存——等故障过去，
    /// 刚说过「没存成」的删除反而悄悄生效
    @discardableResult
    private func save() -> Bool {
        do {
            try modelContext.save()
            return true
        } catch {
            modelContext.undoUnsavedChanges()
            sayNotSaved(error)
            return false
        }
    }

    /// 要改库里的东西，先过这一关，不行就提示并返回 false。必须排在最前面，
    /// 见 `ModelContext.prepareToSave()`
    private func canSave() -> Bool {
        do {
            // 历史打不开时用的是内存库，看不出空间满没满
            if isLibraryUnavailable, isDiskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try modelContext.prepareToSave()
            return true
        } catch {
            sayNotSaved(error)
            return false
        }
    }

    private func sayNotSaved(_ error: Error? = nil) {
        toast.show(notSavedText(error),
                   symbol: "exclamationmark.triangle.fill", kind: .warning, long: true)
    }

    private func notSavedText(_ error: Error?) -> String {
        (error as? CocoaError)?.code == .fileWriteOutOfSpace || isDiskFull ? Self.outOfStorage : Self.notSaved
    }

    /// 现在盘上还写不写得下。上面的 `isStorageFull` 是库打不开那一刻记下的
    private var isDiskFull: Bool {
        guard isLibraryUnavailable else { return (try? CopyoStore.ensureNotFull(for: modelContext)) == nil }
        // 要去真正的库旁边试。空间满到连库的目录都建不出来时没有它的位置，就在共享容器里试
        let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: CopyoStore.appGroupIdentifier)
        guard let url = brokenStoreURL ?? shared?.appendingPathComponent(CopyoStore.storeName) else { return false }
        return CopyoStore.isStorageFull(at: url)
    }

    /// 看不到轻提示的地方（引导页盖在上面）自己写出来的那句
    var notSavedReason: String { notSavedText(nil) }

    private static var notSaved: String { String(localized: "Couldn't save") }
    private static var outOfStorage: String {
        String(localized: "This device is out of storage. Free up some space, then try again.")
    }

    private func feedback(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        // 演示 / 截图时不震，模拟器上也没有触感引擎
        guard !launch.useDemoData else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}

private extension PersistentIdentifier {
    /// `-demoScreen pinboard-content` 需要一个具体的板；样例数据刚灌完，取第一个即可。
    /// 一个板都没有时返回 nil，调用方回落到历史。
    static func firstPinboardID(in context: ModelContext) -> PersistentIdentifier? {
        var descriptor = FetchDescriptor<Pinboard>(sortBy: [SortDescriptor(\.sortIndex)])
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.persistentModelID
    }
}

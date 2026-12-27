import CopyoCore
import GameController
import SwiftData
import SwiftUI

/// 历史主屏（设计 01 / 01b–01g，以及 09 的网格部分）。
/// 外部只依赖 `HistoryScreen(kindFilter:)`：iPad 侧栏选中某个类型时把它传进来。
///
/// 这一层只做一件事：把筛选条件（类型、防抖后的关键词、排序）从 environment 里取出来，
/// 交给 `HistoryContent` 的 init。拆两层是被 `@Query` 逼的——动态 predicate 只能在 init 里建，
/// 而 init 里读不到 environment。
///
/// 关键词一路上有两个值，别弄混：输入框绑的是 `model.searchText`，真正驱动取数的是防抖 250ms
/// 之后的 `model.debouncedSearchText`（见 `AppModel.scheduleSearchDebounce`）。打字时两层 body
/// **都不重跑**——`HistoryContent.body` 只用 `$model.searchText` 组一个 Binding，而 `@Bindable`
/// 的投影从不**读**值，也就登记不了观察；这一层更是从头到尾没碰过 `searchText`。重跑的只有
/// 搜索框自己。防抖落地时重跑的反而是**这一层**（只有它读 `debouncedSearchText`），把新的
/// `query` 传下去，顺带让 `HistoryContent.init` 重建一次 `@Query`。
/// 所以「不会每个字母重建一次 `@Query`」是防抖挡下来的，不是拆两层挡下来的。
struct HistoryScreen: View {

    /// iPad 侧栏传入的类型筛选；nil 表示由页内 chips 决定
    var kindFilter: ClipKind?

    @Environment(AppModel.self) private var model

    /// iPad detail 列导航栏右侧的排序菜单写的就是这个键；
    /// iPhone 上没有排序入口，值恒为默认的「按时间」，与 @Query 的顺序一致。
    @AppStorage(ClipSortOrder.storageKey, store: IOSSettings.defaults)
    private var sortRaw = ClipSortOrder.time.rawValue

    var body: some View {
        HistoryContent(kindFilter: kindFilter,
                       activeKind: kindFilter ?? model.kindFilter,
                       query: model.debouncedSearchText,
                       sortOrder: ClipSortOrder(rawValue: sortRaw) ?? .time)
    }
}

// MARK: - 正文

/// 一个界面同时服务 iPhone 双列与 iPad 三列：列数、内边距、是否显示筛选 chips、
/// 是否接管硬件键盘全部由「当前布局是不是 regular」这一条推出来，不再分两套视图——
/// 两套视图迟早会在卡片手势这类细节上走形。（底部快捷键提示条另外还要真接着键盘才出现。）
private struct HistoryContent: View {

    private struct PendingDetail: Equatable {
        let id: PersistentIdentifier?
        let kind: ClipKind?
    }

    /// iPad 侧栏传入的类型筛选。只用来决定内容区标题——实际筛选看 `activeKind`
    let kindFilter: ClipKind?
    /// 真正生效的类型筛选：侧栏传进来的优先，否则是页内 chips 选的
    let activeKind: ClipKind?
    /// 防抖之后的搜索词（已 trim）。`@Query` 的 predicate 就是用它建的，
    /// 与输入框绑的 `model.searchText` 不是同一个值
    let query: String
    let sortOrder: ClipSortOrder

    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 分栏 detail 列会把它设成 true。不能只看自己有多宽：
    /// iPad Pro 11 竖屏的 detail 列只有约 545pt，「宽 ≥ 600」在那台机器上恒为假，
    /// 于是筛选 chips 与侧栏分类会同时出现且互相矛盾、⌘F 双重注册、三列网格与快捷键提示条都不生效。
    @Environment(\.copyoIsSplitDetail) private var isSplitDetail

    /// 已经按类型与关键词筛过的条目，顺序是时间倒序
    @Query private var items: [ClipItem]
    /// 只为「整库是不是一条都没有」而存在的探针，取 1 条就够。
    /// 不能拿 `items.isEmpty` 判——它是筛过的，搜不到东西时也会空，
    /// 那时候该出「无结果」，不是「还没有任何内容」的引导空态。
    @Query private var libraryProbe: [ClipItem]
    @Query(sort: [SortDescriptor(\Pinboard.sortIndex), SortDescriptor(\Pinboard.createdAt)])
    private var boards: [Pinboard]

    /// 当前动态字体相对默认档的倍率，传给 `ClipCard.estimatedHeight` 用。
    /// 不传的话放大档位下每张卡都被低估同一个比例，瀑布流两列会明显错开。
    @ScaledMetric(relativeTo: .subheadline) private var typeScale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 卡片 → 详情的 zoom 转场源
    @Namespace private var zoomNamespace

    /// 滚动视图的可见尺寸，用来推列数与卡片宽度
    @State private var viewportSize: CGSize = .zero
    /// 同步胶囊完整显示要多宽。iOS 27 自绘大标题时用，见 `HistoryLargeTitle`
    @State private var syncPillWidth: CGFloat = 0
    /// 标签栏此刻是不是在屏幕底部（见 body 里量安全区那一处）
    @State private var tabBarAtBottom = true
    /// 硬件键盘焦点所在的条目
    @State private var focusedItemID: PersistentIdentifier?
    /// 刚插入的条目短暂带焦点环（设计 01d，0.8s 后消失）
    @State private var highlightRingID: PersistentIdentifier?
    /// 这一轮高亮的 token：熄灭计时只熄自己这一轮，不熄紧接着的下一轮（同一条连存两次时 ID 一样）
    @State private var highlightRingToken: UUID?
    @State private var isOnScreen = false
    @State private var listAtTop = true
    @State private var detailItem: ClipItem?
    @State private var previewItem: ClipItem?
    /// 正在被拖走的条目：原位留一张 35% 的影子（设计 09 的 ghost 卡）
    @State private var draggingItemID: PersistentIdentifier?
    /// 最近一张备好了拖动预览的，真的拖起来时就是它
    @State private var preparedDragID: PersistentIdentifier?
    /// 那一张在窗口里的位置，还没量到时是 nil
    @State private var preparedDragFrame: CGRect?
    /// 一个 Pinboard 都没有时，右滑固定 / 菜单新建都会先弹这个输入框（设计 03c 的形态）
    @State private var showsNewBoardAlert = false
    @State private var newBoardName = ""
    @State private var pendingPinItem: ClipItem?
    @State private var didApplyDemoRoute = false
    /// 空态「怎样保存剪贴板」直接推到指引页（设计 04c），不是只把标签切到设置总览
    /// 和设置页一样用 `item:` 推。用 `isPresented:` 时，电脑或手机忙起来 iOS 27 会反复重算那一页，
    /// 主线程能停几十秒（2026-12-26 模拟器实测）
    @State private var guide: Guide?
    private enum Guide { case howToSave }
    /// 搜索栏是否处于激活态（取消按钮出现、大标题收起）。截图路由 history-search 靠它进 01f
    @State private var searchPresented = false
    /// 此刻有没有接着硬件键盘，只决定底部快捷键提示条出不出现——键盘处理本身不看它。
    /// 冷启动时 `coalesced` 常常还是 nil，键盘要稍后才发 DidConnect，所以初值与通知两头都要。
    /// 不用 UIKit：它没有公开的「硬件键盘已连接」状态，GameController 是唯一的公开途径。
    @State private var hardwareKeyboardAttached = Self.isHardwareKeyboardAttached

    @FocusState private var searchFocused: Bool
    @FocusState private var gridFocused: Bool

    init(kindFilter: ClipKind?, activeKind: ClipKind?, query: String, sortOrder: ClipSortOrder) {
        self.kindFilter = kindFilter
        self.activeKind = activeKind
        self.query = query
        self.sortOrder = sortOrder
        // 排序一律交给库：`.kind` / `.source` 之后再在内存里重排一次（见 `visibleItems`），
        // 但先按时间取回来能保证同一维度内的相对顺序稳定，不会每次刷新都跳。
        _items = Query(filter: ClipQuery.predicate(kind: activeKind, query: query),
                       sort: \ClipItem.createdAt,
                       order: .reverse)
        var probe = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\ClipItem.createdAt, order: .reverse)])
        probe.fetchLimit = 1
        _libraryProbe = Query(probe)
    }

    private var queryError: Error? {
        _items.fetchError ?? _libraryProbe.fetchError ?? _boards.fetchError
    }

    /// 修饰符按原来的先后分成几段。写在一条链里时，编译器推断类型要六秒，Xcode 26.3 直接放弃
    var body: some View {
        // 求值一次往下传：键盘处理、焦点移动、删除后找邻居都要这份列表，
        // 各自再算一遍就是每次按键重跑一遍 filter + sort。
        let visible = visibleItems
        return withUpdates(withPresentations(withBars(withInput(withPlacement(page(visible)), visible))))
    }

    private func page(_ visible: [ClipItem]) -> some View {
        ScrollView { rows(visible) }
            .scrollDismissesKeyboard(.interactively)
            .background(CopyoTheme.bgGrouped)
            // 设计 3.12 的 fade：从**屏幕底边**往上 140pt，60% 处到 92% 背景色，
            // 让最后一张卡片是「淡出」而不是被标签栏硬切一刀。iPad 分栏（设计 09）换成底部快捷键条
            // 那一版：150pt，45% 处起为实心底，提示文字后面永远没有能读的字。
            //
            // `ignoresSafeArea` 必须挂在外层全尺寸的容器上：原来挂在 140pt 的渐变自己身上，
            // 渐变先按安全区底边（标签栏上沿）定位、再被拉进标签栏与 home indicator 那一段，
            // 实际高了七十多点，标签栏上方好几行字、色块都被洗淡——纯色 #FF9F0A 看上去成了渐变色。
            .overlay { bottomFade }
    }

    private func rows(_ visible: [ClipItem]) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 0) {
            // 列表顶端的零高标记：它在滚动视图坐标里的位置就是「滚了多远」。
            // 用来判断自动存下的新条目（插在最前面）此刻看不看得见，见 `reportOnScreen`
            Color.clear
                .frame(height: 0)
                .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY > -40 } action: { atTop in
                    listAtTop = atTop
                    reportOnScreen()
                }
            if isRegularLayout {
                // 设计 09 的内容区标题：28 Bold 画在内容里，不是导航栏的 34pt 大标题
                Text(columnTitle)
                    .font(.system(.title, weight: .bold))
                    .foregroundStyle(CopyoTheme.label)
                    .padding(.top, 4)
            }
            if showsFilterChips {
                HistoryFilterChips(selection: $model.kindFilter)
                    .padding(.top, chipsTopInset)
            }
            if model.pasteBannerVisible {
                PasteBanner(saved: model.pasteBannerSaved,
                            onPaste: { model.handlePasteControl(itemProviders: $0) },
                            onDismiss: { model.dismissPasteBanner() })
                .padding(.top, 14)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if model.allowPasteTipVisible {
                AllowPasteTip(onOpenSettings: { model.openedPasteSettingsFromTip() },
                              onDismiss: { model.dismissAllowPasteTip() })
                .padding(.top, 14)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if isSearching {
                Text(resultCountText(visible))
                    .font(CopyoTheme.Fonts.footnote)
                    .foregroundStyle(CopyoTheme.labelSecondary)
                    .padding(.top, 14)
            }
            content(visible)
                // 空态自己按可见高度居中，再加 16 会把整块往下推（设计 01b 的空态比中线略高）
                .padding(.top, isLibraryEmpty ? 0 : 16)
        }
        .padding(.horizontal, pageInset)
        .padding(.bottom, bottomContentInset)
    }

    @ViewBuilder
    private var bottomFade: some View {
        if !isRegularLayout {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(stops: [
                    .init(color: CopyoTheme.bgGrouped.opacity(0), location: 0),
                    .init(color: CopyoTheme.bgGrouped.opacity(0.92), location: 0.6),
                    .init(color: CopyoTheme.bgGrouped.opacity(0.92), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: 140)
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
            // iPhone Duo 外屏的标签栏在侧边，底下没有东西要让，再盖一层只会把卡片洗白
            .opacity(tabBarAtBottom ? 1 : 0)
        } else {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(stops: [
                    .init(color: CopyoTheme.bgGrouped.opacity(0), location: 0),
                    .init(color: CopyoTheme.bgGrouped.opacity(0.92), location: 0.3),
                    .init(color: CopyoTheme.bgGrouped, location: 0.45)
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: 150)
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
            // 空库又没有快捷键提示要衬时不画：大字号滚到底，它会把最后一颗按钮的末行洗淡
            .opacity(isLibraryEmpty && !hardwareKeyboardAttached ? 0 : 1)
        }
    }

    /// 量尺寸、看标签栏在哪一边、报告历史页在不在屏幕上
    private func withPlacement(_ content: some View) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
            // 没有公开接口能直接问标签栏在哪一边，只能从安全区看。底部只剩 home indicator 时最多 34，
            // 标签栏在底部至少再多 49；在侧边时（iPhone Duo 外屏）那一侧有 84，横屏的刘海最多 62。
            // 两边都看不出来就不改：进出详情页时标签栏会消失一阵，那不等于它换了位置，渐隐不该跟着闪
            .onGeometryChange(for: Bool?.self) { proxy in
                let insets = proxy.safeAreaInsets
                if insets.bottom > 40 { return true }
                return max(insets.leading, insets.trailing) > 70 ? false : nil
            } action: { atBottom in
                if let atBottom { tabBarAtBottom = atBottom }
            }
            // 告诉 AppModel 历史页此刻在不在屏幕上、按什么筛、是否停在顶部、是否按时间排：
            // 自动存下的新条目确定看得见时只用高亮表达「已保存」，否则补一条底部提示（见 `AppModel.handle`）
            .onAppear { isOnScreen = true; reportOnScreen() }
            .onDisappear { isOnScreen = false; reportOnScreen() }
            .onChange(of: activeKind) { _, _ in reportOnScreen() }
            .onChange(of: sortOrder) { _, _ in reportOnScreen() }
            .onChange(of: previewItem == nil) { _, _ in reportOnScreen() }
    }

    /// 键盘焦点、快捷键、拖动
    private func withInput(_ content: some View, _ visible: [ClipItem]) -> some View {
        content
            // 焦点挂在滚动视图上：硬件键盘的方向键 / ↵ / 空格 / ⌫ 都要先有焦点才收得到
            .focusable()
            .focusEffectDisabled()
            .focused($gridFocused)
            .onKeyPress(phases: .down) { handleKeyPress($0, in: visible) }
            .background(alignment: .topLeading) { commandShortcuts(visible) }
            .background {
                if isRegularLayout {
                    DragObserver { start in
                        // 长按过的那一张会一直记着，拖的却可能是别的，比如搜索框里选中的字：
                        // 从那一张卡片上拖起来的才算。手指动了一点系统才报告，四周放宽一些
                        let isCard = start.map(isOnPreparedCard) ?? false
                        withAnimation(CopyoTheme.springAnimation) { draggingItemID = isCard ? preparedDragID : nil }
                    }
                }
            }
            .background {
                // 工具栏里那枚胶囊量不到自然宽度（放不下时量到的是被压过的），另排一份看不见的来量
                if drawsOwnLargeTitle {
                    HistorySyncPill {}
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { syncPillWidth = $0 }
                        .hidden()
                        .accessibilityHidden(true)
                }
            }
    }

    /// 导航栏、搜索框、工具栏、底部提示条
    private func withBars(_ content: some View) -> some View {
        @Bindable var model = model
        return content
            // regular 布局下标题自绘在内容里（上面那一行 28 Bold），导航栏只留工具栏
            .navigationTitle(isRegularLayout ? "" : CopyoTab.history.title)
            .navigationBarTitleDisplayMode(isRegularLayout || drawsOwnLargeTitle ? .inline : .large)
            // 搜索框只在 compact 出现：设计 09 的搜索在侧栏，且侧栏那条已经带 ⌘F 提示。
            // 关键词由 AppModel.sidebarSearchText 喂进 searchText，过滤逻辑两边共用。
            .modifier(HistorySearchable(enabled: !isRegularLayout,
                                        text: $model.searchText,
                                        isPresented: $searchPresented,
                                        focus: $searchFocused))
            .toolbar {
                if drawsOwnLargeTitle {
                    HistoryLargeTitle(maxWidth: viewportSize.width - syncPillWidth - 48)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HistorySyncPill { goToSettings() }
                }
                // 胶囊自己就是一层玻璃；iOS 26 工具栏再给它套一层共享玻璃，就成了双层胶囊
                .copyoOwnGlass()
            }
            .safeAreaInset(edge: .bottom) {
                // 只在 regular 宽度且真接着键盘时出现：没键盘的 iPad 用户按不出空格，
                // 提示「空格 预览」只会让人困惑；iPhone 接了键盘也不出，理由见 `HistoryShortcutHints`
                if isRegularLayout && hardwareKeyboardAttached {
                    HistoryShortcutHints()
                }
            }
    }

    /// 键盘插拔，以及从这一页打开的页面和弹框
    private func withPresentations(_ content: some View) -> some View {
        content
            // 键盘插拔时提示条跟着出现或消失。读 `coalesced` 而不是直接置 true / false：
            // 接着两把键盘时拔掉一把也会发 DidDisconnect，那时其实还有键盘
            .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
                hardwareKeyboardAttached = Self.isHardwareKeyboardAttached
            }
            .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
                hardwareKeyboardAttached = Self.isHardwareKeyboardAttached
                // 拔出这一支模拟器测不到（模拟器的 GCKeyboard 是宿主 Mac 键盘转发的，一直连着）。
                // 万一通知早于 `coalesced` 清空，下一轮再读一次，免得提示条留在没键盘的屏幕上
                DispatchQueue.main.async { hardwareKeyboardAttached = Self.isHardwareKeyboardAttached }
            }
            .navigationDestination(item: $guide) { _ in
                HowToSaveScreen()
            }
            .navigationDestination(item: $detailItem) { item in
                ClipDetailScreen(item: item)
                    // 直接换成另一条时，确认框、滚动位置这些不能从上一条带过来
                    .id(item.persistentModelID)
                    .navigationTransition(.zoom(sourceID: item.persistentModelID, in: zoomNamespace))
            }
            .sheet(item: $previewItem) { item in
                ClipPreviewSheet(item: item)
            }
            .alert(String(localized: "New Pinboard"), isPresented: $showsNewBoardAlert) {
                TextField(String(localized: "Name"), text: $newBoardName)
                Button(String(localized: "Cancel"), role: .cancel) { pendingPinItem = nil }
                Button(String(localized: "Create")) { createBoardAndPin() }
            } message: {
                Text(String(localized: "It syncs to the Pinboard tab on your Mac."))
            }
    }

    /// 动画，以及跟着状态走的动作
    private func withUpdates(_ content: some View) -> some View {
        content
            .animation(CopyoTheme.springAnimation, value: model.pasteBannerVisible)
            .animation(CopyoTheme.springAnimation, value: model.allowPasteTipVisible)
            .animation(CopyoTheme.springAnimation, value: model.pasteBannerSaved)
            // 盯的是「这一次高亮请求」而不是条目 ID：同一条内容再存一次（去重命中），ID 没变，
            // 盯 ID 的话第二次就不亮了，看上去像什么都没发生（Codex 复盘 E）
            .onChange(of: model.highlightToken, initial: true) { _, token in
                showHighlightRing(for: model.highlightedItemID, token: token)
            }
            .onChange(of: isRegularLayout, initial: true) { _, regular in
                // iPad / 外接键盘：宽度一够就把焦点收下来，用户不必先点一下卡片。
                // 用 onChange 而不是 onAppear：首次布局时还没量到宽度，那会儿判断一定是 false。
                if regular { gridFocused = true }
            }
            .checksLibrary(after: queryError)
            .task { await applyDemoRouteIfNeeded() }
            // 用 `task(id:)` 而不是 `onChange`：冷启动时这条请求可能在本视图出现**之前**就写好了
            // （系统把 Spotlight 的 activity 交给场景，通常早于首次布局），那样 onChange 一次都不会触发。
            .task(id: model.pendingDetailItemID) { await openPendingDetailIfNeeded() }
            // 已经开着一条详情时，历史页被它盖住，上面的 `task` 要等用户返回才会跑，只能在这里直接换
            // iPad 侧栏的类型跟着一起变时不能换：系统会把这一列退回第一层，刚换上的也被收掉。
            // 自己先退（系统不一定退），请求留着不取，退回来之后由上面的 `task` 打开
            .onChange(of: PendingDetail(id: model.pendingDetailItemID, kind: kindFilter)) { old, new in
                guard let id = new.id, id != old.id, detailItem != nil else { return }
                guard new.kind == old.kind, isShowingSidebarKind else { return detailItem = nil }
                model.pendingDetailItemID = nil
                detailItem = model.findClip(with: id)
            }
            .onChange(of: model.pageJumps) { _, _ in
                previewItem = nil
                showsNewBoardAlert = false
                pendingPinItem = nil
                guide = nil
            }
    }

    /// 侧栏已经选了别的类型、这一页还没跟上时是 false
    private var isShowingSidebarKind: Bool {
        !isSplitDetail || (model.sidebarSelection ?? .history(nil)).kindFilter == kindFilter
    }

    private func isOnPreparedCard(_ point: CGPoint) -> Bool {
        guard let frame = preparedDragFrame else { return true }
        return frame.insetBy(dx: -20, dy: -20).contains(point)
    }

    // MARK: - 布局

    /// regular 宽度（iPad 全屏 / 1-2 分屏）。Slide Over 与 1/3 分屏宽度不足，按 iPhone 走。
    private var isRegularLayout: Bool {
        horizontalSizeClass == .regular
            && (isSplitDetail || viewportSize.width >= CopyoTheme.Metrics.compactWidthThreshold)
    }

    /// iOS 27 起搜索框一常驻（`.navigationBarDrawer(displayMode: .always)`），系统就把大标题缩成小标题，
    /// 还被同步胶囊挤偏；`.toolbarTitleDisplayMode` 救不回来。搜索框要留着，大标题就只能自己画
    private var drawsOwnLargeTitle: Bool {
        guard #available(iOS 27.0, *) else { return false }
        return !isRegularLayout
    }

    /// 现在算不算接着硬件键盘。截图与验证用 `-demoKeyboard` 钉死时以它为准，插拔通知改不动它
    private static var isHardwareKeyboardAttached: Bool {
        LaunchOptions.current.demoHardwareKeyboard ?? (GCKeyboard.coalesced != nil)
    }

    /// 内容区标题：侧栏选了某个分类就显示分类名，否则是「历史」
    private var columnTitle: String {
        guard let kind = kindFilter else { return CopyoTab.history.title }
        return KindPresentation.label(kind)
    }

    /// 系统 `.navigationBarDrawer` 搜索栏在 iOS 26 下自己已经留了约 15pt 的底边，
    /// 再照设计加 12 就成了 27pt——大标题、搜索、chips 那一块明显比设计松。
    /// 这里只补到设计的 12 左右；iOS 18 的搜索栏底边留得少一些，补 4。
    private var chipsTopInset: CGFloat {
        if #available(iOS 26.0, *) { return 0 }
        return 4
    }

    /// 卡片流底部的留白。iPhone 的 24 让最后一张卡能滚出标签栏；
    /// iPad 的快捷键条带着约 60pt 的渐隐，多留一截，滚到底时最后一行不会压在渐隐里。
    /// 空态是一屏高、自己居中的，不需要再多滚一截。
    private var bottomContentInset: CGFloat {
        if isLibraryEmpty { return 0 }
        return isRegularLayout ? 60 : 24
    }

    private var pageInset: CGFloat {
        isRegularLayout ? CopyoTheme.Metrics.pageInsetPad : CopyoTheme.Metrics.pageInset
    }

    /// iPhone 双列、iPad 三列；搜索态在窄屏退化为单列（设计 01f）。最大的几档字号放不下时再减
    private var columns: Int {
        if !isRegularLayout, isSearching { return 1 }
        return ClipCard.columnCount(atMost: isRegularLayout ? 3 : 2,
                                    in: viewportSize.width - pageInset * 2,
                                    spacing: CopyoTheme.Metrics.gridGap,
                                    size: dynamicTypeSize)
    }

    private var columnWidth: CGFloat {
        let columns = columns
        let available = viewportSize.width > 0 ? viewportSize.width : 390
        let inner = available - pageInset * 2 - CopyoTheme.Metrics.gridGap * CGFloat(columns - 1)
        return max(80, inner / CGFloat(columns))
    }

    /// 分类 chips 只在窄屏出现；iPad 上分类由侧栏承担（设计 09 的内容区没有 chips）。
    /// 判据是整库空不空，不是当前结果空不空——筛到一条不剩时 chips 还得在，
    /// 否则用户没有任何入口切回「全部」。
    private var showsFilterChips: Bool {
        !isRegularLayout && !isLibraryEmpty
    }

    // MARK: - 数据

    private var isLibraryEmpty: Bool { libraryProbe.isEmpty }

    private var isSearching: Bool { !query.isEmpty }

    /// 类型与关键词已经由 `@Query` 的 predicate 在库里筛完（见 `ClipQuery`），
    /// 这里只补两件 SQL 表达不了的事：`.file` 的文件名匹配，和按来源排序。
    ///
    /// `.time` 的顺序库里已经排好，不再重排一遍——默认档位下这是最常走的分支，
    /// 而它原本每次 body 都要对整库做一次 O(n log n)。
    private var visibleItems: [ClipItem] {
        let matched = ClipQuery.refine(items, query: query)
        return sortOrder == .time ? matched : sortOrder.sorted(matched)
    }

    /// 「N 条结果」。英文要分单复数，所以给两个 key；中文两条译文一样。
    private func resultCountText(_ list: [ClipItem]) -> String {
        let count = list.count
        let format = count == 1 ? String(localized: "%lld result") : String(localized: "%lld results")
        return String(format: format, count)
    }

    // MARK: - 内容

    @ViewBuilder
    private func content(_ visible: [ClipItem]) -> some View {
        if isLibraryEmpty {
            // 「开启 iCloud 同步」只在用户自己关了同步时出现：空间满、没登录这些，开关本来就开着，点了也没用
            //
            // 最少一屏高，内容放不下（大字号，或者小屏手机上译文长）就跟着长高、往下滚。
            // 高度由旁边那块透明的撑出来，不能直接限在内容上：限死了字会被截断，两颗按钮叠在一起。
            // 用 containerRelativeFrame 拿滚动视图的可见高度，比自己减安全区准。
            ZStack {
                Color.clear
                    .containerRelativeFrame(.vertical) { height, _ in max(240, height) }
                HistoryEmptyState(showsEnableSync: model.syncStatus.status == .off(.disabledInSettings),
                                  onEnableSync: { goToSettings() },
                                  onHowToSave: { guide = .howToSave })
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                // 设计 01b：整组比搜索栏与标签栏之间的中线略高约 15pt——居中之前底部垫 60，
                // 整组就往上抬 30pt 的一半。系统搜索栏比设计矮的 36 更高、更靠下，所以比 15 × 2 多垫一点。
                .padding(.bottom, 60)
            }
        } else if visible.isEmpty {
            EmptyState(symbol: "magnifyingglass",
                       title: String(localized: "No results"),
                       message: String(localized: "Try another keyword or filter."))
            .padding(.top, 60)
        } else {
            grid(visible)
        }
    }

    /// iPhone 用瀑布流（设计 `column-count: 2`）；iPad 用按行排的三列网格（设计 3.14
    /// `repeat(3, 1fr)`、顶对齐）。iPad 的阅读顺序与硬件键盘的方向键都是「一行一行」的：
    /// 瀑布流贪心分列之后，焦点右边那张并不是时间上的下一条，↑↓ 跨一行也对不上视觉位置。
    @ViewBuilder
    private func grid(_ visible: [ClipItem]) -> some View {
        let columnWidth = columnWidth
        if isRegularLayout {
            // 每格按自己的内容高度、贴在本行顶上；**不要**给卡片加 `maxHeight: .infinity`，
            // 那样同一行会被拉成等高，破坏「高度由内容决定」
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(),
                                                         spacing: CopyoTheme.Metrics.gridGap,
                                                         alignment: .top),
                                     count: columns),
                      alignment: .leading,
                      spacing: CopyoTheme.Metrics.gridGap) {
                ForEach(visible) { item in
                    card(item, in: visible)
                }
            }
        } else {
            MasonryGrid(items: visible,
                        columns: columns,
                        estimatedHeight: {
                            ClipCard.estimatedHeight(for: $0,
                                                     width: columnWidth,
                                                     dense: false,
                                                     typeScale: typeScale)
                        }) { item in
                card(item, in: visible)
            }
        }
    }

    private func card(_ item: ClipItem, in visible: [ClipItem]) -> some View {
        SwipeableCard(onDelete: { delete(item, in: visible) },
                      onPin: { pinToDefault(item) },
                      pinEnabled: item.pinboard == nil) {
            HistoryCardView(item: item,
                            boards: boards,
                            namespace: zoomNamespace,
                            previewWidth: columnWidth,
                            isFocused: isFocusRing(item),
                            isHighlighted: model.highlightedItemID == item.persistentModelID,
                            isGhost: draggingItemID == item.persistentModelID,
                            allowsDrag: isRegularLayout,
                            onDragPrepared: {
                                if preparedDragID != item.persistentModelID { preparedDragFrame = nil }
                                preparedDragID = item.persistentModelID
                            },
                            isDragPrepared: preparedDragID == item.persistentModelID,
                            onDragSourceMoved: { preparedDragFrame = $0 },
                            onCopy: { copy(item) },
                            onCopyPlainText: { model.copyPlainText(item) },
                            onPin: { model.pin(item, to: $0) },
                            onUnpin: { model.unpin(item) },
                            onCreatePinboard: { promptNewPinboard(pinning: item) },
                            onDelete: { delete(item, in: visible) },
                            onPreview: { if model.confirmExists(item) { previewItem = item } },
                            // 长按菜单与旁白的「打开详情」都落到屏幕这一层的 `navigationDestination(item:)`：
                            // 卡片在 `LazyVStack` 里，自带一份目的地会被回收掉，动作就哑了
                            onOpenDetail: { if model.confirmExists(item) { detailItem = item } })
        }
    }

    private func isFocusRing(_ item: ClipItem) -> Bool {
        let id = item.persistentModelID
        return focusedItemID == id || highlightRingID == id
    }

    // MARK: - 动作

    private func copy(_ item: ClipItem) {
        focusedItemID = item.persistentModelID
        model.copy(item)
    }

    private func delete(_ item: ClipItem, in list: [ClipItem]) {
        let focusBefore = focusedItemID
        if focusedItemID == item.persistentModelID {
            focusedItemID = neighbourID(of: item, in: list)
        }
        withAnimation(CopyoTheme.springAnimation) {
            if !model.delete(item) { focusedItemID = focusBefore }
        }
    }

    /// 删掉焦点所在的条目后，焦点落到它的下一个邻居上，不要凭空消失
    private func neighbourID(of item: ClipItem, in list: [ClipItem]) -> PersistentIdentifier? {
        guard let index = list.firstIndex(where: { $0.persistentModelID == item.persistentModelID }) else { return nil }
        if list.indices.contains(index + 1) { return list[index + 1].persistentModelID }
        if list.indices.contains(index - 1) { return list[index - 1].persistentModelID }
        return nil
    }

    /// 右滑固定：一个板都没有时不静默造一个，先问名字（设计 03c 的 Alert）
    private func pinToDefault(_ item: ClipItem) {
        guard !boards.isEmpty else {
            promptNewPinboard(pinning: item)
            return
        }
        model.pinToDefault(item)
    }

    private func promptNewPinboard(pinning item: ClipItem?) {
        pendingPinItem = item
        newBoardName = ""
        showsNewBoardAlert = true
    }

    private func createBoardAndPin() {
        let trimmed = newBoardName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? String(localized: "Pinboard") : trimmed
        if let item = pendingPinItem {
            model.pin(item, toNewPinboardNamed: name)
        } else {
            _ = model.createPinboard(named: name)
        }
        pendingPinItem = nil
        newBoardName = ""
    }

    private func goToSettings() {
        model.selectedTab = .settings
        model.sidebarSelection = .settings
    }

    /// 新条目的焦点环只亮 0.8s（设计 01d），之后回到普通卡片
    private func showHighlightRing(for id: PersistentIdentifier?, token: UUID) {
        guard let id else { return }
        highlightRingID = id
        highlightRingToken = token
        // 截图路由要的就是这一帧，别让它自己灭掉
        guard model.demoRoute != .historySaved else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            // 比 token 不比 ID：同一条 0.6s 内再存一次，ID 相同，比 ID 会把第二轮提前熄掉
            guard highlightRingToken == token else { return }
            withAnimation(CopyoTheme.springAnimation) {
                highlightRingID = nil
                highlightRingToken = nil
            }
        }
    }

    private func reportOnScreen() {
        // 预览 sheet 盖着的时候也看不见列表
        model.historyOnScreen = isOnScreen && previewItem == nil
            ? .init(kind: activeKind, atTop: listAtTop, newestFirst: sortOrder == .time)
            : nil
    }

    // MARK: - 硬件键盘

    /// ⌘F / ⌘P 走 keyboardShortcut（带修饰键的组合交给系统匹配更稳），
    /// 方向键、↵、空格、⌫ 走 onKeyPress。两边不重叠，免得一次按键触发两回。
    ///
    /// 收 `visible` 而不是自己去读 `visibleItems`：那份列表 body 已经算好了。
    private func commandShortcuts(_ visible: [ClipItem]) -> some View {
        ZStack {
            // regular 宽度下 ⌘F 由 iPad 侧栏的搜索框接管；两处都注册的话谁生效不确定
            if !isRegularLayout {
                Button(String(localized: "Search")) { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
            }
            Button(String(localized: "Pin")) {
                if let item = focusedItem(in: visible) { pinToDefault(item) }
            }
            .keyboardShortcut("p", modifiers: .command)
        }
        .frame(width: 1, height: 1)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func focusedItem(in list: [ClipItem]) -> ClipItem? {
        guard let focusedItemID else { return nil }
        return list.first { $0.persistentModelID == focusedItemID }
    }

    /// 硬件键盘按下一次就会走一遍这里。原来它每次都重算一遍 `visibleItems`，
    /// 长按方向键连发时等于每帧对整库做一次 filter + sort——列表用的那份直接传进来。
    private func handleKeyPress(_ press: KeyPress, in list: [ClipItem]) -> KeyPress.Result {
        guard !list.isEmpty else { return .ignored }
        switch press.key {
        case .upArrow:
            moveFocus(by: -columns, in: list)
            return .handled
        case .downArrow:
            moveFocus(by: columns, in: list)
            return .handled
        case .leftArrow:
            moveFocus(by: -1, in: list)
            return .handled
        case .rightArrow:
            moveFocus(by: 1, in: list)
            return .handled
        case .return:
            guard let item = focusedItem(in: list) else { return .ignored }
            if press.modifiers.contains(.shift) {
                model.copyPlainText(item)
            } else {
                model.copy(item)
            }
            return .handled
        case .space:
            guard let item = focusedItem(in: list) else { return .ignored }
            if model.confirmExists(item) { previewItem = item }
            return .handled
        case .delete, .deleteForward:
            guard let item = focusedItem(in: list) else { return .ignored }
            delete(item, in: list)
            return .handled
        default:
            return .ignored
        }
    }

    /// 焦点按扁平顺序移动：↑↓ 跨一行（±列数）、←→ 跨一张。
    /// regular 布局是按行排的网格，下标与视觉位置一一对应；iPhone 的瀑布流不严格对应
    /// （贪心分列会打乱），但方向感是对的。
    private func moveFocus(by delta: Int, in list: [ClipItem]) {
        guard !list.isEmpty else { return }
        guard let current = focusedItemID,
              let index = list.firstIndex(where: { $0.persistentModelID == current }) else {
            focusedItemID = list.first?.persistentModelID
            return
        }
        let target = min(max(index + delta, 0), list.count - 1)
        focusedItemID = list[target].persistentModelID
    }

    // MARK: - 系统搜索直达

    /// 把 `AppModel.pendingDetailItemID`（系统搜索点进来的那一条）变成一次详情页推入。
    ///
    /// 详情页挂在本视图私有的 `@State detailItem` 上，应用外面够不着，所以沿用截图路由
    /// 已经用过的形状：`AppModel` 只放一个请求，界面自己读走并清空。
    private func openPendingDetailIfNeeded() async {
        guard let id = model.pendingDetailItemID else { return }
        // 与截图路由同一个坑：`.searchable` 在首次布局时会把绑定回写一遍，这之前写进去的
        // 导航状态会被吞掉。从 Spotlight 冷启动正好撞在那一帧上，所以同样先让 400ms。
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, model.pendingDetailItemID == id else { return }
        model.pendingDetailItemID = nil
        // `items` 带着当前的类型与关键词条件，那一条未必在里面——一律走上下文按标识符取回
        // 索引里还留着、库里可能已经没了：Mac 上删掉后镜像过来，或者是还没到 30 天过期的孤儿
        if let item = model.findClip(with: id) { detailItem = item }
    }

    // MARK: - 截图路由

    /// `-demoScreen` 里属于历史页的细节状态。只在 `-demoData`（内存库）下生效，
    /// 任何情况下都不会写用户的真实数据库。
    private func applyDemoRouteIfNeeded() async {
        guard !didApplyDemoRoute, let route = model.demoRoute, model.launch.useDemoData else { return }
        didApplyDemoRoute = true
        // 等搜索栏自己装好再写搜索词：`.searchable` 在首次布局时会把绑定回写成空串，
        // 在那之前设的值会被吞掉。
        try? await Task.sleep(for: .milliseconds(400))
        switch route {
        case .historySearch:
            // 走 applySearchText 而不是直接写 searchText：截图就在下一帧，
            // 等 250ms 防抖的话拍到的是还没筛过的满屏列表
            model.applySearchText(HistoryDemoContent.searchQuery)
            // 设计 01f 是**激活**的搜索态：大标题与胶囊收起、出现「取消」、键盘弹起。
            // 只写搜索词的话拍到的是闲置的搜索栏里躺着一个词
            searchPresented = true
            searchFocused = true
        case .historySaved:
            insertDemoSavedItem()
        case .detailText, .detailRich, .detailColor, .detailImage, .detailLink, .detailFile:
            detailItem = demoDetailItem(for: route)
        default:
            break
        }
    }

    /// 设计 01d 的 `savedItem`：一键保存后新插进历史顶部的那条。样例数据里没有，现场造一条。
    private func insertDemoSavedItem() {
        let item = ClipItem(kind: .text, plainText: HistoryDemoContent.savedText)
        item.createdAt = Date()
        model.modelContext.insert(item)
        try? model.modelContext.save()
        model.highlight(item)
        // 真实链路里这条提示由 AppModel 在存下内容时给；截图路由是直接插数据，得自己补上。
        // 钉住不收，和上面的焦点环一样：截图要的就是这一帧
        model.toast.show(String(localized: "Saved"), sticky: true)
    }

    private func demoDetailItem(for route: DemoRoute) -> ClipItem? {
        // 不用 `items`：它带着当前的类型与关键词条件，`-demoSidebar` 叠上来就会把要找的那条筛掉，
        // 截图静默变成一张空详情页。样例库一共十几条，现取一遍整库最省心。
        let all = demoItems()
        switch route {
        // detail-text 对应设计 02 的长文本条目（有来源 App 的那条），不是本机的验证码短文本
        case .detailText: return all.first { $0.kind == .text && $0.sourceAppName != nil && !$0.isMono }
        case .detailRich: return all.first { $0.kind == .richText }
        case .detailColor: return all.first { $0.kind == .color }
        case .detailImage: return all.first { $0.kind == .image }
        case .detailLink: return all.first { $0.kind == .link }
        case .detailFile: return all.first { $0.kind == .file }
        default: return nil
        }
    }

    private func demoItems() -> [ClipItem] {
        let descriptor = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\ClipItem.createdAt, order: .reverse)])
        return (try? model.modelContext.fetch(descriptor)) ?? []
    }
}

// MARK: - iOS 27 的大标题

/// 画在导航栏左侧的「历史」（为什么要自己画见 `drawsOwnLargeTitle`）。
///
/// `navigationTitle` 照旧留着，详情页的返回按钮要用它的名字；系统那份小标题用空的 principal 顶掉。
/// iPhone Duo 外屏上系统的大标题其实还在，也一并换成这一份，才不会出现两个。
private struct HistoryLargeTitle: ToolbarContent {
    /// 右边放下同步胶囊之后剩给标题的宽度
    let maxWidth: CGFloat

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            HistoryLargeTitleText(maxWidth: maxWidth)
                // 导航栏高度有限，与右边的同步胶囊封在同一档
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .copyoOwnGlass()
        ToolbarItem(placement: .principal) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        }
    }
}

/// 字号自己算，不用 `minimumScaleFactor`：两边都能压缩时，工具栏并不看谁放得下，标题会被直接截成「G…」。
/// 只有「Geschiedenis」配荷兰语胶囊这种一行放不下的才会缩，最多缩到六成
private struct HistoryLargeTitleText: View {
    let maxWidth: CGFloat

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Text(CopyoTab.history.title)
            .font(.system(size: fontSize, weight: .bold))
            .foregroundStyle(CopyoTheme.label)
            .lineLimit(1)
            .fixedSize()
            .accessibilityAddTraits(.isHeader)
    }

    private var fontSize: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let full = UIFont.preferredFont(forTextStyle: .largeTitle, compatibleWith: traits).pointSize
        let font = UIFont.systemFont(ofSize: full, weight: .bold)
        let width = (CopyoTab.history.title as NSString).size(withAttributes: [.font: font]).width
        guard maxWidth > 0, width > maxWidth else { return full }
        return full * max(0.6, maxWidth / width)
    }
}

// MARK: - 同步胶囊

/// iPhone 历史页右上角的同步胶囊。**永远不让位。**
///
/// 原来照设计 01d / 01e 在轻提示出现时透明让位（那两帧里顶部操作行被「已保存」占着）。真机上
/// 这就成了「右上角的同步状态时有时无」：每复制一次、每自动存一条，胶囊都消失再回来。轻提示已经
/// 挪到底部（见 `ToastOverlay`），两者不再争位置，胶囊就是一个稳定的状态入口。
/// 单拆一个视图是为了让同步状态变化只让它自己重跑，不牵动整页的筛选与排序。
private struct HistorySyncPill: View {
    var onTapWhenOff: () -> Void

    @Environment(AppModel.self) private var model

    var body: some View {
        SyncStatusPill(status: model.syncStatus.status, size: .phone, onTapWhenOff: onTapWhenOff)
    }
}

// MARK: - 条件搜索栏

/// `.searchable` 只在 compact 布局挂上。写成 ViewModifier 是因为条件修饰符会改变视图类型，
/// 在 body 里直接 `if` 包不住整条链。
private struct HistorySearchable: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    @Binding var isPresented: Bool
    var focus: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if enabled {
            content
                .searchable(text: $text,
                            isPresented: $isPresented,
                            placement: .navigationBarDrawer(displayMode: .always),
                            prompt: Text(String(localized: "Search history")))
                .searchFocused(focus)
        } else {
            content
        }
    }
}

// MARK: - 搜索匹配

private extension ClipItem {
    /// 搜索命中的范围：正文为主，链接与文件另带上标题（域名 / 文件名），
    /// 否则搜 "developer.apple.com" 找不到那条链接。
    var searchHaystack: String {
        switch kind {
        case .link, .file: "\(plainText ?? "")\n\(displayTitle)"
        default: plainText ?? ""
        }
    }
}

// MARK: - 取数条件

/// 历史页的 `@Query` 与 iPad 侧栏的分类计数共用的库内条件。
///
/// 两边必须同源：侧栏说「文本 128」而历史页只列出 96 条，用户会认为数据丢了。
/// 口径与 `KindPresentation.matches` 一一对应——「富文本算进文本」在库里就是
/// `kindRaw == "text" || kindRaw == "richText"`，因为 `kind` 背后是存下来的 `kindRaw`。
///
/// **文件名进不了 predicate，这里是一次有意的妥协。** `.file` 的文件名来自 `displayTitle`
/// （`filePaths` 的末段），它不是 `plainText` 的子串，SQL 判不了；只写 `plainText` 的条件会把
/// 文件名命中悄悄丢掉。正规做法是给 `ClipItem` 加一列去规范化的搜索文本，但那是一次
/// CloudKit schema 变更：`iCloud.dev.vibemage.Copyo` 的 Production schema 已于 2026-09-20 部署，
/// Mac 1.0 正拿它在审核中（见 docs/appstore-submission.md §二十一），这时候改表会让
/// 已上架版本与新版本对不上。所以选择把便宜且区分度高的那半边（类型 + `plainText`）压进库里，
/// 搜索时对 `.file` **整类放行**，再由 `refine(_:query:)` 在内存里逐条补判文件名——
/// 文件类条目本来就是少数，这一小段遍历不值一提。
///
/// 链接不需要这条后路：域名是 URL 串去掉 "www." 的一段，永远是 `plainText` 的子串。
enum ClipQuery {

    /// `nil` 表示「整库，不必带条件」——比塞一个恒真表达式给 SwiftData 去翻译干净。
    static func predicate(kind: ClipKind?, query: String) -> Predicate<ClipItem>? {
        let textRaw = ClipKind.text.rawValue
        let richTextRaw = ClipKind.richText.rawValue
        let fileRaw = ClipKind.file.rawValue

        guard !query.isEmpty else {
            switch kind {
            case .none:
                return nil
            case .some(.text):
                return #Predicate<ClipItem> { $0.kindRaw == textRaw || $0.kindRaw == richTextRaw }
            case .some(let one):
                let raw = one.rawValue
                return #Predicate<ClipItem> { $0.kindRaw == raw }
            }
        }

        // 大小写用 `localizedStandardContains`：`localizedCaseInsensitiveContains` 进不了 `#Predicate`。
        // 它比原来的内存匹配更宽松（连变音符号与全半角一起忽略），只会多命中、不会漏。
        switch kind {
        case .none:
            return #Predicate<ClipItem> {
                $0.kindRaw == fileRaw || ($0.plainText?.localizedStandardContains(query) ?? false)
            }
        case .some(.text):
            return #Predicate<ClipItem> {
                ($0.kindRaw == textRaw || $0.kindRaw == richTextRaw)
                    && ($0.plainText?.localizedStandardContains(query) ?? false)
            }
        case .some(.file):
            return #Predicate<ClipItem> { $0.kindRaw == fileRaw }
        case .some(let one):
            let raw = one.rawValue
            return #Predicate<ClipItem> {
                $0.kindRaw == raw && ($0.plainText?.localizedStandardContains(query) ?? false)
            }
        }
    }

    /// 补判 predicate 整类放行的 `.file`。其他类型库里已经判完，原样通过。
    static func refine(_ items: [ClipItem], query: String) -> [ClipItem] {
        guard !query.isEmpty else { return items }
        return items.filter { item in
            guard item.kind == .file else { return true }
            return item.searchHaystack.localizedStandardContains(query)
        }
    }
}

// MARK: - 截图样例文案

/// 只服务 `-demoScreen`，不进本地化目录：这些是样例内容，不是界面文案。
private enum HistoryDemoContent {
    private static var isEnglish: Bool {
        Locale.current.language.languageCode?.identifier != "zh"
    }

    /// 设计 01f 的搜索词。样例数据两种语言的正文不同，各挑一个能命中的词。
    static var searchQuery: String {
        isEnglish ? "Q4" : "会议"
    }

    static var savedText: String {
        isEnglish
            ? "Order SF1364 0027 8891 arrives today before 6 PM. Please keep your phone nearby."
            : "订单号 SF1364 0027 8891，预计今天 18:00 前送达，请保持电话畅通。"
    }
}

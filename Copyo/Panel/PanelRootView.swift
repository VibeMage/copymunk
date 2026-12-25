import AppKit
import Carbon.HIToolbox
import CopyoCore
import SwiftData
import SwiftUI

/// 悬浮面板主视图（v2 画板 Main / A-search / A-empty / A-pinboard-* / A-menu）。
///
/// 纵向骨架合计 332：内距 16 + 搜索行 32 + 10 + 筛选行 26 + 12 + 卡片轨道 184 + 12 + 提示条 24 + 内距 16。
/// 历史为空时不画筛选行，空态区 220（第八节第 4 条），合计仍是 332——面板高度在任何状态下都不变。
///
/// 键盘是**单焦点模型**（第 18 条）：文字输入恒进搜索框，← → 恒移卡片，⇥ / ⇧⇥ 切筛选。
/// 所以键盘处理挂在搜索框上；唯一的例外是新建 Pinboard 时胶囊原地变成的输入框（第 20 条）。
struct PanelRootView: View {
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.layoutDirection) private var layoutDirection
    /// 按 `list` 的条件取出来的一段，见 HistoryList
    @Query private var queried: [ClipItem]
    /// 有没有历史，只看有没有一条
    @Query(Self.anyItem) private var any: [ClipItem]
    @Query(sort: \Pinboard.sortIndex) private var pinboards: [Pinboard]

    @Bindable private var list: HistoryList
    /// `queried` 是按哪些条件取的
    private let queriedKey: HistoryList.Key
    let actions: PanelActions
    private var history: HistoryStore { list.history }

    init(list: HistoryList, actions: PanelActions, key: HistoryList.Key, descriptor: FetchDescriptor<ClipItem>) {
        self.list = list
        self.actions = actions
        queriedKey = key
        _queried = Query(descriptor)
    }

    private static let anyItem: FetchDescriptor<ClipItem> = {
        var descriptor = FetchDescriptor<ClipItem>()
        descriptor.fetchLimit = 1
        return descriptor
    }()

    // 截图辅助：-demoSearch <词> 预置搜索词；-demoPreview 启动即打开预览
    static let initialSearch: String = {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-demoSearch"), args.indices.contains(i + 1) {
            return args[i + 1]
        }
        return ""
    }()
    static let initialPreview = ProcessInfo.processInfo.arguments.contains("-demoPreview")

    private enum Field: Hashable {
        case search
        case newPinboard
    }

    /// 筛选行的六项（design-spec 7.4.3：两端统一为 全部 / 文本 / 链接 / 图片 / 颜色 / 文件）
    private static let kindFilters: [ClipKind?] = [nil, .text, .link, .image, .color, .file]

    @State private var selectedIndex = 0
    /// 这次选中变化来自 ← → / Home / End（见 `selectFromKeyboard`）。只有键盘移动才把当前卡滚到可视中央（§01）；
    /// 单击、删除后的下标调整、换筛选等只做最小滚动，保证当前卡露出来即可
    @State private var centerOnSelect = false
    @State private var previewOpen = Self.initialPreview
    @State private var editingPinboard = false
    @State private var newPinboardName = ""
    /// 从卡片菜单 / ⌘P 发起「新建 Pinboard」时，建好后要固定进去的那张卡
    @State private var pendingPinItem: ClipItem?
    @State private var syncIndicator: SyncIndicator = .hidden
    @State private var pinboardChipFrame: CGRect = .zero
    @State private var currentCardFrame: CGRect = .zero
    /// 正在进行的这一串连点里，已经有一下让卡离开了列表：点垃圾桶删掉，或在 Pinboard 里点图钉取消固定（见 deleteClicked）
    @State private var clickRunRemoved = false
    @State private var searchHovering = false
    /// 换了一批卡（换筛选、改搜索词、再次呼出）就加一：卡片据此清掉悬停态。卡片在静止的指针底下换走时
    /// SwiftUI 不补发离开事件，悬停的动作簇会留在一张根本不在指针下的卡上（2026-10-23 实测）
    @State private var hoverEpoch = 0
    /// 加一就把轨道滚回最前面（再次呼出、换筛选、改搜索词）。只滚到第一张卡露出来是不够的：
    /// 上一次停在右边时，第一张会贴着面板左缘，当前卡的环被裁掉一半
    @State private var scrollToStartToken = 0
    /// 面板唤出时那一轮首屏预热（7.5.5）。再次唤出、擦除时撤掉，排队中还没开跑的随之取消
    @State private var warmUp: Task<Void, Never>?
    @FocusState private var focus: Field?

    /// meta 一档的颜色：增强对比度时提到 label（第八节第 24 条）
    private var metaColor: Color { contrast == .increased ? CopyoTheme.label : CopyoTheme.labelMeta }

    // MARK: - 派生数据

    /// 库里符合条件的一段。条件刚改、视图还没重算时 `queried` 还是旧的，直接去取一次：
    /// 打完字马上按 ↩、换了筛选马上按 ⌘1，要落在新的列表上
    private var saved: [ClipItem] { list.key == queriedKey ? queried : list.fetch() }

    private var visibleItems: [ClipItem] {
        // 还没存下的不属于任何 Pinboard；在那里照旧显示库里固定着的那一条
        guard history.hasUnsaved, case .kind = list.scope else { return saved }
        let replaced = replacedIDs
        let unsaved = history.held.map(\.item).filter(list.matches)
        return (unsaved + saved.filter { !replaced.contains($0.persistentModelID) }).sorted { $0.createdAt > $1.createdAt }
    }

    private var replacedIDs: Set<PersistentIdentifier> { Set(history.held.compactMap(\.replaces)) }

    /// 搜索结果的总数，与取出来多少无关
    private var resultCount: Int {
        guard history.hasUnsaved, case .kind = list.scope else { return list.matchCount }
        return list.matchCount(excluding: replacedIDs) + history.held.count { list.matches($0.item) }
    }

    private var selectedPinboard: Pinboard? {
        guard case .pinboard(let id) = list.scope else { return nil }
        return pinboards.first { $0.persistentModelID == id }
    }

    /// 整个历史一条都没有（与筛选、搜索无关）：走「历史为空」的整版空态，不画筛选行
    private var historyIsEmpty: Bool { any.isEmpty && !history.hasUnsaved }

    // MARK: - 视图

    var body: some View {
        let items = visibleItems
        return VStack(spacing: 0) {
            topRow(resultCount: list.search.isEmpty ? 0 : resultCount)
            if historyIsEmpty {
                Spacer().frame(height: 12)
                Group {
                    if AppDelegate.shared?.storeUnavailable == true {
                        storeUnavailableState
                    } else {
                        historyEmptyState
                    }
                }
                .frame(height: 220)
            } else {
                Spacer().frame(height: 10)
                filterRow
                Spacer().frame(height: 12)
                middle(items)
                    .frame(height: CopyoTheme.Dense.cardHeight)
            }
            Spacer().frame(height: 12)
            // 建 Pinboard 时按键的意思变了，那两条提示不能没有；建完提示条又换回来
            // 两件事都有时先说没存下的：那几条一退出就没了，而且手里的能不能存下与读不读得到剪贴板无关
            if history.hasUnsaved && !editingPinboard {
                unsavedNotice
            } else if recordingStopped && !editingPinboard {
                accessNotice
            } else {
                hintBar
            }
        }
        .padding(CopyoTheme.Dense.panelPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: CopyoTheme.Dense.panelRadius, style: .continuous))
        .onAppear { resetForShow() }
        .onReceive(NotificationCenter.default.publisher(for: .copyoPanelDidShow)) { _ in resetForShow() }
        // 面板开着时 iCloud 出了问题或者恢复了，同步格跟着换
        .onChange(of: AppDelegate.shared?.cloudSyncHealth.problem) { syncIndicator = .current() }
        .onReceive(NotificationCenter.default.publisher(for: .copyoDidRestoreClip)) { note in
            // 不记删除时的下标：删的可能不是当前卡，删完还可能换了筛选、又记进新内容。
            // 按时间数它前面有几张——@Query 此刻多半还没刷新，不能指望在列表里找到它
            guard let restored = note.object as? ClipItem, list.matches(restored) else { return }
            list.reach(past: restored.createdAt)
            selectedIndex = visibleItems.count { $0.createdAt > restored.createdAt }
        }
        .onReceive(NotificationCenter.default.publisher(for: .copyoDidEraseAll)) { _ in
            // 宿主视图与进程同寿命，擦除后要自己把指向已删对象的瞬时状态清掉
            warmUp?.cancel()
            warmUp = nil
            list.scope = .kind(nil)
            list.search = ""
            selectedIndex = 0
            previewOpen = false
            cancelNewPinboard()
        }
        .onChange(of: list.search) { _, _ in
            selectedIndex = 0
            restartStrip()
        }
        .onChange(of: items.count) { _, count in
            // 列表不只在 delete() 里变短：在 Pinboard 里取消固定、菜单栏清空历史、同步导入都会让它缩，
            // 当前卡落在末尾时索引会越界，↩ / 空格 / ⌘P 全部静默失效
            if selectedIndex >= count { selectedIndex = max(0, count - 1) }
        }
        .onChange(of: list.scope) { _, _ in
            selectedIndex = 0
            restartStrip()
        }
        .onChange(of: focus) { _, newFocus in
            // 新建 Pinboard 期间焦点离开了那个输入框（点了卡片、点了搜索框）：视为放弃，
            // 否则提示条还写着「↩ 创建 / esc 取消」，按键却已经在别处生效
            if editingPinboard && newFocus != .newPinboard {
                cancelNewPinboard()
                return
            }
            // 单焦点：点卡片、点胶囊都会让搜索框失焦，没有焦点时按键就没人接了。
            // 这不是三区模型里要删的那个「抢回焦点」循环——这里本来就只有一个可聚焦的地方。
            if newFocus == nil {
                Task { @MainActor in focus = .search }
            }
        }
        .onChange(of: previewTarget(items)) { _, _ in syncPreview(items) }
        .onChange(of: previewOpen) { _, _ in syncPreview(items) }
    }

    @ViewBuilder
    private var panelBackground: some View {
        // 截图辅助：-opaquePanel 用纯色底替代毛玻璃（无背景捕获时毛玻璃会渲染成灰条）
        if ProcessInfo.processInfo.arguments.contains("-opaquePanel") {
            CopyoTheme.bgGrouped
        } else {
            GlassBackground(cornerRadius: CopyoTheme.Dense.panelRadius)
        }
    }

    // MARK: 顶栏

    private func topRow(resultCount: Int) -> some View {
        HStack(spacing: 8) {
            searchField(resultCount: resultCount)
            if syncIndicator != .hidden {
                PanelIconButton(help: syncIndicator.help, action: { actions.openSettings(.sync) }) {
                    SyncIndicatorIcon(state: syncIndicator)
                }
            }
            // 两种构建风味都显示齿轮（第 15 条）：直接分发版此前只能右键菜单栏图标进设置。
            // 画板 GEAR_I 17pt、线宽 1.5 → .regular（第八节第 25 条；5.2 表「设置」行；gen_v2.py:185）
            PanelIconButton(help: String(localized: "Settings"), action: { actions.openSettings(nil) }) {
                Image(systemName: "gearshape")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(CopyoTheme.labelSecondary)
            }
        }
        .frame(height: CopyoTheme.Dense.searchHeight)
    }

    private func searchField(resultCount: Int) -> some View {
        HStack(spacing: 6) {
            // 画板 SEARCH_I 14pt、线宽 1.6 → .medium（5.2 表「搜索」行；gen_v2.py:200）
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(CopyoTheme.labelSecondary)
            TextField(String(localized: "Search History"), text: $list.search)
                .textFieldStyle(.plain)
                .font(CopyoTheme.Dense.Font.search)
                .focused($focus, equals: .search)
                .onKeyPress(phases: .down) { press in handleKeyPress(press) }
            // 「N 条结果」在搜索框右侧（第 5 条）：轨道高度因此恒为 184，打字时卡片不会跳
            if !list.search.isEmpty && resultCount > 0 {
                Text("\(resultCount) results")
                    .font(.system(size: 11))
                    .foregroundStyle(metaColor)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: CopyoTheme.Dense.searchHeight)
        // 悬停 fill → fill2 只在没有搜索词时：有词时画焦点环、底色回 fill，悬停也不变（4.3；第八节第 7 条）
        .background((searchHovering && list.search.isEmpty) ? CopyoTheme.fill2 : CopyoTheme.fill,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { searchHovering = $0 }
        .overlay {
            // 有搜索词时亮焦点环（01c）：告诉用户此刻的按键都在改这个词
            if !list.search.isEmpty {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(CopyoTheme.accent, lineWidth: 2)
                    .padding(-2)
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(CopyoTheme.accent.opacity(0.28), lineWidth: 4)
                        .padding(-4))
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 筛选行

    private var filterRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(Self.kindFilters, id: \.self) { kind in
                    FilterChip(title: filterTitle(kind), isOn: list.scope == .kind(kind)) {
                        list.scope = .kind(kind)
                    }
                }
            }
            Spacer(minLength: 8)
            pinboardChip
        }
        .frame(height: CopyoTheme.Dense.chipHeight)
    }

    private func filterTitle(_ kind: ClipKind?) -> String {
        kind.map(KindPresentation.label) ?? String(localized: "All")
    }

    @ViewBuilder
    private var pinboardChip: some View {
        if editingPinboard {
            newPinboardField
        } else {
            FilterChip(title: selectedPinboard?.name ?? String(localized: "Pinboard"),
                       isOn: selectedPinboard != nil,
                       showsChevron: true) {
                showPinboardChipMenu()
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pinboardChipFrame = $0 }
        }
    }

    /// 新建 Pinboard：胶囊原地变成输入框（第 20 条）。↩ 创建（从卡片发起时顺带固定那张卡），esc 取消。
    /// 这是单焦点模型里唯一的例外——编辑期间文字进这个框。它不是 alert，不会抢走 key window，
    /// 于是此前那套 suppressAutoHide / makePanelKey 补丁整个删掉了。
    private var newPinboardField: some View {
        HStack(spacing: 6) {
            // 画板 PIN_I 12pt、线宽 1.5 → .regular（5.2 表「新建 Pinboard 内联输入框的前导图钉」行；gen_v2.py:208）
            Image(systemName: "pin")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(CopyoTheme.accent)
            TextField(String(localized: "New Pinboard Name"), text: $newPinboardName)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focus, equals: .newPinboard)
                .onKeyPress(phases: .down) { press in
                    if Self.isComposingText { return .ignored }
                    if press.modifiers.contains(.command), press.characters.lowercased() == "f" {
                        cancelNewPinboard()
                        return .handled
                    }
                    switch press.key {
                    case .return:
                        createPinboard()
                        return .handled
                    case .escape:
                        cancelNewPinboard()
                        return .handled
                    default:
                        return .ignored
                    }
                }
        }
        .padding(.horizontal, 9)
        .frame(width: 188, height: CopyoTheme.Dense.chipHeight)
        .background(CopyoTheme.bgCard, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(CopyoTheme.accent, lineWidth: 2)
            .padding(-2)
            // 设计稿的外圈光晕：0 0 0 5px rgba(10,132,255,.25)
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(CopyoTheme.accent.opacity(0.25), lineWidth: 3)
                .padding(-3.5))
            .allowsHitTesting(false))
    }

    // MARK: 中段

    @ViewBuilder
    private func middle(_ items: [ClipItem]) -> some View {
        if !items.isEmpty {
            cardStrip(items)
        } else if !list.search.isEmpty {
            // 搜索无结果：一行字，不用插画——用户在连续打字，不该每打一个字就跳出一张插画（第 3 条）
            centeredLine(String(localized: "Nothing matches “\(list.search)”"))
        } else if selectedPinboard != nil {
            emptyIllustration(title: String(localized: "This Pinboard is empty"),
                              body: String(localized: "Right-click a card and choose Pin to Pinboard to keep the clips you use most here."),
                              showsHotkey: false)
        } else {
            centeredLine(String(localized: "Nothing of this kind yet"))
        }
    }

    private func centeredLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(CopyoTheme.labelSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 探测出全局快捷键按下去 Copyo 收不到时，不再教用户按它（7.5.1，与菜单栏「打开 Copyo」一致）
    /// 系统不让读剪贴板时不说「复制了就会出现在这里」，原因在下面的 accessNotice 里
    private var historyEmptyState: some View {
        emptyIllustration(title: String(localized: "Nothing here yet"),
                          body: recordingStopped ? nil : String(localized: "Anything you copy shows up here. Copymunk records it in the background — there is nothing you need to do."),
                          showsHotkey: (AppDelegate.shared?.hotkeyStatus ?? .active) == .active)
    }

    /// 历史打不开：这时手里是空的内存库，不记录任何东西，所以面板里只有这一屏，直到修好为止
    private var storeUnavailableState: some View {
        let trouble = AppDelegate.shared?.storeTrouble
        return HStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundStyle(CopyoTheme.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Can’t open your history")
                    .font(CopyoTheme.Dense.Font.emptyTitle)
                    .foregroundStyle(CopyoTheme.label)
                Text(verbatim: trouble?.explanation ?? "")
                    .font(.system(size: 12))
                    .foregroundStyle(metaColor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Try Again") { AppDelegate.shared?.retryStore() }
                    if AppDelegate.shared?.storeURL != nil, trouble?.isStorageFull != true {
                        Button("Back Up and Start Over") { AppDelegate.shared?.backUpAndStartOver() }
                    }
                }
                .padding(.top, 6)
            }
            .frame(maxWidth: 420, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyIllustration(title: String, body: String?, showsHotkey: Bool) -> some View {
        HStack(spacing: 24) {
            EmptyPlate()
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(CopyoTheme.Dense.Font.emptyTitle)
                    .foregroundStyle(CopyoTheme.label)
                if let body {
                    Text(body)
                        .font(.system(size: 12))
                        .lineSpacing(3)   // 12/17
                        .foregroundStyle(metaColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showsHotkey {
                    // 提示行逐字是「keycap + 随时按 ⇧⌘V 唤出这个面板」，句子里也印组合（§01d；gen_v2.py:316-317）。
                    // keycap 与句子都印当前保存的组合；改键后是否随之改印 §01d 标为设计未定，先跟着改
                    let combo = HotkeyConfig.load().displayString
                    HStack(spacing: 6) {
                        KeyCap(text: combo)
                        Text("Press \(combo) anytime to bring up this panel")
                            .font(.system(size: 11))
                            .foregroundStyle(CopyoTheme.labelSecondary)
                    }
                    .padding(.top, 6)
                }
            }
            .frame(maxWidth: 420, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 卡片轨道

    private func cardStrip(_ items: [ClipItem]) -> some View {
        let panelIsKey = controlActiveState == .key || controlActiveState == .active
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                // 每分钟重画一次，卡片上的「3 分钟前」才不会冻住（7.5.4）
                TimelineView(.everyMinute) { timeline in
                    LazyHStack(alignment: .top, spacing: CopyoTheme.Dense.cardGap) {
                        ForEach(Array(items.enumerated()), id: \.element.persistentModelID) { index, item in
                            card(item, index: index, in: items, now: timeline.date,
                                 state: index != selectedIndex ? .normal : (panelIsKey ? .current : .currentInactive))
                        }
                    }
                    // 当前卡的焦点光晕向外扩 7pt：轨道上下左右各留出这一圈，不让 ScrollView 把它裁掉
                    .padding(.vertical, 7)
                    .padding(.horizontal, CopyoTheme.Dense.panelPadding)
                    // 轨道最前端（内距之外）的锚点：滚到这里，第一张卡连同左侧内距一起露出来
                    .background(alignment: .leading) {
                        Color.clear.frame(width: 1).id(Self.stripStartID)
                    }
                }
            }
            .padding(.vertical, -7)
            .padding(.horizontal, -CopyoTheme.Dense.panelPadding)
            // ← → 移动当前卡时把它滚到可视中央（§01「← → 移动当前卡时」、4.6「当前卡滚动跟随」）；减弱动态时同样居中，只是不包动画。
            // 其余来源（单击、⌘⌫ 后的下标调整、换筛选归零）只滚到刚好露出来：单击可视区里偏右的卡时若整轨平移到中央，
            // 用户在原处接着双击，复制到的是邻卡，而面板随即收起，看不到复制错了。§01 与 4.7「单击卡片」都没写单击要居中
            .onChange(of: scrollToStartToken) { _, _ in proxy.scrollTo(Self.stripStartID, anchor: .leading) }
            .onChange(of: selectedIndex) { _, newIndex in
                let anchor: UnitPoint? = centerOnSelect ? .center : nil
                centerOnSelect = false
                // 第一张只滚到它露出来会贴着面板左缘、环被裁掉（← 走回第一张、删到只剩前面几张都会这样）
                if newIndex == 0 {
                    if reduceMotion {
                        proxy.scrollTo(Self.stripStartID, anchor: .leading)
                    } else {
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.stripStartID, anchor: .leading) }
                    }
                    return
                }
                guard let id = items[safe: newIndex]?.persistentModelID else { return }
                if reduceMotion {
                    proxy.scrollTo(id, anchor: anchor)
                } else {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: anchor) }
                }
            }
        }
    }

    private func card(_ item: ClipItem, index: Int, in items: [ClipItem], now: Date, state: CardState) -> some View {
        // 这张卡在屏上期间，替左右各两张预热缩略图与来源图标（7.5.5）；卡片离屏时 task 被取消，
        // 排队中还没开跑的预热随之撤掉。邻居是在 body 里拆好的 Sendable 值，task 里不碰 ClipItem
        let neighbors = ClipPrefetcher.neighbors(of: index, in: items)
        return ClipCardView(item: item,
                     state: state,
                     onPinButton: { pinClicked(item) },
                     onDelete: { deleteClicked(item) },
                     now: now,
                     highlight: list.search,
                     hoverEpoch: hoverEpoch,
                     // 与右键菜单 cardMenu 同序同名（4.7.2、4.4.1）：复制 / 纯文本复制 / 固定（已固定时为取消固定）/ 预览 / 删除。
                     // 「固定到 Pinboard」固定到哪个 Pinboard 与 ⌘P、动作簇图钉是同一处设计空白（4.1.6），沿用图钉按钮的行为
                     accessibilityActions: [
                        CardAccessibilityAction(name: String(localized: "Copy")) { actions.copy(item, false) },
                        CardAccessibilityAction(name: String(localized: "Copy as Plain Text")) { actions.copy(item, true) },
                        CardAccessibilityAction(name: item.pinboard != nil
                                                ? String(localized: "Unpin")
                                                : String(localized: "Pin to Pinboard")) { togglePin(item, at: nil) },
                        CardAccessibilityAction(name: String(localized: "Preview")) {
                            selectedIndex = index
                            previewOpen = true
                        },
                        CardAccessibilityAction(name: String(localized: "Delete")) { delete(item) },
                     ])
            .id(item.persistentModelID)
            .onAppear { list.reach(index, loaded: items.count) }
            .onTapGesture { cardClicked(item, at: index) }
            // 拖出按 kind 注册多种表示、多文件卡交出全部文件（§4.5.2、§4.5.3），见 ClipDragSource
            .modifier(ClipDragSource(item: item))
            // macOS 的右键菜单默认只显示 Label 的文字；第 22 条要求菜单项带 SF Symbol，必须显式要图标
            .contextMenu { cardMenu(item, index: index).labelStyle(.titleAndIcon) }
            .modifier(TrackFrame(active: index == selectedIndex, frame: $currentCardFrame))
            .task(id: neighbors.map(\.id)) { await ClipPrefetcher.warm(neighbors) }
    }

    /// 卡片右键菜单（第 22 条）：复制 / 纯文本复制 / ─ / 固定到 Pinboard ▸（已固定时为取消固定）/ 预览 / ─ / 删除。
    /// 「分享」顺延 1.2；面板空白处不再有右键菜单。
    @ViewBuilder
    private func cardMenu(_ item: ClipItem, index: Int) -> some View {
        Button { actions.copy(item, false) } label: { Label("Copy", systemImage: "doc.on.doc") }
        Button { actions.copy(item, true) } label: { Label("Copy as Plain Text", systemImage: "doc.plaintext") }
        Divider()
        if item.pinboard != nil {
            Button { unpin(item) } label: { Label("Unpin", systemImage: "pin.slash") }
        } else {
            Menu {
                // 每行前一枚 10 × 10、圆角 3 的色点（4.4.1 序 3；gen_v2.py:356-361），见 PinboardSwatch
                ForEach(pinboards) { pinboard in
                    Button { pin(item, to: pinboard) } label: {
                        Label {
                            Text(verbatim: pinboard.name)
                        } icon: {
                            Image(nsImage: PinboardSwatch.image(colorHex: pinboard.colorHex))
                        }
                    }
                }
                if !pinboards.isEmpty { Divider() }
                Button("New Pinboard…") { beginNewPinboard(pinning: item) }
            } label: {
                Label("Pin to Pinboard", systemImage: "pin")
            }
        }
        Button {
            selectedIndex = index
            previewOpen = true
        } label: {
            Label("Preview", systemImage: "eye")
        }
        Divider()
        Button(role: .destructive) { delete(item) } label: { Label("Delete", systemImage: "trash") }
    }

    // MARK: 提示条

    private var hintBar: some View {
        HStack(spacing: 14) {
            if editingPinboard {
                KeyHint(keys: "↩", label: pendingPinItem == nil ? String(localized: "Create") : String(localized: "Create and Pin"))
                KeyHint(keys: "esc", label: String(localized: "Cancel"))
            } else {
                KeyHint(keys: "↩", label: String(localized: "Copy"))
                // 有搜索词时空格就是空格（第 18(d) 条），预览改由 ⌘Y 打开，提示条跟着印 ⌘Y
                KeyHint(keys: list.search.isEmpty ? String(localized: "Space") : "⌘Y", label: String(localized: "Preview"))
                KeyHint(keys: "⌘P", label: String(localized: "Pin"))
                KeyHint(keys: "⌘⌫", label: String(localized: "Delete"))
            }
            Spacer(minLength: 8)
            Text(hintBarTrailing)
                .font(.system(size: 11))
                .foregroundStyle(CopyoTheme.labelSecondary)
                .lineLimit(1)
        }
        .frame(height: CopyoTheme.Dense.hintHeight)
    }

    private var recordingStopped: Bool { AppDelegate.shared?.clipboardAccess.stopsRecording == true }

    /// 系统不让读剪贴板：占用提示条的位置，有没有历史都看得见，面板高度不变，也不挡卡片。
    private var accessNotice: some View {
        notice(ClipboardAccess.explanation, ClipboardAccess.instructions,
               button: String(localized: "Open System Settings"), action: ClipboardAccess.openSystemSettings)
    }

    /// 最近复制的还没存进库，存下之后自己消失
    private var unsavedNotice: some View {
        notice(HistoryStore.unsavedExplanation, [history.unsavedReason],
               button: String(localized: "Try Again"), action: history.retry)
    }

    private func notice(_ explanation: String, _ instructions: [String], button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(CopyoTheme.warning)
                .accessibilityHidden(true)
            // 德语、俄语等在窄屏上两行放不下：先缩小一号，还不行就排三行，三句话哪句都不截断
            ViewThatFits(in: .horizontal) {
                noticeLines([explanation, instructions.joinedSentences()], size: 11)
                noticeLines([explanation, instructions.joinedSentences()], size: 10)
                noticeLines([explanation] + instructions, size: 10)
                    .offset(y: instructions.count > 1 ? 2 : 0)   // 三行时离上面当前卡的光晕远一点
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button(button, action: action)
                .controlSize(.small)
                .fixedSize()
        }
        .frame(height: CopyoTheme.Dense.hintHeight)
    }

    /// 第一句说出了什么事，用粗体；后面是怎么办
    private func noticeLines(_ lines: [String], size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(verbatim: line)
                    .font(.system(size: size, weight: index == 0 ? .semibold : .regular))
                    .foregroundStyle(index == 0 ? CopyoTheme.label : metaColor)
            }
        }
        .lineLimit(1)
        // 横向按内容量宽（ViewThatFits 据此挑），高度多出提示条的部分落在上下的留白里
        .fixedSize(horizontal: false, vertical: true)
    }

    private var hintBarTrailing: String {
        if editingPinboard {
            return pendingPinItem == nil ? "" : String(localized: "The current card is pinned to it once it’s created")
        }
        if !list.search.isEmpty { return String(localized: "Esc clears the search · press again to close") }
        if historyIsEmpty || (selectedPinboard != nil && visibleItems.isEmpty) {
            return String(localized: "Esc to close")
        }
        return String(localized: "Click to copy · double-click or ↩ to copy and go back to your app")
    }

    // MARK: - 键盘

    /// 输入法正在组字（拼音、日文候选还没上屏）时，↩ / 空格 / esc 属于输入法。
    /// 此前 ↩ 走 onSubmit，组字时不会触发；改成 onKeyPress 之后必须自己让路，
    /// 否则用拼音打搜索词时按 ↩ 选字，会直接把当前卡复制走、面板收起。
    private static var isComposingText: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        if Self.isComposingText { return .ignored }
        let items = visibleItems
        let command = press.modifiers.contains(.command)

        if command, let digit = Self.digit(of: press) {
            // ⌘1–9：直接复制第 N 张并收起（第 18(c) 条）
            if let item = items[safe: digit - 1] { actions.copy(item, false) }
            return .handled
        }
        if command {
            switch press.characters.lowercased() {
            case "f":
                // 单焦点下搜索框本来就有焦点；⌘F 的意义是从任何状态回到这里，并全选方便重打
                cancelNewPinboard()
                focus = .search
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                return .handled
            case "p":
                if let item = items[safe: selectedIndex] { togglePin(item, at: currentCardFrame) }
                return .handled
            case "y":
                if items[safe: selectedIndex] != nil { previewOpen.toggle() }
                return .handled
            default:
                break
            }
        }

        switch press.key {
        case .leftArrow, .rightArrow:
            // 从右到左的语言里卡片是从右往左排的：方向键跟着画面走，不跟着序号走
            let forward: KeyEquivalent = layoutDirection == .rightToLeft ? .leftArrow : .rightArrow
            moveSelection(press.key == forward ? 1 : -1)
            return .handled
        case .home:
            selectFromKeyboard(0)
            return .handled
        case .end:
            list.reachEnd()
            selectFromKeyboard(max(0, visibleItems.count - 1))
            return .handled
        case .upArrow, .downArrow:
            // 有意吞掉（第 18(b) 条）：面板是单行横轨，↑↓ 没有含义；
            // 不吞的话会把搜索框的光标甩到行首行尾
            return .handled
        case .tab, Self.backTab:
            // ⇧⇥ 在 AppKit 里来的是 back-tab（U+0019），不是带 shift 的 .tab
            if !historyIsEmpty {
                cycleFilter(backward: press.key == Self.backTab || press.modifiers.contains(.shift))
            }
            return .handled
        case .escape:
            handleEscape()
            return .handled
        case .space where list.search.isEmpty:
            // 搜索框有字时空格就是空格（第 18(d) 条）；那时要预览用 ⌘Y
            if items[safe: selectedIndex] != nil { previewOpen.toggle() }
            return .handled
        case .delete where command, Self.backspace where command:
            // 真实键盘上 ⌘⌫ 来的是 U+007F，而 KeyEquivalent.delete 是 U+0008——只认后者的话按键落回文本框，
            // 变成「删到行首」（1.1 就是这样，⌘⌫ 从来没删掉过卡片）
            if let item = items[safe: selectedIndex] { delete(item) }
            return .handled
        case .return:
            guard let item = items[safe: selectedIndex] else { return .handled }
            // ⇧↩ 纯文本复制（第 17 条）。1.1 的 ⌥↩ 在 1.2 留作隐藏别名，1.3 起移除
            actions.copy(item, press.modifiers.contains(.shift))
            return .handled
        default:
            return .ignored
        }
    }

    /// ⌘1–9 里的那个数字，不是就返回 nil。先认字符；字符不是 1–9 时再认键位：
    /// 法语等布局不按 Shift 时数字键给的是 `&é"'(…`，阿拉伯语小键盘给的是阿拉伯数字。
    /// 键位只在没有同时按别的修饰键时算，⌘⇧3、⌥⌘3 之类各布局原来是什么还是什么
    private static func digit(of press: KeyPress) -> Int? {
        if let digit = Int(press.characters), (1...9).contains(digit) { return digit }
        guard press.modifiers.isDisjoint(with: [.shift, .option, .control]),
              let event = NSApp.currentEvent, event.type == .keyDown else { return nil }
        return digitKeyCodes[event.keyCode]
    }

    private static let digitKeyCodes: [UInt16: Int] = {
        let codes = [
            [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9],
            [kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
             kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9],
        ]
        return Dictionary(uniqueKeysWithValues: codes.flatMap { row in row.enumerated().map { (UInt16($1), $0 + 1) } })
    }()

    private static let backTab = KeyEquivalent("\u{19}")
    private static let backspace = KeyEquivalent("\u{7F}")

    private func moveSelection(_ delta: Int) {
        list.reach(selectedIndex + delta, loaded: visibleItems.count)
        let count = visibleItems.count
        guard count > 0 else { return }
        selectFromKeyboard(min(max(0, selectedIndex + delta), count - 1))
    }

    /// 单击选中并复制、面板不收起；双击复制并收起，与 ↩ 相同（4.1.6）。
    /// 双击按 AppKit 的 `clickCount` 判，不用 `onTapGesture(count: 2)`：那样单击要等双击判定落空才生效，
    /// 两下之间的微动容忍也比系统严，常要点好几下才复制上。
    /// 第二下只在落到当前卡上时收起：第一下若把半露的卡滚开，第二下落到邻卡，就按单击处理这张邻卡
    private func cardClicked(_ item: ClipItem, at index: Int) {
        let clicks = Self.clickCount
        if clicks >= 2, clickRunRemoved { return }
        clickRunRemoved = false
        if clicks >= 2, index == selectedIndex {
            actions.copy(item, false)
        } else {
            selectedIndex = index
            actions.copyKeepingOpen(item)
        }
    }

    /// 垃圾桶按钮。连点两下只删一张：第一下删完，后一张补到静止的指针底下，第二下会落在它身上——
    /// 点在卡上就被当成双击，复制它并收起面板；动作簇已经跟着出来的话，又会把它也删掉。
    /// 所以这一串连点里已经有一张离开了列表，后面的几下都不算
    private func deleteClicked(_ item: ClipItem) {
        if Self.clickCount >= 2, clickRunRemoved { return }
        clickRunRemoved = true
        delete(item)
    }

    /// 图钉按钮。停在某个 Pinboard 时，取消固定的卡也会离开列表，连点两下的后果和垃圾桶一样，
    /// 见 deleteClicked。其余情况卡还在原处，不拦
    private func pinClicked(_ item: ClipItem) {
        if Self.clickCount >= 2, clickRunRemoved { return }
        clickRunRemoved = item.pinboard != nil && selectedPinboard != nil
        togglePin(item, at: nil)
    }

    /// 当前这一下是连点里的第几下。不是鼠标触发的（旁白、键盘）算 1：别的事件读 `clickCount` 会抛异常
    private static var clickCount: Int {
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type) else { return 1 }
        return event.clickCount
    }

    /// 键盘移动当前卡：记下来源，`onChange(of: selectedIndex)` 据此滚到可视中央。
    /// 下标没变（已在两端再按）时不置标记，免得它残留到下一次单击上
    private func selectFromKeyboard(_ index: Int) {
        guard index != selectedIndex else { return }
        centerOnSelect = true
        selectedIndex = index
    }

    /// ⇥ / ⇧⇥ 在六项类型筛选间循环（第 18(a) 条）；停在某个 Pinboard 时 ⇥ 回到「全部」
    private func cycleFilter(backward: Bool) {
        let filters = Self.kindFilters
        let count = filters.count
        let current: Int
        if case .kind(let kind) = list.scope, let index = filters.firstIndex(of: kind) {
            current = index
        } else {
            list.scope = .kind(nil)
            return
        }
        let next = (current + (backward ? count - 1 : 1)) % count
        list.scope = .kind(filters[next])
    }

    /// esc 多级：关预览 → 清搜索 → 关面板
    private func handleEscape() {
        if previewOpen {
            previewOpen = false
        } else if !list.search.isEmpty {
            list.search = ""
        } else {
            actions.close()
        }
    }

    // MARK: - 预览

    /// 预览开着时要跟着当前卡走；这里给 onChange 一个可比较的键
    private func previewTarget(_ items: [ClipItem]) -> PersistentIdentifier? {
        items[safe: selectedIndex]?.persistentModelID
    }

    private func syncPreview(_ items: [ClipItem]) {
        guard previewOpen, let item = items[safe: selectedIndex] else {
            if previewOpen && items.isEmpty { previewOpen = false }
            actions.preview(nil)
            return
        }
        actions.preview(item)
    }

    // MARK: - Pinboard

    /// 图钉按钮与 ⌘P：已固定就取消固定，否则在卡片旁弹出 Pinboard 列表
    private func togglePin(_ item: ClipItem, at anchor: CGRect?) {
        if item.pinboard != nil {
            unpin(item)
            return
        }
        // 每行前的色点与右键子菜单同一枚（PinboardSwatch），三处 Pinboard 列表长得一样
        var entries: [PopupMenu.Entry] = pinboards.map { pinboard in
            .item(title: pinboard.name, image: PinboardSwatch.image(colorHex: pinboard.colorHex),
                  action: { pin(item, to: pinboard) })
        }
        if !entries.isEmpty { entries.append(.separator) }
        entries.append(.item(title: String(localized: "New Pinboard…"), symbol: "plus",
                             action: { beginNewPinboard(pinning: item) }))
        let point: NSPoint
        if let anchor, anchor != .zero {
            point = actions.toScreen(CGPoint(x: anchor.minX + 12, y: anchor.minY + 36))
        } else {
            point = NSEvent.mouseLocation
        }
        PopupMenu.show(entries, at: point)
    }

    private func showPinboardChipMenu() {
        var entries: [PopupMenu.Entry] = []
        if let current = selectedPinboard {
            entries.append(.item(title: String(localized: "Show All History"), symbol: "clock",
                                 action: { list.scope = .kind(nil) }))
            entries.append(.separator)
            entries += pinboards.map { pinboard in
                .item(title: pinboard.name, image: PinboardSwatch.image(colorHex: pinboard.colorHex),
                      checked: pinboard.persistentModelID == current.persistentModelID,
                      action: { list.scope = .pinboard(pinboard.persistentModelID) })
            }
            entries.append(.separator)
            entries.append(.item(title: String(localized: "New Pinboard…"), symbol: "plus",
                                 action: { beginNewPinboard(pinning: nil) }))
            entries.append(.item(title: String(localized: "Delete Pinboard “\(current.name)”"), symbol: "trash",
                                 destructive: true, action: { deletePinboard(current) }))
        } else {
            entries += pinboards.map { pinboard in
                .item(title: pinboard.name, image: PinboardSwatch.image(colorHex: pinboard.colorHex),
                      action: { list.scope = .pinboard(pinboard.persistentModelID) })
            }
            if !entries.isEmpty { entries.append(.separator) }
            entries.append(.item(title: String(localized: "New Pinboard…"), symbol: "plus",
                                 action: { beginNewPinboard(pinning: nil) }))
        }
        let frame = pinboardChipFrame
        PopupMenu.show(entries, at: actions.toScreen(CGPoint(x: frame.minX, y: frame.maxY + 4)))
    }

    private func beginNewPinboard(pinning item: ClipItem?) {
        pendingPinItem = item
        newPinboardName = ""
        editingPinboard = true
        previewOpen = false
        Task { @MainActor in focus = .newPinboard }
    }

    private func cancelNewPinboard() {
        guard editingPinboard else { return }
        editingPinboard = false
        pendingPinItem = nil
        newPinboardName = ""
        focus = .search
    }

    private func createPinboard() {
        let name = newPinboardName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            cancelNewPinboard()
            return
        }
        // 从卡片发起时，建好顺带把那张卡固定进去（第 20 条）。没建成时输入框留着，名字不用重打
        guard attempt({ try history.createPinboard(named: name, sortIndex: (pinboards.last?.sortIndex ?? -1) + 1,
                                                   pinning: pendingPinItem) }) else { return }
        cancelNewPinboard()
    }

    private func pin(_ item: ClipItem, to pinboard: Pinboard) {
        attempt { try history.pin(item, to: pinboard) }
    }

    private func unpin(_ item: ClipItem) {
        attempt { try history.unpin(item) }
    }

    /// 做一件要存进库的事。没存成时库和界面都已经恢复原样，这里负责说一声
    @discardableResult
    private func attempt(_ action: () throws -> Void) -> Bool {
        do {
            try action()
            return true
        } catch {
            actions.didFail(error)
            return false
        }
    }

    private func deletePinboard(_ pinboard: Pinboard) {
        // 下面就要读它的条目
        guard attempt({ try history.checkReady() }) else { return }
        let items = pinboard.items ?? []
        // 预览窗会挡住确认框（控制器那边已经收起），这里的状态跟着对齐
        previewOpen = false
        guard items.isEmpty || actions.confirmDeletePinboard(pinboard.name, items.count) else { return }
        // 确认框开着时它可能已经被 iCloud 那边删掉了
        guard pinboard.modelContext != nil else { return }
        let id = pinboard.persistentModelID
        guard attempt({ try history.deletePinboard(pinboard) }) else { return }
        if list.scope == .pinboard(id) { list.scope = .kind(nil) }
    }

    // MARK: - 其他操作

    private func resetForShow() {
        // 面板每次呼出时重置瞬时状态（截图模式下重置到注入的演示状态）；筛选范围保留
        list.search = Self.initialSearch
        selectedIndex = 0
        restartStrip()
        previewOpen = Self.initialPreview
        editingPinboard = false
        pendingPinItem = nil
        newPinboardName = ""
        syncIndicator = SyncIndicator.current()
        if AppDelegate.shared?.cloudKitActive == true { AppDelegate.shared?.cloudSyncHealth.accountMayHaveChanged() }
        if case .pinboard(let id) = list.scope, !pinboards.contains(where: { $0.persistentModelID == id }) {
            list.scope = .kind(nil)
        }
        // 历史为空时筛选行是藏起来的，别让一个看不见的筛选挡住第一条真实剪贴
        if historyIsEmpty { list.scope = .kind(nil) }
        focus = .search
        // 面板唤出：首屏与紧随其后的几张先排进后台加载（7.5.5）。面板还在淡入，卡片上屏时多半已经是真图；
        // 已经在缓存里的直接命中，不会重复读盘
        warmUp?.cancel()
        warmUp = Task { await ClipPrefetcher.warm(ClipPrefetcher.firstScreen(of: visibleItems)) }
        // previewOpen 可能本来就是这个值（-demoPreview），onChange 不会触发；
        // 等这一轮跑完、面板已经上屏，再主动同步一次预览窗
        Task { @MainActor in syncPreview(visibleItems) }
    }

    private func delete(_ item: ClipItem) {
        // 先记下删之前的数量：@Query 要到下一次渲染才反映删除，删完立刻数会把被删的那条也算进去
        let countBefore = visibleItems.count
        let hadMore = list.hasMore(than: countBefore)
        let deleted: DeletedClip
        do {
            deleted = try history.delete(item)
        } catch {
            return actions.didFail(error)
        }
        if selectedIndex >= countBefore - 1, !hadMore {
            selectedIndex = max(0, countBefore - 2)
        }
        // ⌘Z 撤销（4.1.6）由面板控制器记账、重建，撤回后经 .copyoDidRestoreClip 把当前卡拨回原位
        actions.didDelete(deleted)
    }

    private func restartStrip() {
        hoverEpoch += 1
        scrollToStartToken += 1
    }

    private static let stripStartID = "strip-start"
}

/// 只给当前卡记下它在窗口里的位置（⌘P 的 Pinboard 菜单要弹在它旁边）。
/// 修饰符恒定挂在每张卡上、只有当前卡产出值：若按 active 在两个分支间切换，视图身份会变，
/// 换卡时新旧两张都被整棵重建——焦点环的 spring 动画播不出来，悬停态也会被清零。
private struct TrackFrame: ViewModifier {
    let active: Bool
    @Binding var frame: CGRect

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect?.self) { active ? $0.frame(in: .global) : nil } action: { newFrame in
            if let newFrame { frame = newFrame }
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

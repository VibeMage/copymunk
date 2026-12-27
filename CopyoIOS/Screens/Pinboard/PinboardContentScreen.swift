import CopyoCore
import SwiftData
import SwiftUI
import UIKit

/// 单个 Pinboard 的内容页（设计 03b）。
/// 标题 = 名称 + chevron，点开是重命名 / 图标 / 颜色 / 排序 / 全部复制 / 删除；
/// 副行「N 条 · 当前排序」；正文是与历史页同一套的双列瀑布流。
///
/// 这一层只拿着 `board`，别往里加 `@Query`。iPhone 上这一页是列表推出来的，页内的 `navigationDestination`
/// 一变，导航栈就会把列表那边的目的地重建一次。`@Query` 只能在 init 里建，每次都是新的、和上次比不出相等，
/// 于是正文重算、目的地又变、再重建，停不下来：一打开详情整个 App 就卡死。
/// 查询放到下一层之后，重建出来的这一层和上次相等，到这里就停了。
struct PinboardContentScreen: View {
    let board: Pinboard

    var body: some View {
        PinboardContent(board: board)
    }
}

private struct PinboardContent: View {
    let board: Pinboard
    /// 这个板里的条目。不能读 `board.items`：别的设备同步来的增删不会反映到那个数组上，
    /// 已经删掉的会一直留在屏幕上，点开就是一条不存在的内容
    @Query private var storedItems: [ClipItem]
    /// 这个板自己。别的设备把它删掉之后就查不到了
    @Query private var storedBoard: [Pinboard]

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 分栏 detail 列会把它设成 true，判据与 `HistoryScreen` 同一条：
    /// iPad 侧栏里点板和点「历史」要落在同一套三列网格、同一个 24pt 页边上，切换时版面不跳
    @Environment(\.copyoIsSplitDetail) private var isSplitDetail

    @AppStorage(PinboardPreferences.contentSort, store: IOSSettings.defaults)
    private var contentSortRaw = PinboardContentSort.pinnedTime.rawValue

    /// 整个网格的宽度。只存它，列数与列宽都现算：字号一变列数就可能变，而那时宽度没变、不会再回调一次
    @State private var gridWidth: CGFloat = 0
    @State private var showsRename = false
    @State private var showsNewPinboard = false
    @State private var showsDeleteConfirmation = false
    /// 删除流程一旦开始就不再从模型读任何值：`dismiss()` 只是发起 pop，
    /// 返回动画的两三百毫秒里视图还在树上，body 会重算，而那时对象可能已经失效。
    @State private var isDeleting = false
    @State private var lastName = ""
    /// 旁白的「分享」动作准备好的载荷（`nil` = 没在分享）。见 `ShareSheet` 上面的说明。
    /// 存**算好的** activityItems 而不是条目本身：拼载荷要写临时文件，
    /// 那次 I/O 属于「用户点了分享」这一下，不能留在 `.sheet` 的内容闭包里跟着视图更新反复跑
    @State private var sharePayload: SharePayload?
    /// 长按菜单与旁白的「预览」「打开详情」。与历史页一样挂在屏幕这一层：
    /// 卡片在懒加载的网格里，自带一份目的地会随卡片回收而失效
    @State private var previewItem: ClipItem?
    @State private var detailItem: ClipItem?
    /// 详情的 zoom 转场，`sourceID` 是条目自己的标识，与历史页同一套写法
    @Namespace private var zoomNamespace

    /// 旁白「分享」的载荷。`.sheet(item:)` 要一个 `Identifiable`，就拿条目自己的标识当 id
    private struct SharePayload: Identifiable {
        let id: PersistentIdentifier
        let items: [Any]

        /// 图片还没下载完、或者解不开，没有东西可分享时是 nil
        init?(item: ClipItem) {
            guard let items = PinboardContent.activityItems(for: item) else { return nil }
            id = item.persistentModelID
            self.items = items
        }
    }

    /// 当前动态字体相对默认档的倍率，交给 `ClipCard.estimatedHeight` 修正估高。
    /// 卡片里的字会跟着辅助功能字号放大，估高还按默认档算的话两列会一高一矮
    @ScaledMetric(relativeTo: .subheadline) private var typeScale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(board: Pinboard) {
        self.board = board
        let id = board.persistentModelID
        _storedItems = Query(filter: #Predicate<ClipItem> { $0.pinboard?.persistentModelID == id })
        _storedBoard = Query(filter: #Predicate<Pinboard> { $0.persistentModelID == id })
    }

    /// 板已经没了：正在自己删，或者被别的设备删掉了。这时不能再从 `board` 上读任何东西
    private var isGone: Bool { isDeleting || storedBoard.isEmpty }

    /// iPad 分栏里的内容区（设计 09 / spec 3.14）：三列、页边 24、没有浮动标签栏。
    /// 只看分栏标志就够：窄到按 iPhone 排的 iPad 走的是标签栏布局，这一屏不会在 detail 列里
    private var isRegularLayout: Bool {
        horizontalSizeClass == .regular && isSplitDetail
    }

    /// 常规字号下 iPhone 双列、iPad 三列；最大的几档字号放不下时再减
    private var columns: Int {
        ClipCard.columnCount(atMost: isRegularLayout ? 3 : 2,
                             in: gridWidth,
                             spacing: CopyoTheme.Metrics.gridGap,
                             size: dynamicTypeSize)
    }

    private var columnWidth: CGFloat {
        guard gridWidth > 0 else { return 170 }
        let columns = columns
        return max(80, (gridWidth - CopyoTheme.Metrics.gridGap * CGFloat(columns - 1)) / CGFloat(columns))
    }

    private var pageInset: CGFloat {
        isRegularLayout ? CopyoTheme.Metrics.pageInsetPad : CopyoTheme.Metrics.pageInset
    }

    private var contentSort: PinboardContentSort {
        PinboardContentSort(rawValue: contentSortRaw) ?? .pinnedTime
    }

    private var items: [ClipItem] {
        guard !isGone else { return [] }
        return contentSort.sort(storedItems)
    }

    /// 标题与确认框都走它：板没了之后读记下的名字，不碰模型
    private var displayName: String {
        isGone ? lastName : board.name
    }

    /// 设计 03b 的副行：`6 条 · 按固定时间`
    private var subtitle: String {
        let count = items.count
        let countText = count == 1
            ? String(localized: "1 item")
            : String(format: String(localized: "%lld items"), count)
        return "\(countText) · \(contentSort.title)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(subtitle)
                    .font(CopyoTheme.Fonts.footnote)
                    .foregroundStyle(CopyoTheme.labelSecondary)
                    .padding(.bottom, CopyoTheme.Metrics.gridGap)
                if items.isEmpty {
                    EmptyState(symbol: "pin",
                               title: String(localized: "Nothing pinned yet"),
                               message: String(localized: "Swipe a card right in History, or long-press it and pick this pinboard."))
                        .padding(.top, 80)
                } else {
                    grid
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, pageInset)
            // 浮动标签栏只在 iPhone 布局里有，分栏里不必给它让位
            .padding(.bottom, isRegularLayout
                     ? 24
                     : CopyoTheme.Metrics.tabBarHeight + CopyoTheme.Metrics.tabBarBottomInset)
        }
        .background(CopyoTheme.bgGrouped)
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        // 设计 03b 的标题带 chevron、点开就是这个菜单。用系统的 title menu 而不是自绘 principal item：
        // principal item 会把返回按钮的「Pinboard」标签挤掉，只剩一个箭头。
        .toolbarTitleMenu { boardMenu }
        .overlay(alignment: .topTrailing) { demoMenuPreview }
        .renamePinboardAlert(isPresented: $showsRename, currentName: displayName) { newName in
            ifStillExists { model.rename(board, to: newName) }
        }
        .newPinboardAlert(isPresented: $showsNewPinboard) { name in
            _ = model.createPinboard(named: name,
                                     iconName: PinboardAppearance.defaultSymbol,
                                     colorHex: PinboardAppearance.nextColorHex(existingCount: model.pinboards().count))
        }
        .alert(String(format: String(localized: "Delete “%@”?"), displayName),
               isPresented: $showsDeleteConfirmation) {
            Button(String(localized: "Cancel"), role: .cancel) { }
            Button(String(localized: "Delete"), role: .destructive) { deleteBoard() }
        } message: {
            Text(String(localized: "Its clips go back to History and are not deleted."))
        }
        .checksLibrary(after: _storedItems.fetchError ?? _storedBoard.fetchError)
        .onChange(of: displayName, initial: true) { _, name in lastName = name }
        .onChange(of: storedBoard.isEmpty, initial: true) { _, isEmpty in
            if isEmpty, !isDeleting { leaveIfGone() }
        }
        .onChange(of: model.pageJumps) { _, _ in closePopups() }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(activityItems: payload.items)
        }
        .sheet(item: $previewItem) { item in
            ClipPreviewSheet(item: item)
        }
        .navigationDestination(item: $detailItem) { item in
            ClipDetailScreen(item: item)
                .navigationTransition(.zoom(sourceID: item.persistentModelID, in: zoomNamespace))
        }
    }

    private func closePopups() {
        showsRename = false
        showsNewPinboard = false
        showsDeleteConfirmation = false
        sharePayload = nil
        previewItem = nil
    }

    /// 这个板被别的设备删掉之后，留在这一页只会继续读一个失效的对象，提示过就退出去
    private func ifStillExists(_ change: () -> Void) {
        if model.confirmExists(board) { change() } else { leave() }
    }

    /// 开着的时候被别的设备删掉：上面叠着的框和详情一起收，退出这一页。
    /// 查询读不出来时也是空的，那不算没了，由 `checksLibrary` 去管
    private func leaveIfGone() {
        guard _storedBoard.fetchError == nil, !model.confirmExists(board, keepingUndo: true) else { return }
        leave()
    }

    private func leave() {
        closePopups()
        detailItem = nil
        dismiss()
    }

    /// 与 `ClipDetailScreen` 的删除对齐：先退出、等返回动画走完再删。
    /// 同一个 runloop 里 `dismiss()` 之后立刻删，视图还在屏幕上就会读到已失效的模型；
    /// iPad 分栏里 `dismiss()` 更是空操作，只能靠 `isDeleting` 把读取全部挡掉
    /// （detail 列的复位由 `AppModel.delete(_ board:)` 负责）。
    private func deleteBoard() {
        // 确认框开着的时候已经被别的设备删掉了：没什么可删的，离开这一页
        guard model.confirmExists(board) else { return dismiss() }
        isDeleting = true
        let selection = model.sidebarSelection
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            // 没删成：板还在。iPad 分栏已经跳去历史了，选回这个板，内容也还回来
            if !model.delete(board) {
                isDeleting = false
                if isRegularLayout { model.sidebarSelection = selection }
            }
        }
    }

    // MARK: - 网格

    private var grid: some View {
        let columnWidth = columnWidth
        return MasonryGrid(items: items,
                    columns: columns,
                    estimatedHeight: { ClipCard.estimatedHeight(for: $0,
                                                                width: columnWidth,
                                                                dense: false,
                                                                typeScale: typeScale) }) { item in
            // 与历史页一致：轻点即复制。
            //
            // 必须是**真按钮**，不能像原来那样往 `ClipCard` 上挂一个 `.onTapGesture`：
            // 裸手势不会给这张卡任何可激活性，旁白读完卡片内容就滑过去了，
            // 于是 Pinboard 里一条都复制不出来——这一屏对旁白用户是只读的。
            Button {
                model.copy(item)
            } label: {
                ClipCard(item: item, width: columnWidth)
            }
            .buttonStyle(.plain)
            .contextMenu { cardMenu(for: item) }
            .matchedTransitionSource(id: item.persistentModelID, in: zoomNamespace)
            // 长按菜单靠不住：`ClipCard` 已经是一个合成好的旁白元素，菜单项不一定会
            // 冒成转子里的自定义动作。把菜单里几条**不带子菜单**的动作原样挂一遍，
            // 转子里就点得到了。移到别的板要选板，只有子菜单能表达，仍然留给长按菜单。
            .accessibilityAction(named: String(localized: "Preview")) {
                if model.confirmExists(item) { previewItem = item }
            }
            .accessibilityAction(named: String(localized: "Open Details")) {
                if model.confirmExists(item) { detailItem = item }
            }
            .accessibilityAction(named: String(localized: "Copy as Plain Text")) {
                model.copyPlainText(item)
            }
            .accessibilityAction(named: String(localized: "Share")) {
                guard model.confirmExists(item) else { return }
                sharePayload = SharePayload(item: item)
                if sharePayload == nil { model.sayWhyImageFailed(item) }
            }
            .accessibilityAction(named: String(localized: "Unpin")) {
                model.unpin(item)
            }
            .accessibilityAction(named: String(localized: "Delete")) {
                model.delete(item)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            gridWidth = width
        }
    }

    @ViewBuilder
    private func cardMenu(for item: ClipItem) -> some View {
        Button {
            model.copy(item)
        } label: {
            Label(String(localized: "Copy"), systemImage: "doc.on.doc")
        }
        Button {
            model.copyPlainText(item)
        } label: {
            Label(String(localized: "Copy as Plain Text"), systemImage: "doc.plaintext")
        }
        // 与历史页的长按菜单一致：触屏上看全文、进详情只有这两个入口（轻点是复制）。
        // 1.3.1 只给历史页加了，板里漏了，用户来信指出
        Button {
            if model.confirmExists(item) { previewItem = item }
        } label: {
            Label(String(localized: "Preview"), systemImage: "eye")
        }
        Button {
            if model.confirmExists(item) { detailItem = item }
        } label: {
            Label(String(localized: "Open Details"), systemImage: "info.circle")
        }
        ClipShareLink(item: item) {
            Label(String(localized: "Share"), systemImage: "square.and.arrow.up")
        }
        Divider()
        PinboardPickerMenu(boards: model.pinboards(),
                           current: board,
                           onSelect: { model.pin(item, to: $0) },
                           onCreate: { showsNewPinboard = true })
        Button {
            model.unpin(item)
        } label: {
            Label(String(localized: "Unpin"), systemImage: "pin.slash")
        }
        Divider()
        Button(role: .destructive) {
            model.delete(item)
        } label: {
            Label(String(localized: "Delete"), systemImage: "trash")
        }
    }

    // MARK: - 旁白的分享

    /// 分享面板的载荷。优先级必须和 `ClipTransferable.transferRepresentation`
    /// （`CopyoIOS/UI/ClipDragPayload.swift`）逐条对上：**PNG → RTF → URL → 纯文本**。
    /// 图片只给 PNG，不给文字。
    /// 长按菜单的「分享」走那份声明，转子的「分享」走这里。两边不一致的后果是
    /// 同一条富文本条目时而带格式、时而不带——而且只有旁白用户会踩到，没人会来报这个。
    ///
    /// 图片与富文本都写成临时文件再递 URL，而不是直接递 `UIImage` / `Data`：
    /// `UIActivityViewController` 的 activityItems 里没有地方声明「这段 Data 是 RTF」，
    /// 不说类型的话接收方只当它是一团字节，格式照样丢。文件 URL 靠扩展名带类型，
    /// 顺手把文件名也带上了——`ClipTransferable` 的 PNG 表示正是用 `.suggestedFileName` 起的名，
    /// 而原来这里递的是 `UIImage`，存进「文件」App 会拿到一个系统随手起的名字。
    ///
    /// **仅剩的一处差别是富文本的文件名。** `ClipTransferable` 的 RTF 表示没有 `.suggestedFileName`，
    /// 名字由系统定；这里按标题起。两边的内容和类型一致，只有名字不同——
    /// 为了对齐这一点而把名字也交回给系统，不值当。
    ///
    /// 写不成就退回原来的 `UIImage` / 纯文本——少一层格式，总好过分享面板弹不出来。
    private static func activityItems(for item: ClipItem) -> [Any]? {
        if item.kind == .image {
            guard let data = item.exportedPNG else { return nil }
            if let url = temporaryFile(data, named: shareFileName(for: item), pathExtension: "png") {
                return [url]
            }
            return UIImage(data: data).map { [$0] }
        }
        if item.kind == .richText, let rtf = item.rtfData,
           let url = temporaryFile(rtf, named: shareFileName(for: item), pathExtension: "rtf") {
            return [url]
        }
        if let url = item.linkURL { return [url] }
        return [item.plainText ?? item.displayTitle]
    }

    /// 与 `ClipTransferable.suggestedName` 同一套：标题前 40 字，空标题（图片就是空串）回落 `Copyo`。
    /// 多一步换掉 `/` 与 `:`——它们在文件名里是路径分隔符，在剪贴板正文里却随处可见（URL、时刻）；
    /// `ClipTransferable` 不必管这个，CoreTransferable 自己会处理。
    private static func shareFileName(for item: ClipItem) -> String {
        let title = item.displayTitle.isEmpty ? "Copymunk" : String(item.displayTitle.prefix(40))
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\n\r"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Copymunk" : cleaned
    }

    /// 写进 tmp 并交出 URL。同名直接覆盖：反复分享同一条只会留下一个文件，
    /// tmp 目录本来就归系统回收，不必自己排清理。
    private static func temporaryFile(_ data: Data, named name: String, pathExtension: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
            .appendingPathExtension(pathExtension)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - 标题菜单

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                boardMenu
            } label: {
                // 设计 03b 右上是与详情页同一枚 accent 色 ellipsis.circle。iOS 26 玻璃导航栏默认画成单色，
                // 只能在字形上点名要颜色——**不要**改成给 Menu 挂 `.tint`：iPad 分栏里它和同步胶囊同在一条栏上，
                // 挂了 tint 整个窗口一帧都画不出来（实测白屏，主线程空闲、首帧从未提交）
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(CopyoTheme.accent)
            }
            .accessibilityLabel(String(localized: "More"))
        }
    }

    @ViewBuilder
    private var boardMenu: some View {
        Button {
            showsRename = true
        } label: {
            Label(PinboardMenuLabels.rename, systemImage: "pencil")
        }
        Menu {
            Picker(PinboardMenuLabels.icon, selection: iconBinding) {
                ForEach(PinboardAppearance.symbols, id: \.self) { symbol in
                    Label(symbol, systemImage: symbol).tag(symbol)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(PinboardMenuLabels.icon, systemImage: iconBinding.wrappedValue)
        }
        Menu {
            Picker(PinboardMenuLabels.color, selection: colorBinding) {
                ForEach(PinboardAppearance.palette, id: \.self) { hex in
                    Label {
                        Text(verbatim: hex)
                    } icon: {
                        Image(systemName: "circle.fill")
                            .foregroundStyle(Color(hexString: hex) ?? CopyoTheme.accent)
                    }
                    .tag(hex)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(PinboardMenuLabels.color, systemImage: "paintpalette")
        }
        Menu {
            Picker(PinboardMenuLabels.sortBy, selection: $contentSortRaw) {
                ForEach(PinboardContentSort.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(PinboardMenuLabels.sortBy, systemImage: "arrow.up.arrow.down")
        }
        Button {
            model.copyAllAsPlainText(items)
        } label: {
            Label(PinboardMenuLabels.copyAll, systemImage: "doc.plaintext")
        }
        // 空板、只有图片的板：没有文字可复制
        .disabled(!items.contains { AppModel.copyableText(of: $0) != nil })
        Divider()
        Button(role: .destructive) {
            showsDeleteConfirmation = true
        } label: {
            Label(PinboardMenuLabels.deleteBoard, systemImage: "trash")
        }
    }

    // 两个 Binding 的 getter 会随菜单一起重算，删除流程里同样不能碰模型
    private var iconBinding: Binding<String> {
        Binding(get: { isGone ? PinboardAppearance.defaultSymbol : PinboardAppearance.symbol(for: board) },
                set: { symbol in ifStillExists { model.setAppearance(of: board, iconName: symbol) } })
    }

    private var colorBinding: Binding<String> {
        Binding(get: { isGone ? PinboardAppearance.palette[0] : PinboardAppearance.colorHex(for: board) },
                set: { hex in ifStillExists { model.setAppearance(of: board, colorHex: hex) } })
    }

    // MARK: - 截图辅助

    /// SwiftUI 的 `Menu` 没法用代码展开，`simctl` 也点不了屏幕，
    /// 所以带 `-demoMenu` 启动时按设计 03b 的样式画一张静态菜单，只为截图核对。
    @ViewBuilder
    private var demoMenuPreview: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-demoMenu") {
            PinboardMenuPreview(board: board)
                .padding(.trailing, 16)
                .padding(.top, 6)
        }
        #endif
    }
}

/// 系统分享面板。旁白的「分享」动作只能走它：`ShareLink` 必须被点一下才会弹，
/// 辅助功能自定义动作点不了它，只能自己把 `UIActivityViewController` 端出来。
private struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// 标题菜单的文案。真菜单与截图用的静态菜单共用同一份，改文案不会只改到一边。
enum PinboardMenuLabels {
    static var rename: String { String(localized: "Rename") }
    static var icon: String { String(localized: "Icon") }
    static var color: String { String(localized: "Color") }
    static var sortBy: String { String(localized: "Sort By") }
    static var copyAll: String { String(localized: "Copy All as Plain Text") }
    static var deleteBoard: String { String(localized: "Delete Pinboard") }
}

#if DEBUG
/// 设计 3.11 的上下文菜单外观（宽 230、radius 14、行高 44、破坏项前 8pt 分隔块）。
/// 只在 `-demoMenu` 截图时出现，正常运行永远走系统 `Menu`。
///
/// 这里的字号与行高**故意**写死、不跟随动态字体：它是设计稿那张图的复刻，
/// 存在的意义就是逐像素对稿。真菜单是系统 `Menu`，字号该怎么放大怎么放大。
private struct PinboardMenuPreview: View {
    let board: Pinboard

    private var entries: [(title: String, symbol: String)] {
        [(PinboardMenuLabels.rename, "pencil"),
         (PinboardMenuLabels.icon, PinboardAppearance.symbol(for: board)),
         (PinboardMenuLabels.color, "paintpalette"),
         (PinboardMenuLabels.sortBy, "arrow.up.arrow.down"),
         (PinboardMenuLabels.copyAll, "doc.plaintext")]
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                row(title: entry.title, symbol: entry.symbol, destructive: false)
                if index < entries.count - 1 {
                    Rectangle()
                        .fill(CopyoTheme.separator)
                        .frame(height: 0.5)
                }
            }
            Rectangle()
                .fill(CopyoTheme.menuSeparator)
                .frame(height: 8)
            row(title: PinboardMenuLabels.deleteBoard, symbol: "trash", destructive: true)
        }
        .frame(width: 230)
        // 设计的 menu token 是「86% 不透明的近白/深灰」压在 blur 上，两层顺序不能反
        .background(CopyoTheme.menu, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(CopyoTheme.glassStroke, lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.25), radius: 20, y: 12)
    }

    private func row(title: String, symbol: String, destructive: Bool) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 17))
                .lineLimit(1)
            Spacer(minLength: 8)
            Image(systemName: symbol)
                .font(.system(size: 16))
        }
        .foregroundStyle(destructive ? CopyoTheme.destructive : CopyoTheme.label)
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
}
#endif

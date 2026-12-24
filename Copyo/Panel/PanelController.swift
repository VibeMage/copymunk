import AppKit
import CopyoCore
import SwiftData
import SwiftUI

/// 无边框面板：允许成为 key window 以接收键盘输入（搜索、方向键导航）
final class SlidePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// ⌘Z 先问这里：返回 true 表示撤回了一次删除。
    var undoDelete: (() -> Bool)?

    /// ⌘Z 在 keyDown 之前就被 Edit 菜单的「撤销」当作快捷键截走，交给搜索框自己的撤销栈，
    /// 面板的 onKeyPress 根本收不到；先输入搜索词、再删卡，⌘Z 撤掉的是那串字而不是删除（2026-10-23 实测）。
    /// 窗口的 performKeyEquivalent 排在主菜单之前，在这里先接住。输入法组字时不拦，⌘Z 归输入法。
    /// 认按住 ⌘ 时的字母，不认 `charactersIgnoringModifiers`：后者也不看 ⌘，俄语、韩语、阿拉伯语等布局下
    /// 得到的是那个键自己的字母，永远不是 z。大写锁定也要去掉：「俄语 – PC」等几种布局在 ⌘ 加大写锁定时又变回本地字母。
    /// 改键、远程控制工具合成的按键会写明字母是 z、键位却填了别的，上面那种按键位查出来的不对，所以事件自己写的字母也认
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
           [event.characters(byApplyingModifiers: .command), event.characters].contains(where: { $0?.lowercased() == "z" }),
           !((firstResponder as? NSTextView)?.hasMarkedText() ?? false),
           undoDelete?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 管理 ⇧⌘V 唤出的悬浮面板：定位、显示 / 隐藏动画、预览子窗口、「已复制」轻提示。
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private let panel: SlidePanel
    private let pasteService: PasteService
    private let history: HistoryStore
    private let list: HistoryList
    /// 这一次打开面板期间删掉的卡，⌘Z 从最近的一张起逐张撤回。里面是完整的内容，面板一收起就清掉
    private var deletions: [DeletedClip] = []
    private let preview = PreviewWindowController()
    private let toast = CopyToast()
    /// 打开面板前的前台应用，复制后要把焦点还给它
    private(set) var previousApp: NSRunningApplication?
    private var isAnimatingOut = false
    /// 确认框开着：它会抢走 key，面板这时不能自动收起
    private var isConfirming = false

    var isVisible: Bool { panel.isVisible }

    init(container: ModelContainer, history: HistoryStore, pasteService: PasteService) {
        self.pasteService = pasteService
        self.history = history
        list = HistoryList(history: history, context: container.mainContext)
        // 一开始就给真实大小，第一次打开之前的排版才和打开时一样
        let screen = NSScreen.main ?? NSScreen.screens.first
        panel = SlidePanel(contentRect: screen.map(Self.frame(on:))
                               ?? NSRect(x: 0, y: 0, width: Self.maxWidth, height: CopyoTheme.Dense.panelHeight),
                           styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered,
                           defer: false)
        super.init()

        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.delegate = self

        let rootView = PanelHost(
            list: list,
            actions: PanelActions(
                copy: { [weak self] item, asPlainText in
                    self?.copyAndDismiss(item, asPlainText: asPlainText)
                },
                copyKeepingOpen: { [weak self] item in
                    self?.copyKeepingOpen(item)
                },
                didDelete: { [weak self] deleted in
                    self?.deletions.append(deleted)
                    self?.showToastAbovePanel(.deleted)
                },
                didFail: { [weak self] error in
                    self?.showFailure(error)
                },
                confirmDeletePinboard: { [weak self] name, count in
                    self?.confirmDeletePinboard(name: name, count: count) ?? false
                },
                close: { [weak self] in
                    self?.hide(reactivatePrevious: true)
                },
                preview: { [weak self] item in
                    self?.setPreview(item)
                },
                openSettings: { [weak self] tab in
                    self?.hide(reactivatePrevious: false)
                    AppDelegate.shared?.openSettings(tab: tab)
                },
                toScreen: { [weak self] point in
                    // SwiftUI 的 .global 坐标以窗口内容左上角为原点，屏幕坐标以左下角为原点
                    guard let frame = self?.panel.frame else { return .zero }
                    return NSPoint(x: frame.minX + point.x, y: frame.maxY - point.y)
                }
            )
        )
        .modelContainer(container)

        let hostingView = NSHostingView(rootView: AnyView(rootView))
        // 面板多大由 `frame(on:)` 定，不让 SwiftUI 按内容改窗口。默认会改：还没打开过的面板被缩到内容的最小宽度，
        // 德语和繁体中文「历史为空」那一屏在那个宽度附近来回变，排版停不下来，系统抛异常，一启动就闪退
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        panel.undoDelete = { [weak self] in self?.undoLastDelete() ?? false }
    }

    // MARK: - 几何

    /// 面板在屏幕上的位置（design-spec 第八节第 1 条）：以鼠标所在屏幕的 visibleFrame 为基准
    /// （扣掉菜单栏与 Dock，此前用 screen.frame 会压在 Dock 下面）；宽 min(1280, 可用宽 − 32)，
    /// 水平居中，底边离 Dock 顶 12。窄屏时卡片不缩，只是同时露出的卡变少、靠横向滚动。
    /// 尺寸是死点数，不随系统文字大小变（第 34 条），1× 与 2× 屏用同一套 pt。
    static func frame(on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let width = min(maxWidth, visible.width - 2 * CopyoTheme.Dense.panelSideMargin)
        return NSRect(x: (visible.midX - width / 2).rounded(),
                      y: visible.minY + CopyoTheme.Dense.panelBottomInset,
                      width: width,
                      height: CopyoTheme.Dense.panelHeight)
    }

    /// 截图辅助：-panelWidth <pt> 把面板宽度上限压窄，效果等同于窄屏（只能压窄，不会超过 1280）。
    /// 商店截图用 1104 = 内距 16 + 4 × 卡宽 260 + 4 × 间距 12：第五张卡的左缘正好落在面板边缘外。
    /// 卡片轨道一直延伸到面板边缘（内距只是轨道内容的起点），取对称的 1108 时第五张会露出 4pt 细边。
    /// 满宽时第五张露出六成，宣传图里像截歪了（2026-09-27 维护者对 1.2.0 截图的意见）。
    private static let maxWidth: CGFloat = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-panelWidth"), args.indices.contains(i + 1),
              let value = Double(args[i + 1]), value > 0 else { return CopyoTheme.Dense.panelWidth }
        return min(CopyoTheme.Dense.panelWidth, CGFloat(value))
    }()

    // MARK: - 显示 / 隐藏

    /// 有确认框开着时按快捷键：面板会盖住确认框，自己又收不到点击，像卡死了。改为把确认框叫到前面
    private func yieldToAlert() -> Bool {
        guard NSApp.modalWindow != nil else { return false }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func toggle() {
        guard !yieldToAlert() else { return }
        // 淡出途中再按一次快捷键，是想把它叫回来
        if panel.isVisible && !isAnimatingOut {
            hide(reactivatePrevious: true)
        } else {
            show()
        }
    }

    /// - Parameter fallback: 前台已经是 Copymunk 自己、面板又没记过之前的 App 时（历史重新打开后面板是新建的），
    ///   收起后把焦点还给它
    func show(returningTo fallback: NSRunningApplication? = nil) {
        guard !yieldToAlert() else { return }
        guard !panel.isVisible || isAnimatingOut else { return }
        // 前台应用可能已经是 Copyo 自己（如设置窗口在前台），此时保留上一次记录的目标应用
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        } else if let fallback {
            previousApp = fallback
        }
        pasteService.monitor.captureNow()

        guard let screen = screenWithMouse() ?? NSScreen.main else { return }
        isAnimatingOut = false
        let finalFrame = Self.frame(on: screen)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 从下方 16pt 处上浮并淡入；减弱动态时只淡入
        panel.setFrame(reduceMotion ? finalFrame : finalFrame.offsetBy(dx: 0, dy: -16), display: false)
        panel.alphaValue = 0
        // 撤销只管这一次呼出：上一次输入的搜索词不该被这次的 ⌘Z 翻出来，上一次的删除在收起时已经清掉
        // （实测清空搜索后再呼出，⌘Z 会把上一次打过的词填回搜索框）
        panel.undoManager?.removeAllActions()
        list.panelWillShow()
        // 历史重新打开后面板是新建的，马上就显示：内容还没挂上，下面这条通知就没人收，搜索框拿不到焦点，打字和 Esc 都没反应
        panel.contentView?.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: .copyoPanelDidShow, object: nil)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        NSAnimationContext.runAnimationGroup { context in
            // 减弱动态：直接出现（4.6.1 要求 duration 置 0，不是只去掉位移）
            context.duration = reduceMotion ? 0 : 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(finalFrame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    /// - Parameter reactivatePrevious: Esc / 快捷键主动关闭或复制后把焦点还给之前的应用；
    ///   点击其他应用导致的收起则不需要（焦点已经在那个应用上）
    func hide(reactivatePrevious: Bool = false) {
        guard panel.isVisible, !isAnimatingOut else { return }
        isAnimatingOut = true
        deletions.removeAll()
        preview.hide()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let downFrame = reduceMotion ? panel.frame : panel.frame.offsetBy(dx: 0, dy: -16)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduceMotion ? 0 : 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(downFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                // 收起动画途中又被唤出的话，show() 已经把 isAnimatingOut 复位，这里别把面板收掉
                guard self.isAnimatingOut else { return }
                self.panel.orderOut(nil)
                self.isAnimatingOut = false
                self.list.panelDidHide()
            }
        })
        if reactivatePrevious {
            previousApp?.activate(options: [])
        }
    }

    /// 不带动画地立刻收起。「删除所有数据」要在删之前确保面板不再显示已删对象，
    /// 而 hide() 是异步动画、而且 `guard panel.isVisible` 会让它在面板没开时直接返回。
    /// 注意这只是把窗口 orderOut：宿主视图和它的 @State 与进程同寿命，不会重建，
    /// 所以调用方还要发一次 .copyoDidEraseAll 让面板自己把瞬时状态清掉。
    func hideImmediately() {
        isAnimatingOut = false
        deletions.removeAll()
        preview.hide()
        panel.orderOut(nil)
        list.panelDidHide()
    }

    // MARK: - 复制与预览

    /// 选中条目：写回剪贴板，收起面板并把焦点还给之前的应用，用户接着按 ⌘V 即可。
    /// 「已复制」提示出现在面板原来底边的位置（第八节第 6 条）。
    private func copyAndDismiss(_ item: ClipItem, asPlainText: Bool) {
        guard copy(item, asPlainText: asPlainText) else { return }
        let bottomCenter = NSPoint(x: panel.frame.midX,
                                   y: (panel.screen?.visibleFrame.minY ?? panel.frame.minY) + CopyoTheme.Dense.panelBottomInset)
        hide(reactivatePrevious: true)
        toast.show(bottomCenter: bottomCenter)
    }

    /// 单击卡片：只写回剪贴板，面板留着（design-spec 4.1.6）
    private func copyKeepingOpen(_ item: ClipItem) {
        guard copy(item, asPlainText: false) else { return }
        showToastAbovePanel(.copiedInPlace)
    }

    /// 没复制成就说明原因，面板留着
    private func copy(_ item: ClipItem, asPlainText: Bool) -> Bool {
        do {
            try pasteService.copyToPasteboard(item, asPlainText: asPlainText)
            return true
        } catch PasteService.CopyFailure.notDownloaded {
            showToastAbovePanel(.failed(String(localized: "This image hasn’t finished downloading from iCloud.")))
        } catch {
            showToastAbovePanel(.failed(String(localized: "Copymunk couldn’t read that image.")))
        }
        return false
    }

    /// 面板还开着时的提示：放到面板顶边上方 12pt（底边处会被面板自己挡住）；预览窗开着就再往上让到它的顶边之上。
    /// 预览窗能一直长到屏幕顶下方 12pt，那时提示只能压回屏幕里，叠在预览窗顶部
    private func showToastAbovePanel(_ message: CopyToast.Message) {
        let top = preview.shownFrame?.maxY ?? panel.frame.maxY
        let screenTop = panel.screen?.visibleFrame.maxY ?? .greatestFiniteMagnitude
        let y = min(top + 12, screenTop - CopyToast.height - 8)
        toast.show(message, bottomCenter: NSPoint(x: panel.frame.midX, y: y))
    }

    /// ⌘Z：撤回这一次打开面板期间最近的一次删除。删除优先于搜索框的输入撤销——
    /// 先删后打字再按 ⌘Z，回来的是卡片；没有可撤回的删除时返回 false，⌘Z 照常交给搜索框
    private func undoLastDelete() -> Bool {
        guard panel.isVisible, !isAnimatingOut, let deleted = deletions.popLast() else { return false }
        let restored: ClipItem
        do {
            restored = try history.restore(deleted)
        } catch {
            // 还能再撤：腾出空间之后再按一次 ⌘Z
            deletions.append(deleted)
            showFailure(error)
            return true
        }
        NotificationCenter.default.post(name: .copyoDidRestoreClip, object: restored)
        // 换过筛选或搜索词时它不在当前列表里，不说一声就像没成功，用户会再按一次、把更早删的也撤回来
        showToastAbovePanel(.restored)
        return true
    }

    private func showFailure(_ error: Error) {
        showToastAbovePanel(.failed((error as? HistoryStore.SaveFailure)?.message ?? String(localized: "Couldn’t save")))
    }

    /// 板里有内容时，删之前说清楚有几条、之后会怎样
    private func confirmDeletePinboard(name: String, count: Int) -> Bool {
        var parts = [String(localized: "\(count) clips in it will go back to your history.")]
        let limit = HistoryLimit.current
        if limit > 0 {
            parts.append(String(localized: "None of it is removed until you have copied \(limit) newer clips."))
            if AppDelegate.shared?.cloudKitActive == true {
                // 「放出来的时间」只记在本机（PinReleases），别的设备按自己的上限清
                parts.append(String(localized: "Your other devices use their own limits and may remove clips sooner."))
            }
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete Pinboard “\(name)”?")
        alert.informativeText = parts.joinedSentences()
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.requireClick()
        // 面板在状态栏那一层，会挡住确认框；抬高确认框没用，runModal 会把它的层级改回 .modalPanel。
        // 所以这期间反过来把面板降到它下面。预览窗和轻提示也在状态栏那一层，直接收起
        preview.hide()
        toast.hide()
        let level = panel.level
        panel.level = .floating
        isConfirming = true
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        isConfirming = false
        panel.level = level
        if panel.isVisible { panel.makeKeyAndOrderFront(nil) }
        return confirmed
    }

    private func setPreview(_ item: ClipItem?) {
        guard let item, panel.isVisible, !isAnimatingOut else {
            preview.hide()
            return
        }
        preview.show(item, above: panel)
    }

    /// 面板显示在鼠标所在的屏幕（多显示器场景）
    private func screenWithMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        // 点击面板以外区域时自动收起。预览窗与轻提示都不能成为 key、菜单在本进程里跟踪、
        // 新建 Pinboard 是面板内联输入（第 20 条）；唯一的例外是删 Pinboard 的确认框
        guard !isConfirming else { return }
        hide()
    }
}

/// 面板视图向外发出的动作。视图不直接持有控制器，免得预览、轻提示这些窗口逻辑渗进 SwiftUI。
struct PanelActions {
    /// 复制并收起面板、焦点还给之前的应用（↩、双击、右键「复制」）
    var copy: (ClipItem, _ asPlainText: Bool) -> Void
    /// 复制但面板不收起（单击卡片）
    var copyKeepingOpen: (ClipItem) -> Void
    /// 删掉了一张卡（⌘⌫、右键、动作簇）：记下来供 ⌘Z 撤回，并提示可以撤销
    var didDelete: (DeletedClip) -> Void
    /// 用户做的动作没能存进库，界面已经恢复原样，要说一声
    var didFail: (Error) -> Void
    /// 删有内容的 Pinboard 之前确认，返回 true 才删
    var confirmDeletePinboard: (_ name: String, _ count: Int) -> Bool
    var close: () -> Void
    /// nil 表示关闭预览
    var preview: (ClipItem?) -> Void
    var openSettings: (SettingsTab?) -> Void
    /// SwiftUI .global 坐标 → 屏幕坐标，给弹出菜单定位用
    var toScreen: (CGPoint) -> NSPoint
}

extension Notification.Name {
    /// 面板每次呼出时发出，供 PanelRootView 重置搜索/选中状态
    static let copyoPanelDidShow = Notification.Name("CopyoPanelDidShow")
    static let copyoDidEraseAll = Notification.Name("CopyoDidEraseAll")
    /// ⌘Z 撤回了一次删除；object 是恢复出来的 ClipItem，面板把当前卡拨到它上面
    static let copyoDidRestoreClip = Notification.Name("CopyoDidRestoreClip")
}

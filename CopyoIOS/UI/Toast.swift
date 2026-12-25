import Accessibility
import Observation
import SwiftUI
import UIKit

struct ToastMessage: Identifiable, Equatable {
    /// 提示的语义。原来所有图标都固定染成成功绿，连「无法保存」的警告三角也是绿的（Codex 复盘 F）
    enum Kind: Equatable {
        case success, info, warning

        var color: Color {
            switch self {
            case .success: CopyoTheme.success
            case .info: CopyoTheme.labelSecondary
            case .warning: CopyoTheme.warning
            }
        }
    }

    /// 提示上带的按钮。目前只有删除之后的「撤销」
    struct Action: Equatable {
        let title: String
        let perform: @MainActor () -> Void

        /// 闭包比不了。同一条提示上的按钮要不要重画只看标题
        static func == (lhs: Action, rhs: Action) -> Bool { lhs.title == rhs.title }
    }

    var id = UUID()
    var text: String
    var symbol: String = "checkmark.circle.fill"
    var kind: Kind = .success
    var action: Action?
    /// 正在办，图标换成转圈，由办事的那一方负责收起
    var isBusy = false
}

/// 轻提示的调度中心：同一时间只有一条，1.2s 后自动收起；带按钮的、说明原因的（`long`）留 5s。
/// 连续操作（连点几张卡片）时后一条直接顶掉前一条，不排队——排队会让提示比动作慢好几拍。
@MainActor
@Observable
final class ToastCenter {
    private(set) var current: ToastMessage?

    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private let duration: Duration
    @ObservationIgnored private let actionDuration: Duration
    /// 这一条收起、被顶掉或按过按钮之后调一次
    @ObservationIgnored private var onEnd: (() -> Void)?
    @ObservationIgnored private var isHeld = false
    @ObservationIgnored private var isLong = false

    init(duration: Duration = .milliseconds(1200), actionDuration: Duration = .seconds(5)) {
        self.duration = duration
        self.actionDuration = actionDuration
    }

    /// - Parameter sticky: 不自动收起。只给截图路由用（设计 01d 要拍的就是「已保存」这一帧，
    ///   1.2s 后才截图的话提示早没了），真实链路一律走默认值。
    /// - Parameter long: 说明为什么没成、或接下来要做什么的一律用它，停得和带按钮的一样久；只是确认做完了的不用。
    ///   页面自己收起时（正看着的条目被别处删掉），提示在底下已经走了一秒，短的那种等页面收完就没了
    /// - Parameter onEnd: 这一条不管以什么方式消失都会调一次，用来放掉为按钮留着的数据
    /// - Returns: 这一条的标识，之后可以用 `dismiss(_:)` 只收它
    @discardableResult
    func show(_ text: String, symbol: String = "checkmark.circle.fill",
              kind: ToastMessage.Kind = .success, sticky: Bool = false, long: Bool = false,
              action: ToastMessage.Action? = nil, onEnd: (() -> Void)? = nil) -> UUID {
        // 带按钮的接着带按钮的（连着删）：沿用同一条，只换文案。换一条的话按钮会跟着动画跳一下，
        // 旁白的焦点也会从按钮上掉下来
        let kept = action != nil && current?.action != nil ? current?.id : nil
        let id = kept ?? UUID()
        let wasHeld = isHeld
        end()
        current = ToastMessage(id: id, text: text, symbol: symbol, kind: kind, action: action)
        self.onEnd = onEnd
        isHeld = kept != nil && wasHeld
        isLong = long
        announce(text)
        if !sticky, !isHeld { scheduleDismiss() }
        return id
    }

    /// 只收这一条。它已经没了、或换成了别的，就什么都不做
    func dismiss(_ id: UUID?) {
        if let id, current?.id == id { dismiss() }
    }

    func dismiss() {
        end()
        current = nil
    }

    /// 要等一会儿的事正在办。办完用 `show` 换成结果，不办了用 `dismissProgress`
    func showProgress(_ text: String) {
        show(text, kind: .info, sticky: true)
        current?.isBusy = true
    }

    func dismissProgress() {
        if current?.isBusy == true { dismiss() }
    }

    /// 旁白的焦点停在按钮上时别收：正要双击，东西没了。焦点移开后重新计时
    func hold(_ held: Bool) {
        guard current?.action != nil, held != isHeld else { return }
        isHeld = held
        if held { dismissTask?.cancel() } else { scheduleDismiss() }
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        let duration = current?.action == nil && !isLong ? duration : actionDuration * (UIAccessibility.isVoiceOverRunning ? 3 : 1)
        dismissTask = Task {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self.dismiss()
        }
    }

    /// 上一条的收尾
    private func end() {
        dismissTask?.cancel()
        dismissTask = nil
        isHeld = false
        let ended = onEnd
        onEnd = nil
        ended?()
    }

    /// 轻提示是这个 App 唯一的成功反馈（「已复制」「已保存」）。它只是画在屏幕上，
    /// 旁白用户复制完什么都听不到——手势成功与失败长得一模一样。
    ///
    /// 优先级取 `default`：**不**用 `low`，低优先级要等当前朗读让路，而提示只停 1.2s，
    /// 等它读到时用户早翻过去了；也**不**用 `high`，高优先级不可打断，连点几张卡片时
    /// 后一条要排在前一条读完之后，正好和 `show` 的「后一条顶掉前一条、不排队」相反。
    ///
    /// 这里**没有** `AppModel.feedback` 那道 `-demoData` 门禁：那道门是因为模拟器没有触感引擎、
    /// 截图时也不该震；而旁白没开时 `post()` 本身就是空操作，截图与演示跑的正是没开旁白的机器。
    /// `ToastCenter` 手上也没有 `LaunchOptions`，为这一句去接一份依赖不划算。
    /// 不画提示、只让旁白说一句。自动读取存下内容时屏幕上的反馈是新卡片的高亮（不再弹「已保存」，
    /// 见 `AppModel.handle`），而高亮旁白听不到——视觉上安静了，旁白用户不能跟着什么都听不到
    func announce(_ text: String) {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .default
        AccessibilityNotification.Announcement(announcement).post()
    }
}

/// 设计 3.4 的玻璃胶囊（高 40、圆角 20、图标 22 + 15 Semibold 文字），**但放在底部**、标签栏上方。
///
/// 设计稿放在顶部安全区下 6pt——正好是 iOS 系统「粘贴自 X」横幅出现的位置。App 读剪贴板时
/// 系统通常会在那里显示那条横幅（设成「允许」也会，App 关不掉），真机上两者叠在一起，
/// 再加上右上角胶囊为提示让位，顶部一次粘贴要变四五回。挪到底部之后，顶部只归系统横幅与
/// 同步胶囊，两边各说各的（维护者 2026-09-27 真机反馈 + Codex 复盘）。
///
/// 提示只是通知，不能挡住底下的卡片：除了按钮，点在上面都要落到底下。
struct ToastOverlay: View {
    let center: ToastCenter
    /// 正在输入框里打字。这时 ⌘Z 归输入框，不能拿来撤销删除
    var isTyping = false

    private var toast: ToastMessage? { center.current }

    /// 「减弱动态效果」下只淡入淡出，不从底部滑上来
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 设计稿的 40 现在只是下限：默认档下图标 + 上下 6 的内距还撑不到 40，胶囊仍然是 40，
    /// 逐像素不变；字号调大后它自己长高。写死 `height` 的结果是把「已保存」上下切掉。
    @ScaledMetric(relativeTo: .subheadline) private var pillMinHeight: CGFloat = CopyoTheme.Metrics.toastHeight

    @AccessibilityFocusState private var actionFocused: Bool

    private static let bottomClearance: CGFloat = 64 + 26 + 12

    /// 深色下玻璃透出底下的卡片，蓝字按钮看不清，而它只停 5 秒。压到这么深，底下哪怕是一张纯白的图，
    /// 蓝字的对比度也有 4.5。0.88 已经是下限，0.87 就只有 4.41。浅色下不加
    private static let actionBacking = CopyoTheme.dynamic(light: .clear, dark: CopyoTheme.rgb(0x000000, 0.88))

    var body: some View {
        ZStack {
            if let toast {
                Group {
                    if let action = toast.action {
                        actionPill(toast, action)
                    } else {
                        message(toast)
                            .padding(.leading, 12)
                            .padding(.trailing, 16)
                            .padding(.vertical, 6)
                            .frame(minHeight: pillMinHeight)
                            .copyoGlass(in: Capsule())
                            .allowsHitTesting(false)
                    }
                }
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .id(toast.id)
            }
        }
        // 从屏幕物理底边往上量：标签栏高 64、底距 26（设计 2.3），再留 12 的空隙。
        // 详情页底部的操作条、iPad 底部的快捷键提示都在这个高度以下。只忽略**容器**安全区，
        // 键盘弹出时（搜索中）仍会被顶到键盘上方，不会藏在键盘后面
        .padding(.bottom, Self.bottomClearance)
        .ignoresSafeArea(.container, edges: .bottom)
        // 胶囊宽度由文案决定。「重新打开 Copyo 后生效」这种长句在放大档位下会顶出屏幕两侧，
        // 留出页边距让它折行——默认档下最长的提示也用不到这点余量，视觉不变。
        .padding(.horizontal, CopyoTheme.Metrics.pageInset)
        .animation(CopyoTheme.springAnimation, value: toast)
    }

    private func message(_ toast: ToastMessage) -> some View {
        HStack(spacing: 6) {
            Group {
                if toast.isBusy {
                    ProgressView()
                } else {
                    Image(systemName: toast.symbol)
                        .font(.title2)
                        .foregroundStyle(toast.kind.color)
                }
            }
            // 图标与文案说的是同一件事，旁白读文案就够了
            .accessibilityHidden(true)
            Text(toast.text)
                .font(.system(.subheadline, weight: .semibold))
                .foregroundStyle(CopyoTheme.label)
                .multilineTextAlignment(.center)
        }
    }

    /// 一行放得下就并排，放不下（辅助功能字号、长译文）按钮换到下一行。
    /// 玻璃单独垫在底下、不接触摸，整块里只有按钮能点
    private func actionPill(_ toast: ToastMessage, _ action: ToastMessage.Action) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                message(toast).allowsHitTesting(false)
                actionButton(action)
            }
            .padding(.leading, 12)
            VStack(spacing: 0) {
                message(toast)
                    .padding(.top, 10)
                    .padding(.horizontal, 16)
                    .allowsHitTesting(false)
                actionButton(action)
            }
        }
        .background {
            // 一行高时圆角顶满，就是胶囊；两行高时是圆角矩形
            let shape = RoundedRectangle(cornerRadius: 28, style: .circular)
            Color.clear
                .copyoGlass(in: shape)
                .overlay { shape.inset(by: 1).fill(Self.actionBacking) }
                .allowsHitTesting(false)
        }
    }

    private func actionButton(_ action: ToastMessage.Action) -> some View {
        Button(action: action.perform) {
            Text(action.title)
                .font(.system(.subheadline, weight: .semibold))
                .foregroundStyle(CopyoTheme.accent)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(isTyping ? nil : KeyboardShortcut("z", modifiers: .command))
        .accessibilityFocused($actionFocused)
        .onChange(of: actionFocused) { _, focused in center.hold(focused) }
    }
}

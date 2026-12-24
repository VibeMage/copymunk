import AppKit
import SwiftUI

/// 「已复制」轻提示（design-spec 第八节第 6 条）。
///
/// 复制之后面板会在 0.18s 内收起，画在面板上的提示会跟着一起消失，所以它是一个独立的小窗：
/// 不抢焦点（焦点此刻正要交还给原来的 App，用户马上要按 ⌘V）、不接收鼠标，
/// 出现在同一块屏幕的底部居中、底边落在面板原来的底边处——用户的视线本来就在那里。
/// 约 1.2s 后淡出。`⇧↩` 纯文本复制、「始终以纯文本复制」之后出的也是这一条（第八节第 6 条「只保留『已复制』」，§01g、3.5），
/// 读屏播报也是同一句。
///
/// 面板不收起的几种操作另有各自的一句（4.1.6）：单击卡片复制后只说「已复制」——焦点还在面板上，
/// 这时教用户按 ⌘V 会粘进搜索框；删除卡片后说「已删除 · ⌘Z 撤销」，否则没人知道删除能撤回；撤回之后说「已恢复」。固定仍不出提示，
/// 卡片上的图钉就是反馈。
/// 播报按 4.7.2 的逗号句「已复制，按 ⌘V 粘贴」单独取串，不直接念可见文案：可见文案里的「·」只是排版分隔符，
/// 标点朗读级别调高时 VoiceOver 可能按符号名把它念出来（未实测）。
@MainActor
final class CopyToast {
    private let window: NSPanel
    private let hosting: NSHostingView<ToastView>
    private var hideWork: DispatchWorkItem?
    /// 每次 show 加一。淡出动画一旦开始就取消不了，它的 completion 只在代次没变时才收窗口——
    /// 否则淡出途中再复制一次，刚出来的新提示会被上一次的收尾顺手收掉
    private var generation = 0
    /// 提示条高度（ToastView 的 frame）
    static let height: CGFloat = 36

    init() {
        window = NSPanel(contentRect: .zero,
                         styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered,
                         defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hosting = NSHostingView(rootView: ToastView(message: .copied))
        window.contentView = hosting
    }

    enum Message: Equatable {
        /// 复制并收起面板（↩、双击、⌘1–9、右键「复制」）
        case copied
        /// 单击卡片复制，面板还开着
        case copiedInPlace
        /// 删除卡片，⌘Z 可撤销
        case deleted
        /// ⌘Z 撤回了一次删除
        case restored
        /// 没做成，写明原因。字数多，停留得久一些
        case failed(String)

        var text: String {
            switch self {
            case .copied: String(localized: "Copied · press ⌘V to paste")
            case .copiedInPlace: String(localized: "Copied")
            case .deleted: String(localized: "Deleted · ⌘Z to undo")
            case .restored: String(localized: "Restored")
            case .failed(let reason): reason
            }
        }

        var duration: TimeInterval {
            if case .failed = self { return 3 }
            return 1.2
        }

        var announcement: String {
            switch self {
            case .copied: String(localized: "Copied, press ⌘V to paste")
            case .copiedInPlace: String(localized: "Copied")
            case .deleted: String(localized: "Deleted, press ⌘Z to undo")
            case .restored: String(localized: "Restored")
            case .failed(let reason): reason
            }
        }
    }

    /// - Parameters:
    ///   - bottomCenter: 提示底边中点的屏幕坐标
    func show(_ message: Message = .copied, bottomCenter: NSPoint) {
        hideWork?.cancel()
        generation += 1
        let current = generation
        hosting.rootView = ToastView(message: message)
        let size = hosting.fittingSize
        let finalFrame = NSRect(x: bottomCenter.x - size.width / 2, y: bottomCenter.y,
                                width: size.width, height: size.height)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 进场从下方 8pt 上移到位并淡入（4.6）；减弱动态时直接出现
        window.setFrame(reduceMotion ? finalFrame : finalFrame.offsetBy(dx: 0, dy: -8), display: true)
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0 : 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(finalFrame, display: true)
            window.animator().alphaValue = 1
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == current else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = reduceMotion ? 0 : 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                self.window.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    guard self.generation == current else { return }
                    self.window.orderOut(nil)
                }
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + message.duration, execute: work)
        // 小窗不进可访问性焦点，读屏用户靠这句播报知道复制成功了（4.7.2「轻提示」行，见类注释）
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: message.announcement,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// 立刻收起：接下来要弹确认框，这个小窗的层级更高，会盖在上面
    func hide() {
        hideWork?.cancel()
        generation += 1
        window.orderOut(nil)
    }
}

private struct ToastView: View {
    let message: CopyToast.Message

    private var icon: (name: String, color: Color) {
        switch message {
        case .deleted: ("trash", CopyoTheme.labelSecondary)
        case .failed: ("exclamationmark.triangle.fill", CopyoTheme.warning)
        case .copied, .copiedInPlace, .restored: ("checkmark", CopyoTheme.success)
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            // 画板 CHECK_I 14pt、线宽 2 → .semibold（第八节第 25 条；gen_v2.py:294）；删除沿用同一规格换垃圾桶
            Image(systemName: icon.name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(icon.color)
            Text(message.text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(CopyoTheme.label)
        }
        .padding(.horizontal, 16)
        .frame(height: CopyToast.height)
        .background(GlassBackground(cornerRadius: 18))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

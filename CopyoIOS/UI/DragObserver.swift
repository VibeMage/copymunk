import SwiftUI
import UIKit

/// 有东西从自己这个窗口里被真的拖起来、以及那次拖动结束时，各通知一次。
///
/// SwiftUI 的 `.draggable` 不说拖动什么时候开始和结束（`onDragSessionUpdated` 要 iOS 27）。
/// 系统却会把每次拖动的开始和结束告诉窗口上收拖放的那一方，所以挂一个只看不收的
struct DragObserver: UIViewRepresentable {
    /// 拖起来时给出手指在窗口里的位置，结束时给 nil
    let onChange: (CGPoint?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.onChange = onChange }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.watch(nil) }

    /// 拖动只会告诉手指底下的视图和它的上级，所以要挂在窗口上，不能挂在自己身上
    private final class Anchor: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.watch(window)
        }
    }

    final class Coordinator: NSObject, UIDropInteractionDelegate {
        var onChange: (CGPoint?) -> Void = { _ in }
        /// 一次拖动只报一次开始：手指离开窗口又回来会再进来一次，那时的位置不是起点
        private var hasStarted = false
        private lazy var interaction = UIDropInteraction(delegate: self)

        func watch(_ window: UIWindow?) {
            guard interaction.view !== window else { return }
            interaction.view?.removeInteraction(interaction)
            window?.addInteraction(interaction)
            // 正拖着就被摘下来（另一只手打开了详情、窗口缩窄换了排法）：之后的「结束」不一定还收得到，
            // 自己补一次。排到下一轮，免得在视图更新中改状态
            guard hasStarted else { return }
            hasStarted = false
            let onChange = onChange
            DispatchQueue.main.async { onChange(nil) }
        }

        /// 只管从本应用拖起来的
        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
            session.localDragSession != nil
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: any UIDropSession) {
            guard !hasStarted, let window = interaction.view else { return }
            hasStarted = true
            onChange(session.location(in: window))
        }

        /// 什么都不收，拖到哪里都和没有它一样
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
            UIDropProposal(operation: .cancel)
        }

        /// 放下、取消、拖到别的 App 里松手，都会来
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: any UIDropSession) {
            hasStarted = false
            onChange(nil)
        }
    }
}

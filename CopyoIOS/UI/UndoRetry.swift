import CopyoCore
import UIKit

/// 撤销删除没存成（多半是空间满了）时，留着那几条，弹框问要不要重试。
///
/// 数据只在重试成功或用户点了「取消」时放掉，和轻提示无关：用户要切到系统设置去腾空间，提示早就收了。
/// 只留在内存里，App 被系统结束就没有了。
///
/// 弹框直接用 UIKit 弹在最上面那一层。绑在某个界面上的话，那时要是正开着别的框就弹不出来，也没人知道；
/// 而且换页、重开库都会把它带走。所以这里一直看着，不在了就再弹
@MainActor
final class UndoRetry {
    private var clips: [RemovedClip] = []
    private var reason = ""
    /// 重试一次，返回没存成的原因，nil 就是成了
    private let restore: ([RemovedClip]) -> String?
    private weak var alert: UIAlertController?
    private var watcher: Task<Void, Never>?

    init(restore: @escaping ([RemovedClip]) -> String?) { self.restore = restore }

    func keep(_ more: [RemovedClip], reason: String) {
        clips += more
        self.reason = reason
        watch()
    }

    /// 重开库时整个 `AppModel` 会换掉，还没撤销成的跟着过去
    func takeOver(from old: UndoRetry) {
        guard !old.clips.isEmpty else { return }
        clips = old.clips + clips
        reason = old.reason
        old.letGo()
        old.alert?.dismiss(animated: false)
    }

    /// 接过来的先不弹：库打不开的那一页上也存不进去。开好了再叫它
    func resume() {
        if !clips.isEmpty { watch() }
    }

    private func letGo() {
        clips = []
        watcher?.cancel()
        watcher = nil
    }

    private func watch() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.showIfNeeded() != nil else { return }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func showIfNeeded() {
        guard !clips.isEmpty, alert == nil, let top = Self.topController else { return }
        // 腾完空间过几分钟才回来的人，未必记得这是在说刚删的那条，点「取消」又会当场放掉
        let alert = UIAlertController(title: reason,
                                      message: String(localized: "If you cancel, what you just deleted can't be recovered."),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in self?.letGo() })
        let retry = UIAlertAction(title: String(localized: "Try Again"), style: .default) { [weak self] _ in self?.tryAgain() }
        alert.addAction(retry)
        alert.preferredAction = retry
        self.alert = alert
        top.present(alert, animated: true)
    }

    /// 没成就留着，下一轮会带着新的原因再弹一次
    private func tryAgain() {
        if let reason = restore(clips) { self.reason = reason } else { letGo() }
    }

    /// 能往上弹框的那一层。正在出现、正在收起时都等下一轮；别的确认框开着时也等它收了再弹
    private static var topController: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        return top.isBeingPresented || top.isBeingDismissed || top is UIAlertController ? nil : top
    }
}

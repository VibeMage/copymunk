import AppKit

/// 系统让不让 Copymunk 自己读剪贴板（macOS 15.4 起，系统设置 › 隐私与安全 › 从其他App粘贴）。
/// 被挡住时新复制的一条都记不下，菜单栏、面板、设置三处要说同样的话，所以判断、文案和入口都只写在这里。
/// 状态由 `ClipboardMonitor` 每次轮询时更新，界面开着也会跟着变
@MainActor @Observable
final class ClipboardAccess {
    /// 「自动记录剪贴板」开着、系统却不让读。用户自己关掉记录、历史打不开、演示模式都不算
    private(set) var stopsRecording = false
    /// 菜单栏图标不是 SwiftUI 画的，变了要另外告诉它
    @ObservationIgnored var onChange: (() -> Void)?

    func update() {
        let stops = Self.isBlocked && UserDefaults.standard.bool(forKey: Preferences.captureEnabledKey)
        guard stops != stopsRecording else { return }
        stopsRecording = stops
        onChange?()
    }

    /// 只有 `.ask`（每读一次弹一次框）和 `.alwaysDeny` 算。看这个值本身不会弹框。
    /// `.default` 不算：没有强制的系统上它返回什么没有查到，当成被挡住会让人平白停止记录
    static var isBlocked: Bool {
        guard #available(macOS 15.4, *) else { return false }
        switch NSPasteboard.general.accessBehavior {
        case .ask, .alwaysDeny: return true
        case .default, .alwaysAllow: return false
        @unknown default: return false
        }
    }

    /// 从没弹过系统的询问框：下一次读可能会弹，弹过就变成 `.ask`
    static var mayAskOnce: Bool {
        guard #available(macOS 15.4, *) else { return false }
        return NSPasteboard.general.accessBehavior == .default
    }

    // MARK: - 文案与入口

    static var explanation: String {
        String(localized: "macOS isn’t letting Copymunk read the clipboard, so new copies aren’t recorded.")
    }

    /// 去哪里改。那一页和选项的名字照系统自己的译名。最后一句是因为系统可能要等 App 退出才让改动生效
    static var instructions: [String] {
        [
            String(localized: "In Privacy & Security, open Paste from Other Apps and choose Allow for Copymunk."),
            String(localized: "Already allowed? Quit Copymunk and open it again."),
        ]
    }

    static func openSystemSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Pasteboard")!)
    }
}

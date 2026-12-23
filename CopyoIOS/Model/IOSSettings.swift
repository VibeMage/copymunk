import Foundation
import CopyoCore
import SwiftUI

/// iOS 端的用户设置。全部落在 App Group 的 UserDefaults suite 里：
/// 分享扩展和 Intent 也要读历史上限、也要写「待处理的一键保存」，各进程的 standard 是隔离的。
enum IOSSettings {

    /// 三个进程共用的 suite。理论上 App Group 一定拿得到；拿不到时退回 standard，
    /// 主应用至少还能正常读写自己的设置，不至于因为一个 nil 就整个跑不起来。
    ///
    /// `-demoData` 时换成一个一次性的演示 suite 并先清空。LaunchOptions 声明「全部只影响演示状态、
    /// 不改任何持久化设置」，而截图路径确实会写键：`-simulateQuickSave` 写 pendingQuickSaveAt、
    /// 复制动作的 markSeen 写 lastPasteboardChangeCount。截图进程常被 `--terminate-running-process`
    /// 中途杀掉，这些键留在共享 suite 里会让下一次**正常**启动无条件读一次剪贴板。
    static let defaults: UserDefaults = {
        if LaunchOptions.current.useDemoData, let demo = UserDefaults(suiteName: demoSuiteName) {
            demo.removePersistentDomain(forName: demoSuiteName)
            return demo
        }
        return UserDefaults(suiteName: CopyoStore.appGroupIdentifier) ?? .standard
    }()

    private static let demoSuiteName = "\(CopyoStore.appGroupIdentifier).demo"

    enum Key {
        static let cloudSyncEnabled = "cloudSyncEnabled"
        static let autoReadOnForeground = "autoReadOnForeground"
        /// 与 Mac 端同名，取值口径也一致（0 = 不限）。只在用户主动选过时才有值
        static let historyLimit = "historyLimit"
        static let onboardingCompleted = "onboardingCompleted"
        /// 右滑固定的默认目标 Pinboard，存 name（PersistentIdentifier 不能进 UserDefaults）
        static let defaultPinboardName = "defaultPinboardName"
        static let lastPasteboardChangeCount = "lastPasteboardChangeCount"
        /// **连续**几次读剪贴板都弹了「允许粘贴」并被允许（一次快速读取就清零），见 `PasteboardCapture.timedRead`
        static let promptedPasteReads = "promptedPasteReads"
        /// 最近一次读剪贴板有没有弹框。改成「允许」之后读取变成瞬时，它就翻回 false
        static let lastPasteReadPrompted = "lastPasteReadPrompted"
        /// 「不想每次都点允许粘贴？」提示卡被用户关掉过，此后永不再出
        static let allowPasteTipDismissed = "allowPasteTipDismissed"
        /// SaveClipboardIntent 写下的时间戳（timeIntervalSince1970），主应用激活时消费
        static let pendingQuickSaveAt = "pendingQuickSaveAt"
        /// Core Spotlight 索引开关。与 `CopyoAppGroup.Key.spotlightIndexing` **逐字一致**，
        /// 两边写岔的表现是设置页开了、扩展进程读到的还是关（或反过来），不报错、不崩溃
        static let spotlightIndexing = "spotlightIndexing"
    }

    /// 历史上限的可选值，与 Mac 设置页一致（0 = 不限）
    static let historyLimitOptions: [Int] = [100, 300, 500, 1000, 0]

    /// 首次启动时把默认值注册进 suite，读取处就不必到处写 `?? true`
    static func registerDefaults() {
        defaults.register(defaults: [
            Key.cloudSyncEnabled: true,
            Key.autoReadOnForeground: true,
            // historyLimit 故意不注册：注册了默认值，`object(forKey:)` 就永远读得到 500，
            // 分不出用户到底选没选过，见 `HistoryRetention`
            Key.onboardingCompleted: false,
            // 默认关是这条功能的底线：历史里有验证码和密码，索引等于把它们摊到系统搜索
            // 与锁屏上。写在这里只是把「默认关」摆明，读取端一律另带 `?? false` 兜底。
            Key.spotlightIndexing: false,
        ])
    }

    static var cloudSyncEnabled: Bool {
        get { defaults.object(forKey: Key.cloudSyncEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.cloudSyncEnabled) }
    }

    static var autoReadOnForeground: Bool {
        get { defaults.object(forKey: Key.autoReadOnForeground) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.autoReadOnForeground) }
    }

    /// 读到的是**实际生效**的上限（没选过时由 `HistoryRetention` 决定），写入等于用户主动选了一个
    static var historyLimit: Int {
        get { CopyoAppGroup.historyLimit(in: defaults) }
        set { defaults.set(newValue, forKey: Key.historyLimit) }
    }

    static var spotlightIndexingEnabled: Bool {
        get { defaults.object(forKey: Key.spotlightIndexing) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.spotlightIndexing) }
    }

    static var onboardingCompleted: Bool {
        get { defaults.bool(forKey: Key.onboardingCompleted) }
        set { defaults.set(newValue, forKey: Key.onboardingCompleted) }
    }

    static var defaultPinboardName: String? {
        get {
            let name = defaults.string(forKey: Key.defaultPinboardName)
            return (name?.isEmpty ?? true) ? nil : name
        }
        set { defaults.set(newValue ?? "", forKey: Key.defaultPinboardName) }
    }

    /// 上次处理过的 UIPasteboard.changeCount。首次运行是 nil：
    /// 这时不能当成「有新内容」，否则安装后第一次打开就会把用户手上不相干的剪贴板存进来。
    static var lastPasteboardChangeCount: Int? {
        get { defaults.object(forKey: Key.lastPasteboardChangeCount) as? Int }
        set {
            if let newValue { defaults.set(newValue, forKey: Key.lastPasteboardChangeCount) }
            else { defaults.removeObject(forKey: Key.lastPasteboardChangeCount) }
        }
    }

    static var promptedPasteReads: Int {
        get { defaults.integer(forKey: Key.promptedPasteReads) }
        set { defaults.set(newValue, forKey: Key.promptedPasteReads) }
    }

    static var lastPasteReadPrompted: Bool {
        get { defaults.bool(forKey: Key.lastPasteReadPrompted) }
        set { defaults.set(newValue, forKey: Key.lastPasteReadPrompted) }
    }

    static var allowPasteTipDismissed: Bool {
        get { defaults.bool(forKey: Key.allowPasteTipDismissed) }
        set { defaults.set(newValue, forKey: Key.allowPasteTipDismissed) }
    }

    static var pendingQuickSaveAt: Date? {
        get {
            let value = defaults.double(forKey: Key.pendingQuickSaveAt)
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        set {
            if let newValue { defaults.set(newValue.timeIntervalSince1970, forKey: Key.pendingQuickSaveAt) }
            else { defaults.removeObject(forKey: Key.pendingQuickSaveAt) }
        }
    }
}

// 视图里要跟着设置变化刷新时，用 @AppStorage 并显式传 suite：
//   @AppStorage(IOSSettings.Key.cloudSyncEnabled, store: IOSSettings.defaults) private var enabled = true
// 不传 store 会落到 standard，扩展进程改的值读不到。

import UIKit

/// 向系统要一段后台时间。时间用完时必须当场还回去，否则系统会直接结束 App；
/// 还回去之后 App 只是被暂停，手上的事等回到前台接着做
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask { self.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

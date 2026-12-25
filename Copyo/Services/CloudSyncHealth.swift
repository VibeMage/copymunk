import CoreData
import CopyoCore
import Observation

/// 这次启动以来 iCloud 同步出没出错，设置 · 同步页照它说话。
///
/// 上传失败是静默的：iCloud 空间满了，系统只在后台报一次错然后隔一阵再试，本机的历史看着一切正常，
/// 用户以为别的设备上也有。判断在 CopyoCore 的 `CloudSyncFaults` 里，与 iPhone 版同一份。
@MainActor
@Observable
final class CloudSyncHealth {
    private(set) var faults = CloudSyncFaults()

    @ObservationIgnored private var observer: NSObjectProtocol?

    /// 要在建容器之前调用，不然会漏掉最早的一次。没挂 iCloud 镜像时系统不发这个通知
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                        as? NSPersistentCloudKitContainer.Event, event.endDate != nil else { return }
                self?.faults.finished(store: event.storeIdentifier, type: event.type.rawValue,
                                      succeeded: event.succeeded, error: event.error)
            }
        }
    }
}

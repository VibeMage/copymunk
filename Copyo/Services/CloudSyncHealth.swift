import CloudKit
import CoreData
import CopyoCore
import Observation

/// 这次启动以来 iCloud 同步出没出错，面板的同步格和设置 · 同步页照它说话。
///
/// 上传失败是静默的：iCloud 空间满了，系统只在后台报一次错然后隔一阵再试，本机的历史看着一切正常，
/// 用户以为别的设备上也有。判断在 CopyoCore 的 `CloudSyncFaults` 里，与 iPhone 版同一份。
@MainActor
@Observable
final class CloudSyncHealth {
    /// 现在传不上去的原因
    enum Problem: Equatable {
        case notSignedIn, restricted, accountUnavailable
        case fault(CloudSyncFaults.Kind)
    }

    private(set) var faults = CloudSyncFaults()
    /// 最近一次查到的账号状态，还没查过是 nil
    private(set) var accountStatus: CKAccountStatus?
    /// 单独存一份：每传完一次 `faults` 都会变，面板只该在原因变了时重画
    private(set) var problem: Problem?

    /// 这次启动从 iCloud 下载成功过，中间没有退出账号
    @ObservationIgnored private(set) var hasDownloaded = false
    /// 退出过几次账号。退出之前的传输，等查完账号可能已经换了一个
    @ObservationIgnored private var signOuts = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// 查询可能同时发出几次，只认最后发出的那一次
    @ObservationIgnored private var accountQuery = 0

    /// 要在建容器之前调用，不然会漏掉最早的一次。没挂 iCloud 镜像时系统不发这个通知
    func start() {
        guard observers.isEmpty else { return }
        observers = [
            NotificationCenter.default.addObserver(
                forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                            as? NSPersistentCloudKitContainer.Event, event.endDate != nil else { return }
                    self?.finished(event)
                }
            },
            // 登录、退出、暂时用不了的恢复了
            NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.accountMayHaveChanged() }
            },
        ]
    }

    private func finished(_ event: NSPersistentCloudKitContainer.Event) {
        faults.finished(store: event.storeIdentifier, type: event.type.rawValue,
                        succeeded: event.succeeded, error: event.error)
        updateProblem()
        if event.succeeded, event.type == .export ? DataEraser.scrubRequest.hasUnsentDeletions : event.type == .import && !hasDownloaded {
            // 没登录时会不会照样报成功说不准，问过账号可用才算传成了
            let isExport = event.type == .export, start = event.startDate, signOuts = signOuts
            Task {
                let status = await CloudSyncStatus.accountStatus()
                if status == .noAccount {
                    signedOut()
                    return accountMayHaveChanged()
                }
                guard status == .available, signOuts == self.signOuts else { return }
                if isExport { DataEraser.scrubRequest.exported(startedAt: start) } else { hasDownloaded = true }
            }
        }
        // 又传成了，账号却还记着用不了：多半早就恢复了，重新问一次
        if event.succeeded, accountProblem != nil { accountMayHaveChanged() }
    }

    /// 没登录时系统不一定报错，要自己问
    func accountMayHaveChanged() {
        Task { await refreshAccount() }
    }

    func refreshAccount() async {
        accountQuery += 1
        let query = accountQuery
        let status = await CloudSyncStatus.accountStatus()
        // 后面又问了一次的也要先记：到那时可能已经登录回来，中间退出过就没人知道了
        if status == .noAccount { signedOut() }
        guard query == accountQuery else { return }
        // 没查成等于什么也没学到，保留已知的结论
        if status != .couldNotDetermine || accountStatus == nil { accountStatus = status }
        updateProblem()
    }

    private func signedOut() {
        hasDownloaded = false
        signOuts += 1
        DataEraser.scrubRequest.signedOut()
    }

    private var accountProblem: Problem? {
        switch accountStatus {
        case .noAccount: .notSignedIn
        case .restricted: .restricted
        case .temporarilyUnavailable: .accountUnavailable
        default: nil
        }
    }

    /// 账号用不了时别的失败多半都是它引起的，先说它
    private func updateProblem() {
        let now = accountProblem ?? faults.worst.map { .fault($0.kind) }
        if now != problem { problem = now }
    }
}

extension CloudSyncHealth.Problem {
    /// 面板同步格上悬停和旁白读到的那一句，与设置 · 同步页的说法相同
    var explanation: String {
        switch self {
        case .notSignedIn: Self.account(String(localized: "Not Signed In"))
        case .restricted: Self.account(String(localized: "Restricted"))
        case .accountUnavailable, .fault(.temporary): String(localized: "iCloud is temporarily unavailable. Copymunk will try again.")
        case .fault(.storageFull): String(localized: "Your iCloud storage is full")
        case .fault(.incomplete): String(localized: "Some clips haven’t synced with iCloud yet. Copymunk will keep trying.")
        }
    }

    private static func account(_ status: String) -> String { "\(String(localized: "iCloud Account")) – \(status)" }
}

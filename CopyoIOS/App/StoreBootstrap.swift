import Foundation
import CopyoCore
import SwiftData

/// 建库的结果：容器本身，加上「这次到底有没有挂上 CloudKit、没挂是因为什么」。
///
/// 后面这两项必须和容器一起产出：SwiftData 在没有 entitlement / 没登录 iCloud 时
/// 照样能把 CloudKit 容器建出来，只是一个字节都传不出去，事后再问是问不出来的。
struct StoreBootstrap {
    let container: ModelContainer
    let cloudKitActive: Bool
    let offReason: SyncOffReason?
    /// 库打不开，`container` 只是一个空的内存占位。这时界面要直说，任何内容都不能往里存
    var isLibraryUnavailable = false
    /// 打不开的那份库在哪。取不到 App Group 容器时是 nil：没有文件可移，只能重试
    var brokenStoreURL: URL?
    /// 打不开是因为空间不足：该让用户腾空间，不给「重新开始」
    var isStorageFull = false

    /// 按启动参数与用户设置建库。
    /// 顺序：内存演示库 → App Group 共享库（可能带 CloudKit）→ 同一文件的本地库 → 内存库兜底。
    /// 最后一档只为了让应用能打开、把「历史打不开」说出来，见 `isLibraryUnavailable`。
    /// - Parameter readingEveryClip: 从「历史打不开」恢复时传 true：平时的检查查不出长文本那部分的损坏，
    ///   只用它的话会换回正常界面、历史页一取又失败，两个页面来回跳
    static func make(launch: LaunchOptions = .current, readingEveryClip: Bool = false) -> StoreBootstrap {
        let check = readingEveryClip ? CopyoStore.checkEveryClipReadable : CopyoStore.checkReadable
        if launch.useDemoData {
            return StoreBootstrap(container: makeInMemoryContainer(),
                                  cloudKitActive: false,
                                  offReason: .localOnlyLaunch)
        }

        let wantsCloud = IOSSettings.cloudSyncEnabled && !launch.localOnly
        let hasEntitlement = CloudKitEntitlement.isPresent
        let useCloud = wantsCloud && hasEntitlement

        let deniedReason: SyncOffReason? = if launch.localOnly {
            .localOnlyLaunch
        } else if !IOSSettings.cloudSyncEnabled {
            .disabledInSettings
        } else if !hasEntitlement {
            .noEntitlement
        } else {
            nil
        }

        var storeURL: URL?
        do {
            let url = try CopyoStore.appGroupStoreURL()
            storeURL = url
            // 必须在建库之前：建完库文件一定存在，就分不出是不是老用户了；
            // 而且库打不开时也要落定，扩展进程靠它决定裁不裁
            recordMirroring(mountsCloudKit: useCloud, hasEntitlement: hasEntitlement, storeURL: url)
            do {
                let container = try CopyoStore.makeContainer(url: url, cloudKit: useCloud)
                try check(container)
                return StoreBootstrap(container: container,
                                      cloudKitActive: useCloud,
                                      offReason: useCloud ? nil : deniedReason)
            } catch where useCloud {
                // CloudKit 镜像建不起来：退回同一个文件的本地容器，历史一条不少，
                // 只是这次启动不同步。绝不能因此崩溃，更不能落到内存库把用户数据藏起来。
                let container = try CopyoStore.makeContainer(url: url, cloudKit: false)
                try check(container)
                return StoreBootstrap(container: container,
                                      cloudKitActive: false,
                                      offReason: .failed(error.localizedDescription))
            }
        } catch {
            return unavailable(error, at: storeURL)
        }
    }

    static func unavailable(_ error: Error, at storeURL: URL?) -> StoreBootstrap {
        StoreBootstrap(container: makeInMemoryContainer(),
                       cloudKitActive: false,
                       offReason: .failed(error.localizedDescription),
                       isLibraryUnavailable: true,
                       brokenStoreURL: storeURL,
                       isStorageFull: storeURL.map(CopyoStore.isStorageFull(at:)) ?? false)
    }

    /// 把「这份库挂上过 iCloud 没有」写进 App Group。演示模式走不到这里
    private static func recordMirroring(mountsCloudKit: Bool, hasEntitlement: Bool, storeURL: URL) {
        let defaults = CopyoAppGroup.defaults
        let recorded = defaults.object(forKey: CopyoAppGroup.Key.everMirrored) as? Bool
        let value = HistoryRetention.everMirrored(
            recorded: recorded,
            mountsCloudKit: mountsCloudKit,
            hasEntitlement: hasEntitlement,
            storeExists: FileManager.default.fileExists(atPath: storeURL.path)
        )
        if value != recorded { defaults.set(value, forKey: CopyoAppGroup.Key.everMirrored) }
    }

    private static func makeInMemoryContainer() -> ModelContainer {
        let schema = Schema(CopyoSchema.models)
        // cloudKitDatabase 必须显式 .none，理由同 CopyoStore.makeContainer：默认 .automatic 签了 entitlement 就镜像，
        // 内存库照样会从 iCloud 拉回真实历史，演示数据和删改也会被推上去
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        // 内存容器只依赖 schema 本身，建不起来说明模型定义就有问题，早崩比带病运行好
        return try! ModelContainer(for: schema, configurations: configuration)
    }
}

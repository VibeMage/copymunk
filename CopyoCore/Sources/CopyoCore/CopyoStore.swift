import Foundation
import SwiftData

/// 统一的存储位置与容器工厂：各平台都从这里取 ModelContainer，
/// 保证同一份数据库文件在「本地 / 文件夹同步 / iCloud 同步」之间切换时不会换位置、不丢数据。
public enum CopyoStore {
    /// CloudKit 私有数据库的容器标识
    public static let cloudKitContainerIdentifier = "iCloud.dev.vibemage.Copyo"

    /// iOS 主应用与各扩展共享容器的 App Group 标识
    public static let appGroupIdentifier = "group.dev.vibemage.Copyo"

    /// 数据库在容器里的目录名与文件名
    public static let directoryName = "Copyo"
    public static let storeName = "Copyo.store"

    public enum StoreError: LocalizedError {
        /// 取不到 App Group 容器：capability 没开，或几个 target 里的标识写得不一样
        case appGroupUnavailable(String)

        public var errorDescription: String? {
            switch self {
            case .appGroupUnavailable(let identifier):
                return "App Group container \(identifier) is unavailable. Enable the App Groups capability and use the same identifier in the app and every extension."
            }
        }
    }

    /// 默认数据库位置：~/Library/Application Support/Copyo/Copyo.store
    /// 顺带创建所在目录，调用方拿到的路径一定可写。
    public static func defaultStoreURL() throws -> URL {
        let appSupport = try FileManager.default.url(for: .applicationSupportDirectory,
                                                     in: .userDomainMask,
                                                     appropriateFor: nil,
                                                     create: true)
        return try storeURL(in: appSupport)
    }

    /// 在给定的容器目录里解析数据库位置，顺带创建所在目录。
    public static func storeURL(in container: URL,
                               fileManager: FileManager = .default) throws -> URL {
        let directory = container.appendingPathComponent(directoryName, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(storeName)
    }

    /// App Group 容器内的数据库位置：<group container>/Copyo/Copyo.store
    /// iOS 主应用、分享扩展、Intent 都要打开同一份库，只能放在共享容器里；
    /// 沙盒里的 Application Support 是每个进程各自一份，扩展写进去主应用看不到。
    public static func appGroupStoreURL(groupIdentifier: String = appGroupIdentifier) throws -> URL {
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else {
            throw StoreError.appGroupUnavailable(groupIdentifier)
        }
        let directory = container.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(storeName)
    }

    /// 建立容器。`cloudKit` 为 true 时把这份存储镜像到 CloudKit 私有数据库；
    /// 存储 URL 两种情况完全一致，因此切换同步方式只是换一层镜像，本地数据原样保留。
    ///
    /// `allowsSave` 默认 true，现有调用方一处都不用改。传 false 是**只读打开**，目前只有
    /// 键盘扩展这么用，理由是那个进程独有的两条约束：
    ///
    /// - 键盘可能是 schema 变更后**第一个**打开这份库的进程（用户完全可能先在别处打字、
    ///   过几天才再打开 Copyo）。可写配置会就地跑轻量迁移，而那要在键盘那点内存预算和
    ///   很短的看门狗时限里完成；只读配置不迁移，它会直接失败，于是键盘能退化成
    ///   「打开 Copyo 后再试」，而不是迁到一半被系统杀掉。
    /// - 键盘写进去的东西在主应用下次启动之前上不了 CloudKit，还会和主应用自己的排序打架。
    ///   只读是把「不许写」这条约束**交给 SwiftData 去保证**，而不是指望每个调用点自觉。
    ///
    /// 注意只读打开本身也可能抛：真正只读的 SQLite 在 WAL 需要恢复时会拒绝打开。调用方必须
    /// 为抛错准备好界面，不能 `try!`。
    public static func makeContainer(url: URL, cloudKit: Bool, allowsSave: Bool = true) throws -> ModelContainer {
        let schema = Schema(CopyoSchema.models)
        let configuration = cloudKit
            ? ModelConfiguration(schema: schema,
                                 url: url,
                                 allowsSave: allowsSave,
                                 cloudKitDatabase: .private(cloudKitContainerIdentifier))
            // cloudKitDatabase 必须显式写 .none。它的默认值是 .automatic，意思是
            // 「签了 CloudKit entitlement 就开镜像」——而上架版正是签了的。不写的话
            // 用户把同步设成「关闭」，SwiftData 照样把整个库镜像到他的 iCloud，
            // 而且本地删掉的条目几秒后就从云端回来。实测：全新的空库启动 8 秒后
            // 自己长出 6 条旧记录，syncMode 全程是 off。
            : ModelConfiguration(schema: schema,
                                 url: url,
                                 allowsSave: allowsSave,
                                 cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: configuration)
    }

    /// 把这份数据库连同外部存储、CloudKit 资产暂存一起从磁盘上删掉。
    ///
    /// delete + save 不够：SQLite 不把释放的页清零，删掉的正文仍然能从 .store 里捞出来
    /// （实测 400 条擦除后 `strings` 还能捞到 83 条，-wal 里另有 240 条）。只有把文件
    /// 整个删掉重建才算真的抹干净；而容器一旦建起来就没有关闭的 API，所以这件事只能在
    /// 下次启动、makeContainer 之前做。
    ///
    /// 只删名字能算出来的那几样，不做前缀匹配：用户手工放在同目录下的
    /// `Copyo.store.backup` 之类不该被顺手带走。
    public static func destroyStore(at url: URL, fileManager: FileManager = .default) {
        for file in files(ofStoreAt: url) {
            try? fileManager.removeItem(at: file)
        }
    }

    /// 把打不开的数据库连同 -wal、-shm、图片的外部存储目录一起**移**到旁边的备份文件夹，原名不变，
    /// 之后就能在原处重建。只移动，不删除；中途有一样移不动就把已经移走的放回原位再抛错。
    ///
    /// 必须在没有容器开着这份库的时候调用。
    /// - Returns: 备份文件夹
    public static func setAsideStore(at url: URL, now: Date = Date(), fileManager: FileManager = .default) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "Backup \(formatter.string(from: now))"
        let directory = url.deletingLastPathComponent()
        var backup = directory.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while fileManager.fileExists(atPath: backup.path) {
            backup = directory.appendingPathComponent("\(name) \(suffix)", isDirectory: true)
            suffix += 1
        }
        try fileManager.createDirectory(at: backup, withIntermediateDirectories: false)
        var moved: [(from: URL, to: URL)] = []
        do {
            // 主文件最后移：万一中途断电，原处剩下的仍是那份打不开的库，下次启动照样会说，
            // 而不是建出一个新库、再把旧的 -wal 认成它的
            for file in files(ofStoreAt: url).reversed() where fileManager.fileExists(atPath: file.path) {
                let target = backup.appendingPathComponent(file.lastPathComponent)
                try fileManager.moveItem(at: file, to: target)
                moved.append((file, target))
            }
        } catch {
            for (from, to) in moved.reversed() { try? fileManager.moveItem(at: to, to: from) }
            if (try? fileManager.contentsOfDirectory(atPath: backup.path))?.isEmpty == true {
                try? fileManager.removeItem(at: backup)
            }
            throw error
        }
        return backup
    }

    /// 一份数据库在磁盘上的全部文件，主文件在最前
    private static func files(ofStoreAt url: URL) -> [URL] {
        let directory = url.deletingLastPathComponent()
        let storeName = url.lastPathComponent
        let base = (storeName as NSString).deletingPathExtension
        return [
            storeName,                  // Copyo.store
            storeName + "-wal",
            storeName + "-shm",
            storeName + "-journal",     // 回滚日志模式下的那一份
            ".\(base)_SUPPORT",         // externalStorage 的大块数据
            "\(base)_ckAssets",         // CloudKit 资产暂存
        ].map { directory.appendingPathComponent($0) }
    }
}

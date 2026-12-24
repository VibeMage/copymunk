import AppKit
import CopyoCore
import os
import SwiftData

/// 通过 iCloud Drive 文件夹在多台 Mac 之间同步剪贴板历史。
///
/// 每台设备把自己的历史快照写成 `device-<id>.json`（图片放 `assets/<hash>.png`），
/// 并定期合并其他设备的快照。快照式同步不传播删除：本地删掉的旧条目不会复活，
/// 因为每条只导入一次，自己导出过的也不再导入（见 FolderSyncRecord）。
@MainActor
final class SyncService {
    private let context: ModelContext
    private var timer: Timer?

    private static let deviceIDKey = "syncDeviceID"
    private static let cursorsKey = "syncCursors"
    /// 见过的条目，见 FolderSyncRecord
    private static let recordKey = "syncSeenItems"
    private static let pastDeviceIDsKey = "syncPastDeviceIDs"

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Copymunk", category: "FolderSync")

#if APPSTORE
    /// 当前计时器正在用的书签，用于识别「用户中途换了文件夹」。比书签而不是比解析结果：
    /// 解析可能会去挂载网络盘，连不上时要等很久
    private var activeBookmark: Data?
#endif

    init(context: ModelContext) {
        self.context = context
        // 每次启动把当前标识记进「本机用过的标识」，理由见 knownDeviceIDs
        Self.registerCurrentDeviceID()
    }

    /// 本机用过的所有设备标识。syncDeviceID 丢了就会重新生成一个（配置被重置、换了
    /// 用户账户、偏好文件只恢复了一半），而旧的 device-<id>.json 是本机写进去的、
    /// 装着上限 500 条的明文。自跳过是文件名子串判断，换了 UUID 之后那份就不再被认成
    /// 「自己的」：导入时会把本机刚删掉的历史原样读回来，擦除时也漏掉不删。
    static var knownDeviceIDs: Set<String> {
        var ids = Set(UserDefaults.standard.stringArray(forKey: pastDeviceIDsKey) ?? [])
        ids.insert(deviceID)
        return ids
    }

    private static func registerCurrentDeviceID() {
        let defaults = UserDefaults.standard
        var ids = defaults.stringArray(forKey: pastDeviceIDsKey) ?? []
        let current = deviceID
        guard !ids.contains(current) else { return }
        ids.append(current)
        defaults.set(ids, forKey: pastDeviceIDsKey)
    }

    /// 历史重建之后换一个设备标识，快照从此写进新文件。沿用旧标识的话，下一轮就会用空历史
    /// 盖掉同步文件夹里那份好快照。旧标识仍算自己的（knownDeviceIDs）：不会被导回来，「删除所有数据」也会删它。
    /// - Returns: 旧标识。历史最后没有重建的话交给 `resumeSnapshotFile`
    static func startNewSnapshotFile() -> String {
        registerCurrentDeviceID()
        let previous = deviceID
        UserDefaults.standard.removeObject(forKey: deviceIDKey)
        return previous
    }

    /// 历史还是原来那份：接着用原来的标识
    static func resumeSnapshotFile(_ previous: String) {
        UserDefaults.standard.set(previous, forKey: deviceIDKey)
    }

    // MARK: - 目录与设备标识

    static var deviceID: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: deviceIDKey) { return existing }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: deviceIDKey)
        return fresh
    }

    /// 上次同步成功的时间（timeIntervalSince1970），设置页用 @AppStorage 直接读。
    /// 两种构建都记：直接分发版的同步页也收敛成「路径 + 状态行」（第八节第 16 条），要显示「已同步 · 3 分钟前」
    static let lastSyncedAtKey = "syncLastSyncedAt"
    /// 上次同步失败的原因，空串表示没有失败
    static let lastErrorKey = "syncLastError"

    /// 同步失败是完全静默的，不记下来的话设置页会一直显示「同步正常」，
    /// 而实际上可能一个字节都没写出去。
    enum SyncFailure: String {
        /// 目录够不着或没有权限：文件夹被删、卷没挂载、目录只读、书签失效
        case noAccess
        /// 目录够得着，但这一轮没做完：盘满、本机库存不进去、别的设备的快照读不出来
        case incomplete

        init(_ error: Error) {
            switch (error as? CocoaError)?.code {
            case .fileNoSuchFile?, .fileReadNoSuchFile?, .fileReadNoPermission?,
                 .fileWriteNoPermission?, .fileWriteVolumeReadOnly?:
                self = .noAccess
            default:
                self = .incomplete
            }
        }
    }

    /// 最近一轮的失败原因，nil 表示成功（或还没同步过）
    static var lastFailure: SyncFailure? {
        UserDefaults.standard.string(forKey: lastErrorKey).flatMap(SyncFailure.init(rawValue:))
    }

    private static func recordSuccess() {
        let defaults = UserDefaults.standard
        defaults.set(Date().timeIntervalSince1970, forKey: lastSyncedAtKey)
        // 30 秒一轮，稳态下不做无谓的写入
        if defaults.string(forKey: lastErrorKey)?.isEmpty == false {
            defaults.set("", forKey: lastErrorKey)
        }
    }

    private static func recordFailure(_ failure: SyncFailure) {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: lastErrorKey) != failure.rawValue else { return }
        defaults.set(failure.rawValue, forKey: lastErrorKey)
    }

    /// 只记错误域和代码：userInfo 里可能带着路径，Core Data 的还可能带着条目正文
    private static func log(_ step: StaticString, _ error: Error) -> SyncFailure {
        let nsError = error as NSError
        logger.error("Sync \(step, privacy: .public) failed: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)")
        return SyncFailure(error)
    }

#if APPSTORE
    /// 沙盒里进程只能访问用户亲自选过的目录，路径字符串一律无效。
    /// 设置页用 NSOpenPanel 取得授权后存下安全作用域书签，这里再解析回 URL。
    static let bookmarkKey = "syncFolderBookmark"

    static var syncRoot: URL? { resolveRoot() }

    /// 用户选过目录没有。选过但眼下解析不出来（卷没挂上）是「够不着」，不是「没选」
    static var hasChosenFolder: Bool { UserDefaults.standard.data(forKey: bookmarkKey) != nil }

    /// - Parameter unattended: 不是用户触发的。只看卷挂上没有，不替用户去挂载、也不弹登录框，
    ///   否则连不上的网络盘会卡住主线程
    static func resolveRoot(unattended: Bool = false) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: unattended ? [.withSecurityScope, .withoutMounting, .withoutUI]
                                                     : [.withSecurityScope],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &isStale) else { return nil }
        // 书签能解析不代表还能访问：拿不到安全作用域时必须报告「没有同步目录」，
        // 否则设置页会永远显示旧路径 + 开着的开关，而每一轮同步都在这里静默退出。
        guard url.startAccessingSecurityScopedResource() else { return nil }
        defer { url.stopAccessingSecurityScopedResource() }
        // 目录被改名或移动后书签会变「陈旧」：趁现在还能解析，立刻换成新书签，
        // 否则下次启动就彻底失去访问权，用户得重新选一遍文件夹。
        if isStale, let refreshed = try? url.bookmarkData(options: .withSecurityScope,
                                                          includingResourceValuesForKeys: nil,
                                                          relativeTo: nil) {
            UserDefaults.standard.set(refreshed, forKey: bookmarkKey)
        }
        return url
    }
#else
    /// 同步目录的父目录：默认 iCloud Drive。设置里填了自定义路径时，那个路径本身
    /// 就是同步目录（不再往下加一层 `Copyo/`），这种情况返回 nil。
    static var syncContainer: URL? {
        guard (UserDefaults.standard.string(forKey: "syncFolderOverride") ?? "").isEmpty else { return nil }
        let icloudDrive = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: icloudDrive.path) else { return nil }
        return icloudDrive
    }

    /// 同步目录：默认 iCloud Drive/Copyo；也可在设置中改为任意共享文件夹
    /// （公司 NAS、Dropbox 等——只要多台设备都能读写同一目录即可同步）。
    /// 纯计算，不建目录：同步关着的时候设置页也会读它。
    static var syncRoot: URL? {
        if let custom = UserDefaults.standard.string(forKey: "syncFolderOverride"),
           !custom.isEmpty {
            let url = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else { return nil }
            return url
        }
        guard let container = syncContainer else { return nil }
        return SyncFolderLayout.root(in: container)
    }
#endif

    static var isAvailable: Bool { syncRoot != nil }

#if !APPSTORE
    /// 直接分发版有默认目录，不存在「没选」
    static let hasChosenFolder = true
#endif

    /// 只有「文件夹」这一种同步方式会用到本服务；关闭与 iCloud 方式下计时器必须停住，
    /// 否则 iCloud 同步的删除刚生效就会被快照重新导入回来。
    ///
    /// cloudKitActive 也要看：容器是启动时建的，从 iCloud 切到文件夹又没重启时，方式
    /// 已经是 folder，而这次会话的容器仍然挂着 CloudKit 镜像——两套同步一起跑正是
    /// 上面那句要避免的。设置页现在会在这种切换时当场拦下并回退选择器，所以这个状态
    /// 正常走不到；这一条留着，因为它才是这个不变式本身。
    var isEnabled: Bool {
        // 历史打不开时手里只有一个空的内存库：一导出就盖掉本机的好快照，一导入游标就前进
        SyncMode.current == .folder && AppDelegate.shared?.cloudKitActive != true
            && AppDelegate.shared?.storeUnavailable != true
    }

    // MARK: - 生命周期

    func updateActivation() {
#if APPSTORE
        let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey)
        // 用户换了同步文件夹时必须重启计时器：start() 在计时器已存在时直接返回，
        // 否则新目录要等到下一个 30s 周期才生效。
        if timer != nil, bookmark != activeBookmark {
            stop()
        }
        activeBookmark = bookmark
#endif
        // 目录眼下够不着也要起计时器：网络盘、外置盘常常比 App 晚挂上，每轮再看一眼，
        // 挂上了自己恢复。够不着的那几轮由 syncNow 记成失败，不会显示正常
        if isEnabled && Self.hasChosenFolder {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard timer == nil else { return }
        syncNow()
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncNow(unattended: true)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// - Parameter unattended: 计时器或设置页自动刷新触发，不去挂载卷，见 resolveRoot
    func syncNow(unattended: Bool = false) {
        guard isEnabled, Self.hasChosenFolder else { return }
#if APPSTORE
        guard let picked = Self.resolveRoot(unattended: unattended) else {
            Self.recordFailure(.noAccess)
            return
        }
        // 安全作用域必须成对开关：每轮同步开始前申请，结束后立即归还，
        // 否则句柄会一直累积，最终连自己都拿不到访问权。
        guard picked.startAccessingSecurityScopedResource() else {
            Self.recordFailure(.noAccess)
            return
        }
        defer { picked.stopAccessingSecurityScopedResource() }
        // 用户可能选的是 iCloud Drive 根目录或公司共享盘，绝不能把 device-*.json
        // 和 assets/ 直接摊在别人的目录里。安全作用域覆盖子路径，无需第二个书签。
        let root = SyncFolderLayout.prepareRoot(in: picked)
#else
        let root: URL
        if let container = Self.syncContainer {
            root = SyncFolderLayout.prepareRoot(in: container)
        } else {
            // 设置里填了自定义目录：那个路径本身就是同步目录，名字由用户定，不改
            guard let custom = Self.syncRoot else {
                Self.recordFailure(.noAccess)
                return
            }
            root = custom
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
#endif
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try? FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        // 导出失败也照样导入：目录只读时别的设备的内容仍然进得来
        var record = FolderSyncRecord(stored: UserDefaults.standard.dictionary(forKey: Self.recordKey))
        var exported: Set<String> = []
        let failures = exportSnapshot(to: root, assets: assets, record: &record, exported: &exported)
            + importSnapshots(from: root, assets: assets, record: record, exported: exported)
        if failures.isEmpty {
            Self.recordSuccess()
        } else {
            // 两种都有时先说目录够不着，那是用户能处理的
            Self.recordFailure(failures.contains(.noAccess) ? .noAccess : .incomplete)
        }
    }

    // MARK: - 快照格式

    private struct SyncItem: Codable {
        var identity: String
        var kindRaw: String
        var plainText: String?
        var rtfBase64: String?
        var imageHash: String?
        var filePaths: [String]
        var sourceAppBundleID: String?
        var sourceAppName: String?
        /// 来源色。1.1 及以前的快照没有这个字段（可选，旧快照照常解码）：那时经文件夹同步过来的条目
        /// 来源色一律丢失，iOS 那边只能看到一墙灰（design-spec 7.4.7：Mac 是来源色的唯一生产者）
        var sourceColorHex: String?
        var createdAt: Date
        var pinboardName: String?
    }

    private struct SyncSnapshot: Codable {
        var deviceID: String
        var exportedAt: Date
        var pinboards: [String]
        var items: [SyncItem]
    }

    /// 内容指纹：跨设备判断「同一条内容」
    static func identity(of item: ClipItem) -> String {
        switch item.kind {
        case .image:
            return "i:" + (item.imageHash ?? "")
        case .file:
            return "f:" + ContentHash.sha256(Data(item.filePaths.joined(separator: "\n").utf8))
        default:
            return "t:" + ContentHash.sha256(Data((item.plainText ?? "").utf8))
        }
    }

    // MARK: - 导出

    /// - Parameters:
    ///   - record: 记上这次导出的。之后在本机删掉，别的设备再带回来时就认得
    ///   - exported: 这次导出的内容指纹
    /// - Returns: 这一轮没写成的原因，空数组表示全部写出
    private func exportSnapshot(to root: URL, assets: URL, record: inout FolderSyncRecord,
                                exported: inout Set<String>) -> [SyncFailure] {
        var failures: [SyncFailure] = []
        var descriptor = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = FolderSyncRecord.snapshotLimit
        let items: [ClipItem]
        do { items = try context.fetch(descriptor) } catch { return [Self.log("export fetch", error)] }
        let pinboards = (try? context.fetch(FetchDescriptor<Pinboard>())) ?? []

        // 快照里的时间只到秒，旧版本又用「createdAt > 游标」过滤：导出之后同一秒里再复制的内容
        // 会和 exportedAt 相等，永远被滤掉。所以只导出到上一整秒为止，这一秒里的留给下一轮。
        // 时间比现在还晚的不动：那是从时钟偏快的设备导入来的，不是正在发生的这一秒
        // 还在等来源色的（SourceColorBackfill）同样留给下一轮
        let now = Date()
        let limit = min(now, SourceColorBackfill.earliestPending ?? now)
        let currentSecond = Date(timeIntervalSince1970: limit.timeIntervalSince1970.rounded(.down))
        let settled = items.filter { $0.createdAt < currentSecond || $0.createdAt > now }

        let syncItems: [SyncItem] = settled.map { item in
            if item.kind == .image, let hash = item.imageHash {
                let assetURL = assets.appendingPathComponent("\(hash).png")
                if !FileManager.default.fileExists(atPath: assetURL.path), let data = item.imageData {
                    // 原子写：写到一半失败会留下半张图，下一轮看到文件已存在就不再重写
                    do { try data.write(to: assetURL, options: .atomic) } catch { failures.append(Self.log("image write", error)) }
                }
            }
            return SyncItem(identity: Self.identity(of: item),
                            kindRaw: item.kindRaw,
                            plainText: item.plainText,
                            rtfBase64: item.rtfData?.base64EncodedString(),
                            imageHash: item.imageHash,
                            filePaths: item.filePaths,
                            sourceAppBundleID: item.sourceAppBundleID,
                            sourceAppName: item.sourceAppName,
                            sourceColorHex: item.sourceColorHex,
                            createdAt: item.createdAt,
                            pinboardName: item.pinboard?.name)
        }

        // 写文件之前就存下：写完之后、存下之前退出的话，别的设备有了，这边却不记得
        let before = record
        for item in syncItems {
            record.note(identity: item.identity, createdAt: item.createdAt)
            exported.insert(item.identity)
        }
        save(&record, ifChangedFrom: before)

        let snapshot = SyncSnapshot(deviceID: Self.deviceID,
                                    exportedAt: currentSecond.addingTimeInterval(-1),
                                    pinboards: pinboards.map(\.name),
                                    items: syncItems)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let target = root.appendingPathComponent("device-\(Self.deviceID).json")
        do {
            try encoder.encode(snapshot).write(to: target, options: .atomic)
        } catch {
            failures.append(Self.log("snapshot write", error))
        }
        return failures
    }

    /// 「删除所有数据」对同步文件夹的收尾结果
    enum EraseResult: String {
        /// 当前不是文件夹同步，或者从没选过文件夹：没有要清的东西
        case notApplicable
        /// 本机写进去的快照和图片都删掉了
        case erased
        /// 快照删掉了，但有图片留着：删不掉，或者说不准别的设备还用不用
        case imagesRemain
        /// 够不着同步目录（书签失效、卷没挂载、目录被删、iCloud Drive 没开）。
        /// 对话框已经说了「会删掉」，所以这个必须报出来，绝不能静默当成成功。
        case noAccess
    }

    /// 删掉本机写进同步文件夹的快照，以及没有别的设备在用的图片。
    ///
    /// 只删本机自己的那几份快照（当前标识 + 用过的旧标识）：别的设备的 device-*.json 是
    /// 人家的数据，删了对方下一轮还会原样写回来。所以同步文件夹永远不可能被这个按钮
    /// 清干净，确认框必须照实说。
    ///
    /// 图片不能按「本机快照 + 本机库」里的哈希去删：早先删卡、清空、超过上限被清走的图，
    /// 两边都没有记录了，文件却还在。所以反过来，凡是没有别的设备快照引用的都删。
    /// 别的设备正要引用、快照却还没同步到这里的那一张可能被误删；对方下一轮 exportSnapshot
    /// 的 fileExists 判断会重新写出来，导入端的游标也停在它之前，不会永久丢图。
    func eraseExportedSnapshot() -> EraseResult {
        // 从没选过文件夹（只有 App Store 版会这样）：什么都没写出去过，也就没有「没删掉」的副本
        guard SyncMode.current == .folder, Self.hasChosenFolder else { return .notApplicable }
        let fileManager = FileManager.default
        let roots: [URL]
#if APPSTORE
        guard let picked = Self.syncRoot, picked.startAccessingSecurityScopedResource() else {
            Self.recordFailure(.noAccess)
            return .noAccess
        }
        defer { picked.stopAccessingSecurityScopedResource() }
        // 用 root(in:) 而不是 prepareRoot(in:)：擦除的时候不该顺手把目录建出来
        roots = [SyncFolderLayout.root(in: picked)]
#else
        if let container = Self.syncContainer {
            roots = [SyncFolderLayout.root(in: container)]
        } else if let custom = Self.syncRoot {
            roots = [custom]
        } else {
            return .noAccess
        }
#endif
        let mine = Self.knownDeviceIDs
        var reachedAll = true
        var imagesRemain = false
        for root in roots {
            // 目录压根不存在 = 没什么可删的，不算失败
            guard fileManager.fileExists(atPath: root.path) else { continue }
            guard let files = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
                reachedAll = false
                continue
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var inUse: Set<String> = []
            var knowsInUse = true
            for file in files where file.lastPathComponent.hasPrefix("device-") && file.pathExtension == "json" {
                let name = file.lastPathComponent
                if mine.contains(where: { name.contains($0) }) {
                    do { try fileManager.removeItem(at: file) } catch { reachedAll = false }
                } else if let data = try? Data(contentsOf: file),
                          let snapshot = try? decoder.decode(SyncSnapshot.self, from: data) {
                    inUse.formUnion(snapshot.items.compactMap(\.imageHash))
                } else {
                    knowsInUse = false
                }
            }
            let assets = root.appendingPathComponent("assets", isDirectory: true)
            guard fileManager.fileExists(atPath: assets.path) else { continue }
            // 有一份别人的快照读不出来，就不知道哪些图还有人用：宁可留着并报出来，也不能误删
            guard knowsInUse,
                  let images = try? fileManager.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil) else {
                imagesRemain = true
                continue
            }
            for image in images where Self.isExportedImage(image)
                && !inUse.contains(image.deletingPathExtension().lastPathComponent) {
                do { try fileManager.removeItem(at: image) } catch { imagesRemain = true }
            }
        }
        guard reachedAll else {
#if APPSTORE
            Self.recordFailure(.noAccess)
#endif
            return .noAccess
        }
        return imagesRemain ? .imagesRemain : .erased
    }

    /// `<SHA-256>.png`。用户自己放进 assets/ 的文件不归我们删
    private static func isExportedImage(_ url: URL) -> Bool {
        let hash = url.deletingPathExtension().lastPathComponent
        return url.pathExtension == "png" && hash.count == 64 && hash.allSatisfy(\.isHexDigit)
    }

    // MARK: - 导入合并

    /// - Returns: 这一轮没导入成的原因，空数组表示没有出错（图片还没到、留给下一轮的不算）
    private func importSnapshots(from root: URL, assets: URL, record: FolderSyncRecord, exported: Set<String>) -> [SyncFailure] {
        var failures: [SyncFailure] = []
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch {
            return [Self.log("folder read", error)]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var cursors = (UserDefaults.standard.dictionary(forKey: Self.cursorsKey) as? [String: Double]) ?? [:]
        // 旧版本写的快照，exportedAt 那一秒可能没写全，所以等于游标的也要看。
        // 看过的都记在 `record` 里：用户在本机删掉的条目不能每轮都跑回来（对方离线、快照不再变时尤其如此）
        let before = record
        var record = record
        var localIdentities: Set<String>? // 惰性构建，多数轮询没有新内容
        // 导入写进一次性的 context，存不进去就整个丢掉，下一轮重来。不写进共用的 context：
        // 失败后得撤掉插入的对象，而 rollback 会连带丢掉面板那边没存的改动。
        // autosave 必须关：实测保存失败约 14 秒后它会自己重试，把每条写成两份
        let importContext = ModelContext(context.container)
        importContext.autosaveEnabled = false
        // 不只跳过当前标识：本机换过 UUID 时那份孤儿快照也是自己的
        let mine = Self.knownDeviceIDs

        for file in files where file.lastPathComponent.hasPrefix("device-") && file.pathExtension == "json" {
            let name = file.lastPathComponent
            guard !mine.contains(where: { name.contains($0) }) else { continue }
            let snapshot: SyncSnapshot
            do {
                snapshot = try decoder.decode(SyncSnapshot.self, from: Data(contentsOf: file))
            } catch CocoaError.fileReadNoSuchFile {
                continue // 列目录之后对方刚好删掉了
            } catch {
                // 目录已经列出来了，读不了的只是这一份：没有权限也不算目录够不着，重选文件夹解决不了
                _ = Self.log("snapshot read", error)
                failures.append(.incomplete)
                continue
            }

            let cursor = cursors[snapshot.deviceID]
            var oldestSkipped: Date?
            for remote in snapshot.items {
                if record.isNew(identity: remote.identity, createdAt: remote.createdAt, from: snapshot.deviceID, cursor: cursor) {
                    // 刚导出过的不用查整个库：自己复制的每一条，别的设备收到后都会原样带回来一次
                    if !exported.contains(remote.identity), localIdentities == nil {
                        let all = (try? context.fetch(FetchDescriptor<ClipItem>())) ?? []
                        localIdentities = Set(all.map { Self.identity(of: $0) })
                    }
                    guard exported.contains(remote.identity) || localIdentities?.contains(remote.identity) == true
                            || insert(remote, assets: assets, into: importContext) else {
                        // 图片资产还没同步下来，留给下一轮：不能记成见过，游标也要停在它之前，
                        // 否则这张图永远进不来
                        oldestSkipped = min(oldestSkipped ?? remote.createdAt, remote.createdAt)
                        continue
                    }
                    localIdentities?.insert(remote.identity)
                }
                record.note(identity: remote.identity, createdAt: remote.createdAt)
            }
            advance(&cursors, snapshot, notBeyond: oldestSkipped)
            record.finish(snapshot.deviceID, items: snapshot.items.map { ($0.identity, $0.createdAt) }, cursor: cursors[snapshot.deviceID])
        }

        // 先落盘再写游标：反过来的话保存一失败，这批条目就被当成导入过，再也进不来
        do {
            if importContext.hasChanges {
                // 放不下的图片和富文本，存的时候不报错而是直接崩溃，要先量空间。放不下就算这一轮没成，下一轮再来
                let blobs = importContext.insertedModelsArray.compactMap { $0 as? ClipItem }.flatMap { [$0.rtfData, $0.imageData] }
                try CopyoStore.ensureRoom(for: blobs, in: importContext)
                try importContext.save()
                AppDelegate.shared?.history.noteExternalChange()
            }
            UserDefaults.standard.set(cursors, forKey: Self.cursorsKey)
            save(&record, ifChangedFrom: before)
        } catch {
            failures.append(Self.log("import save", error))
        }
        return failures
    }

    /// 30 秒一轮，没有新内容时不重写
    private func save(_ record: inout FolderSyncRecord, ifChangedFrom before: FolderSyncRecord) {
        record.trim()
        guard record != before else { return }
        UserDefaults.standard.set(record.stored, forKey: Self.recordKey)
    }

    /// 游标只许前进：旧快照的导出时间更早，直接覆盖会把游标拉回去，下一轮就得白扫一遍全表。
    ///
    /// `notBeyond` 是这一轮因为图片资产缺失而跳过的最早条目：游标要停在它之前，
    /// 代价是这份快照下一轮还要再扫一遍（上限 500 条，可以接受），换来的是不会永久丢图。
    private func advance(_ cursors: inout [String: Double], _ snapshot: SyncSnapshot, notBeyond: Date? = nil) {
        var target = snapshot.exportedAt.timeIntervalSince1970
        if let notBeyond {
            target = min(target, notBeyond.timeIntervalSince1970 - 0.001)
        }
        if let existing = cursors[snapshot.deviceID], existing >= target { return }
        cursors[snapshot.deviceID] = target
    }

    /// - Returns: false 表示这条依赖的图片资产还不在，本轮没有插入
    @discardableResult
    private func insert(_ remote: SyncItem, assets: URL, into context: ModelContext) -> Bool {
        let kind = ClipKind(rawValue: remote.kindRaw) ?? .text
        var imageData: Data?
        if kind == .image, let hash = remote.imageHash {
            imageData = try? Data(contentsOf: assets.appendingPathComponent("\(hash).png"))
            guard imageData != nil else { return false }
        }
        let item = ClipItem(kind: kind,
                            plainText: remote.plainText,
                            rtfData: remote.rtfBase64.flatMap { Data(base64Encoded: $0) },
                            imageData: imageData,
                            filePaths: remote.filePaths,
                            sourceAppBundleID: remote.sourceAppBundleID,
                            sourceAppName: remote.sourceAppName,
                            // 还在跑旧版本的 Mac 会写出烤死的回退色，导入时改写成 nil（第八节第 30 条）
                            sourceColorHex: SourceColorMigration.normalized(remote.sourceColorHex))
        item.createdAt = remote.createdAt
        item.imageHash = remote.imageHash
        if let boardName = remote.pinboardName {
            item.pinboard = findOrCreatePinboard(named: boardName, in: context)
        }
        context.insert(item)
        return true
    }

    private func findOrCreatePinboard(named name: String, in context: ModelContext) -> Pinboard {
        let boards = (try? context.fetch(FetchDescriptor<Pinboard>())) ?? []
        if let existing = boards.first(where: { $0.name == name }) {
            return existing
        }
        let board = Pinboard(name: name, sortIndex: (boards.map(\.sortIndex).max() ?? -1) + 1)
        context.insert(board)
        return board
    }
}

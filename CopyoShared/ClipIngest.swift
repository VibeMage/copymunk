import AppIntents
import Foundation
import CopyoCore
import SwiftData

/// 一份待入库的内容。分享扩展从 `NSExtensionItem` 提取、`SaveContentIntent` 从参数构造，
/// 两条路最终都归一成它再交给 `ClipIngest`，保证「分享面板存进来的」和「快捷指令存进来的」
/// 在分类、去重、历史上限上的行为一模一样。
public enum SharePayload: Sendable {
    /// 纯文本 / 富文本。类型交给 `ClipClassifier` 判（可能落成 link 或 color）
    case text(String, rtfData: Data?)
    /// 链接。`title` 只用于预览显示——ClipItem 没有标题字段，入库存的是 URL 本身
    case link(URL, title: String?)
    /// 图片，已经是 PNG；像素尺寸单独带上，免得预览时再解一次码
    case image(png: Data, pixelWidth: Int, pixelHeight: Int)

    /// 预分类。真正入库时 `ClipSaver` 会再判一次，两处结果一致（同一个 `ClipClassifier`）。
    public var kind: ClipKind {
        switch self {
        case .text(let string, let rtf):
            return ClipClassifier.classify(text: string, hasRTF: rtf != nil)
        case .link:
            return .link
        case .image:
            return .image
        }
    }
}

/// 「拿到内容 → 打开共享库 → 入库 → 可选固定」的唯一实现，分享扩展与 App Intent 共用。
///
/// 两个调用方都在扩展 / 后台进程里，没有 UI 兜底也没有主应用的 `AppModel`，
/// 所以规则必须落在同一处：分散实现必然会在历史上限、去重、Pinboard 归属上走形。
public enum ClipIngest {

    public enum IngestError: LocalizedError, CustomLocalizedStringResourceConvertible {
        case nothingToSave
        /// App Group 里的共享库打不开（capability 没配好，或磁盘出问题）
        case storeUnavailable

        public var errorDescription: String? {
            switch self {
            case .nothingToSave:
                return String(localized: "There's nothing to save here.")
            case .storeUnavailable:
                return String(localized: "Copymunk can't open its library right now.")
            }
        }

        /// 快捷指令只认这个协议，不认 `LocalizedError`：少了它，用户看到的是一句笼统的「出错了」
        public var localizedStringResource: LocalizedStringResource {
            switch self {
            case .nothingToSave: "There's nothing to save here."
            case .storeUnavailable: "Copymunk can't open its library right now."
            }
        }
    }

    /// 打开 App Group 里那份共享库。
    ///
    /// **不开 CloudKit 镜像**：扩展进程没有推送 entitlement，SwiftData 的镜像在这里跑不起来，
    /// 硬开只会拖慢建库并留下一串报错。写进本地库的条目会在主应用下次启动挂上镜像时被同步上去。
    ///
    /// 关于「一个文件被两种配置轮流打开」的顾虑（评审提过）：Core Data 里那条经典陷阱的前提是
    /// **有进程显式关掉 persistent history tracking**。SwiftData 不暴露这个开关，
    /// 三个进程走的都是同一个 `CopyoStore.makeContainer`、同一份 ModelConfiguration，
    /// 差别只在 `cloudKitDatabase`，history 语义是一致的；用户在设置里开关 iCloud 同步
    /// 本来就是「同一个 store 挂 / 不挂镜像」的受支持用法。
    /// 但这条链路至今**一次都没跑通过**（构建全是 CODE_SIGNING_ALLOWED=NO，App Group
    /// entitlement 没展开），开发者后台配好之后必须在真机上补一次
    /// 「扩展写 → 主应用读 → CloudKit 同步到 Mac」的端到端复验。
    ///
    /// 打不开、或打开了却读不出来，一律报 `storeUnavailable`：调用方会把错误原样给用户看，
    /// 而系统那句 Core Data 报错没人看得懂。**不在这里修库**，那要用户在主应用里点头。
    public static func makeContainer() throws -> ModelContainer {
        do {
            let container = try CopyoStore.makeContainer(url: CopyoStore.appGroupStoreURL(), cloudKit: false)
            try CopyoStore.checkReadable(container)
            return container
        } catch {
            throw IngestError.storeUnavailable
        }
    }

    /// 共享库里的 Pinboard，按列表顺序。分享面板的「固定到 Pinboard」菜单用它。
    public static func boardOptions(in context: ModelContext) -> [ShareBoardOption] {
        let descriptor = FetchDescriptor<Pinboard>(sortBy: [SortDescriptor(\.sortIndex),
                                                            SortDescriptor(\.createdAt)])
        let boards = (try? context.fetch(descriptor)) ?? []
        return boards.map {
            ShareBoardOption(id: $0.persistentModelID,
                             name: $0.name,
                             iconName: $0.iconName,
                             colorHex: $0.colorHex)
        }
    }

    /// 入库。`pinboardID` 为 nil 就是「不固定」，留在历史里。
    ///
    /// 历史上限从 App Group 的 UserDefaults 读，与主应用设置页的值是同一个——
    /// 否则用户把上限调成 100，分享扩展仍按 500 存，条数对不上。
    ///
    /// Core Spotlight 索引也在这里挂：两个调用方都在主应用**没有运行**时写库，
    /// 等主应用下次启动再补索引的话，用户分享完立刻去系统搜索是搜不到的。
    /// 主屏小组件的刷新同理，而且更显眼——分享完回到主屏，那一格还停在上一条内容上。
    @discardableResult
    public static func save(_ payload: SharePayload,
                            pinboardID: PersistentIdentifier?,
                            in context: ModelContext) throws -> ClipItem {
        let limit = CopyoAppGroup.historyLimit
        // 上限清理挂在每一次插入里，被挤掉的旧条目要同步撤索引
        let onEvicted: ([PersistentIdentifier]) -> Void = { SpotlightIndexer.remove($0) }
        let result: SaveResult
        switch payload {
        case .text(let string, let rtf):
            result = try ClipSaver.save(text: string,
                                        rtfData: rtf,
                                        source: .local,
                                        historyLimit: limit,
                                        restored: CopyoAppGroup.restoredClips,
                                        in: context,
                                        onEvicted: onEvicted)
        case .link(let url, _):
            result = try ClipSaver.save(text: url.absoluteString,
                                        source: .local,
                                        historyLimit: limit,
                                        restored: CopyoAppGroup.restoredClips,
                                        in: context,
                                        onEvicted: onEvicted)
        case .image(let png, _, _):
            result = try ClipSaver.save(imagePNG: png,
                                        source: .local,
                                        historyLimit: limit,
                                        restored: CopyoAppGroup.restoredClips,
                                        in: context,
                                        onEvicted: onEvicted)
        }

        let item = result.item
        // 从现有的板里找，不用 `model(for:)`：选好之后板被别的设备删掉时，它给的是失效对象，不是 nil。
        // 找不到就只存内容、不固定
        if let pinboardID,
           let board = try? context.fetch(FetchDescriptor<Pinboard>()).first(where: { $0.persistentModelID == pinboardID }) {
            // 命中去重时 ClipSaver 刻意不动 pinboard（重复复制不该把条目踢出板子），
            // 但用户这次明确选了板，以用户这次的选择为准
            item.pinboard = board
            try context.save()
        }
        // 索引排在归属确定之后：板名是索引关键词之一，先索引就得再索引一遍。
        // 命中去重的 `.refreshed` 也要走这一步——它原地改了 createdAt（文本类还会改 rtfData /
        // kindRaw），索引里那份已经过期。
        SpotlightIndexer.index(item)
        // 命中去重的 `.refreshed` 也要刷：它原地改了 `createdAt`，这条内容刚跳到历史最前面。
        // 这条路上没法顺带抄同步状态——主应用没运行，`CKContainer` 这个进程也问不了，
        // 小组件那一格显示的是上一次主应用留下的快照，见 `CopyoAppGroup.widgetSyncState`。
        WidgetRefresher.reloadRecentClips()
        return item
    }
}

/// 分享面板里可选的 Pinboard。视图层不直接持有 SwiftData 对象：
/// 分享扩展与主应用演示路由跑在不同的容器上，传一个值类型省掉两边的生命周期问题。
public struct ShareBoardOption: Identifiable, Hashable, Sendable {
    public let id: PersistentIdentifier
    public let name: String
    public let iconName: String?
    public let colorHex: String?

    public init(id: PersistentIdentifier, name: String, iconName: String?, colorHex: String?) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.colorHex = colorHex
    }
}

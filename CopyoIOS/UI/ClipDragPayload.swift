import CoreTransferable
import CopyoCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// iPad 拖放的载荷。一条条目同时提供多种表示，接收方按自己的能力挑：
/// 备忘录取富文本、Safari 取 URL、相册取 PNG、任何输入框都能取纯文本。图片除外，只给 PNG。
///
/// 之所以不直接让 `ClipItem` 遵循 `Transferable`：SwiftData 的模型对象只能在自己的
/// ModelContext 上访问，而拖放的导出闭包会在别的队列跑。这里先把需要的值抄成不可变结构体。
struct ClipTransferable: Transferable, Sendable {
    var kind: ClipKind
    var text: String
    var rtf: Data?
    var url: URL?
    /// 图片只带「去哪里取」，真要导出时才读。iPad 上每张卡片一出现就会造一份载荷，
    /// 带着数据本身的话，光是滑过去就把整库原图读进了内存
    var image: ImageSource?
    var suggestedName: String

    struct ImageSource: Sendable {
        let id: PersistentIdentifier
        let container: ModelContainer
    }

    static var transferRepresentation: some TransferRepresentation {
        // 顺序即优先级：接收方会挑它支持的第一种。
        // 「这条条目没有这种表示」一律走 exportingCondition 关掉整个表示，不要在导出闭包里抛错——
        // 抛错也能工作，但每次导出都会在日志里刷一条 CoreTransferable Fault。
        DataRepresentation(exportedContentType: .png) { payload in
            // 图片还没从 iCloud 下载下来时读不到，照实报错，不给出一个空文件
            guard let image = payload.image, let data = ClipImages.exportPNG(image.id, in: image.container) else {
                if let id = payload.image?.id { await MainActor.run { ClipImages.onExportFailed?(id) } }
                throw CocoaError(.fileReadNoSuchFile)
            }
            return data
        }
        .suggestedFileName { "\($0.suggestedName).png" }
        .exportingCondition { $0.image != nil }

        DataRepresentation(exportedContentType: .rtf) { payload in
            payload.rtf ?? Data()
        }
        .exportingCondition { $0.rtf != nil }

        ProxyRepresentation { (payload: ClipTransferable) -> URL in
            payload.url ?? URL(filePath: "/")
        }
        .exportingCondition { $0.url != nil }

        // 图片不附文字：它没有文字，给出去的是空的。可只要有「纯文本」这个类型，哪怕是空的，
        // 分享面板里靠「打开文件」来接收的 App（系统的「预览」就是）就都不见了
        ProxyRepresentation(exporting: \.text)
            .exportingCondition { $0.image == nil }
    }
}

extension ClipItem {
    /// 拖起这条条目时的载荷。必须在主线程 / 条目自己的 context 上取。
    @MainActor
    var transferable: ClipTransferable {
        ClipTransferable(kind: kind,
                         text: plainText ?? displayTitle,
                         rtf: kind == .richText ? rtfData : nil,
                         url: linkURL,
                         image: ClipImages.Request(self).map { .init(id: $0.id, container: $0.container) },
                         suggestedName: displayTitle.isEmpty ? "Copymunk" : String(displayTitle.prefix(40)))
    }
}

/// 分享面板顶上的小预览。系统要的时候才去取，用的是缩小的图：卡片已经解好的那张还在就直接用。
/// 不能在视图的 body 里拿现成的缩略图：菜单在卡片第一次画时就定了，那时图往往还没解好，之后也不会再算一遍
struct ClipPreviewImage: Transferable, Sendable {
    let request: ClipImages.Request

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { preview in
            // 图片还没从 iCloud 下载下来时没有图，面板照常打开，只是没有预览
            guard let thumbnail = await ClipImages.thumbnail(for: preview.request, box: CGSize(width: 240, height: 240)),
                  let data = thumbnail.image.pngData() else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return data
        }
    }
}

/// 分享一条条目：给出去的是 `transferable`，图片另带一张小预览。
///
/// 要读条目的都在 init 里读好，不能挪进 body：菜单里的 body 可能等菜单显示时才算，那时条目也许刚被
/// 别的设备删掉，头一次去读富文本或图片这类单独存放的字段，进程会直接退出
struct ClipShareLink<Label: View>: View {
    private let payload: ClipTransferable
    private let title: String
    private let preview: ClipPreviewImage?
    private let label: Label
    @Environment(AppModel.self) private var model

    init(item: ClipItem, @ViewBuilder label: () -> Label) {
        payload = item.transferable
        title = item.displayTitleLocalized
        preview = ClipImages.Request(item).map(ClipPreviewImage.init)
        self.label = label()
    }

    var body: some View {
        if let preview, ClipImages.isMissing(preview.request.key) || ClipImages.isUnreadable(preview.request.key) {
            // 图还没下载完、或者解不开，没有东西可分享。`ShareLink` 会照样打开一个空面板
            Button { model.sayWhyImageFailed(preview.request.id) } label: { label }
        } else if let preview {
            ShareLink(item: payload, preview: SharePreview(title, image: preview)) { label }
        } else {
            ShareLink(item: payload, preview: SharePreview(title)) { label }
        }
    }
}

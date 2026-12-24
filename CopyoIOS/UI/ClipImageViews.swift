import CopyoCore
import SwiftData
import SwiftUI

/// 卡片里的图片：缩略图加一行尺寸。命中缓存时第一帧就是图；没命中先画底图或占位块，后台解完再换上。
struct ClipThumbnail: View {
    let item: ClipItem
    /// 图片框的宽（点），决定按多大解码
    let width: CGFloat
    var dense: Bool = false

    @Environment(\.displayScale) private var displayScale
    /// 在屏期间自己留一份：缓存被清掉时，屏上的卡片不该掉回占位块。离屏就放掉，
    /// 否则看过的每张图都常驻内存，缓存的上限形同虚设
    @State private var loaded: ClipImages.Thumbnail?

    private struct TaskID: Equatable {
        let key: String
        let box: CGSize
        /// 有图时恒为 -1，不去听重试的信号
        let retry: Int
    }

    private var height: CGFloat { dense ? CopyoTheme.Metrics.thumbnailDense : CopyoTheme.Metrics.thumbnail }

    var body: some View {
        let key = ClipImages.key(for: item)
        let current = ClipImages.cached(key) ?? (loaded?.key == key ? loaded : nil)
        let box = CGSize(width: (width * displayScale).rounded(.up), height: height * displayScale)
        VStack(alignment: .leading, spacing: 8) {
            // 框先由 Color.clear 定好（列宽 × 缩略图高），图片放在 overlay 里铺满再裁掉。
            // 不能让图片自己参与布局：scaledToFill 的横图在固定高度下算出来比列宽宽，
            // 这个宽度会经 maxWidth: .infinity 一路传给卡片，把瀑布流撑出屏幕、压住另一列。
            // Mac 版 ClipCardBody 也是这个写法
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .overlay {
                    if let image = current?.image ?? ClipImages.glimpse(key) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        // 还没解出来，或 CloudKit 的图片资产还没下载下来：给一个占位块，不要留空洞
                        ZStack {
                            CopyoTheme.fill
                            Image(systemName: "photo")
                                .font(.title2)
                                .foregroundStyle(CopyoTheme.labelTertiary)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: CopyoTheme.Radius.inner, style: .continuous))
            if !dense {
                // 图还没到时这一行也占着高度，否则图一到卡片就长高一截，下面整列跟着跳
                Text(verbatim: (current?.info ?? ClipImages.info(key))?.label ?? " ")
                    .font(.caption)
                    .foregroundStyle(CopyoTheme.labelSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .task(id: TaskID(key: key, box: box, retry: current == nil ? ClipImages.retryToken : -1)) {
            if let current { loaded = current }
            guard current?.covers(box) != true, let request = ClipImages.Request(item),
                  let result = await ClipImages.thumbnail(for: request, box: box) else { return }
            loaded = result
        }
        .onDisappear { loaded = nil }
    }
}

/// 整张原图的取图壳：详情页与快速预览用。原图在后台解，这之前拿卡片的缩略图顶着；
/// `content` 拿到的第二个值是原图的尺寸，排版一律按它算，换上原图时版面不动。
struct OriginalClipImage<Content: View, Placeholder: View>: View {
    let item: ClipItem
    @ViewBuilder let content: (UIImage, CGSize) -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var original: Loaded?

    private struct Loaded {
        let key: String
        let image: UIImage
    }

    private struct TaskID: Equatable {
        let key: String
        let retry: Int
    }

    var body: some View {
        let key = ClipImages.key(for: item)
        let image = original?.key == key ? original?.image : nil
        let standIn = ClipImages.cached(key).flatMap { $0.isCropped ? nil : $0 }
        ZStack {
            // 两种图必须走同一个分支：分开写就是两个视图，原图换上来时正在放大的那一下会复位
            if let shown = image ?? standIn?.image, let size = image?.size ?? standIn?.info.size {
                content(shown, size)
            } else {
                placeholder()
            }
        }
        .task(id: TaskID(key: key, retry: image == nil ? ClipImages.retryToken : -1)) {
            guard image == nil, let request = ClipImages.Request(item),
                  let result = await ClipImages.original(for: request), !Task.isCancelled else { return }
            original = Loaded(key: key, image: result)
        }
    }
}

/// `1284 × 2778 · PNG`。尺寸通常在卡片上解缩略图时就有了；直接进详情页（系统搜索点进来）时现读一次
struct ClipImageInfoReader<Content: View>: View {
    let item: ClipItem
    @ViewBuilder let content: (String?) -> Content

    @State private var label: String?

    private struct TaskID: Equatable {
        let id: PersistentIdentifier
        /// 已经有尺寸时恒为 -1，不去听重试的信号
        let retry: Int
    }

    var body: some View {
        let known = ClipImages.info(ClipImages.key(for: item))?.label
        // 套一层 VStack：内容为空时直接挂在它上面的 `.task` 不会触发，尺寸就永远不来了
        VStack(spacing: 0) { content(known ?? label) }
            .task(id: TaskID(id: item.persistentModelID,
                             retry: known == nil && label == nil ? ClipImages.retryToken : -1)) {
                guard known == nil, let request = ClipImages.Request(item) else { return }
                label = await ClipImages.thumbnail(for: request, box: CGSize(width: 480, height: 480))?.info.label
            }
    }
}

import CopyoCore
import ImageIO
import Observation
import SwiftData
import UIKit

/// 图片条目的三种读法：卡片用的缩略图、详情页用的整张大图、交给别人的原始字节。
///
/// 三条都**不经过** `item.imageData`：在主上下文里读过一次，那份数据就一直挂在条目上、不再释放，
/// 历史一长、往下一滑，内存就只涨不落。这里每次用一个临时的 `ModelContext` 按标识符取行，
/// 读完连同 context 一起丢掉（与 Mac 版 `ThumbnailCache` 同一个办法）。
///
/// 卡片的 body 里只许调 `cached` / `glimpse` / `info` 这几个只查内存的接口，读盘与解码在后台做。
@MainActor
enum ClipImages {

    /// 一次读取要的全部信息。`ClipItem` 不能带出主线程，先在主线程上拆成这几个能跨线程的值
    struct Request: Sendable {
        let key: String
        let id: PersistentIdentifier
        let container: ModelContainer

        /// 条目刚删掉时已经不在任何 context 里，也就没什么可读的
        @MainActor
        init?(_ item: ClipItem) {
            guard item.kind == .image, let container = item.modelContext?.container else { return nil }
            key = ClipImages.key(for: item)
            id = item.persistentModelID
            self.container = container
        }
    }

    struct Info: Sendable, Equatable {
        /// 摆正之后的像素尺寸
        var size: CGSize
        var format: String

        /// `1284 × 2778 · PNG`
        var label: String { "\(Int(size.width)) × \(Int(size.height)) · \(format)" }
    }

    final class Thumbnail: Sendable {
        let key: String
        let image: UIImage
        let info: Info
        /// 按多大的框（像素）解的
        let box: CGSize
        /// 极长、极宽的图只留了中间一段，不能拿去顶替整张图
        let isCropped: Bool

        fileprivate init(key: String, image: UIImage, info: Info, box: CGSize, isCropped: Bool) {
            self.key = key
            self.image = image
            self.info = info
            self.box = box
            self.isCropped = isCropped
        }

        func covers(_ needed: CGSize) -> Bool {
            box.width * 1.1 >= needed.width && box.height * 1.1 >= needed.height
        }
    }

    // MARK: - 只查内存

    static func key(for item: ClipItem) -> String {
        if let hash = item.imageHash, !hash.isEmpty { return hash }
        return String(describing: item.persistentModelID)
    }

    static func cached(_ key: String) -> Thumbnail? { thumbnails.object(forKey: key as NSString) }

    /// 看过的图留下的一枚极小的底图。缩略图被挤出缓存、或进后台时被系统清掉之后，
    /// 滑回来先画它，不闪灰色占位块
    static func glimpse(_ key: String) -> UIImage? { glimpses[key] }

    static func info(_ key: String) -> Info? { infos[key] }

    /// 画着占位块的视图在 body 里读它。iCloud 上条目先到、图片后到时它会变，视图随之再取一次
    static var retryToken: Int { Signals.shared.retry }

    /// 试着读过、iCloud 还没下载下来的图。视图可以在 body 里读，图到了会跟着变
    static func isMissing(_ key: String) -> Bool { Signals.shared.missing.contains(key) }

    /// 数据在、但连图片头都读不出来的图。与 `isMissing` 一样，试着读过才知道。
    /// 头是好的、只是这里没解出来的（尺寸极大）不算：原文件照样能给出去
    static func isUnreadable(_ key: String) -> Bool { Signals.shared.unreadable.contains(key) }

    /// 分享、拖出去时取不到图，由 `AppModel` 接过去说一声
    static var onExportFailed: ((PersistentIdentifier) -> Void)?

    static func forget(_ key: String) {
        found(key)
        thumbnails.removeObject(forKey: key as NSString)
        glimpses[key] = nil
        infos[key] = nil
    }

    // MARK: - 缩略图

    /// `box` 是图片框的像素尺寸，图按「铺满这个框」解码。调用方被取消时返回 nil
    static func thumbnail(for request: Request, box: CGSize) async -> Thumbnail? {
        if let hit = cached(request.key), hit.covers(box) { return hit }
        guard !failedKeys.contains(request.key) else { return nil }
        observeRemoteChanges()
        let jobKey = "\(request.key)@\(Int(box.width))x\(Int(box.height))"
        let job = jobs[jobKey] ?? start(request, box: box, jobKey: jobKey)
        job.waiters += 1
        let result = await withTaskCancellationHandler {
            await job.task?.value ?? nil
        } onCancel: {
            Task { @MainActor in
                job.waiters -= 1
                // 没人要了、还没开跑的撤掉，让出排队位置；已经在解的让它解完
                guard job.waiters == 0, !job.operation.isExecuting, !job.operation.isFinished else { return }
                job.operation.cancel()
                if jobs[jobKey] === job { jobs[jobKey] = nil }
            }
        }
        return Task.isCancelled ? nil : result
    }

    // MARK: - 原图

    /// 整张大图，解码也在后台。不进缓存：详情页同时只有一张，跟着视图走就够了
    static func original(for request: Request) async -> UIImage? {
        observeRemoteChanges()
        let seq = remoteChangeSeq
        let (image, hasData, isReadable) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = readData(request.id, in: request.container) ?? Data()
                let image = UIImage(data: data)
                continuation.resume(returning: (image?.preparingForDisplay() ?? image, !data.isEmpty, image != nil || pixelSize(of: data) != nil))
            }
        }
        if image == nil { noteMissing(request.key, seq: seq) }
        // 数据在、只是解不开的，不算没下载完
        if hasData { found(request.key) }
        if hasData, !isReadable { noteUnreadable(request.key) }
        return image
    }

    /// 交给别人的 PNG：复制、拖拽、分享都用它。库里存的就是 PNG 时一字节不差；
    /// 早期版本留下的 JPEG / TIFF 转一份——给出去的类型和扩展名都写着 PNG，内容得对得上
    nonisolated static func exportPNG(_ id: PersistentIdentifier, in container: ModelContainer) -> Data? {
        readData(id, in: container).flatMap(png(from:))
    }

    nonisolated static func isPNG(_ data: Data) -> Bool { data.starts(with: [0x89, 0x50, 0x4E, 0x47]) }

    /// 在后台转 PNG，一次只转一张：4800 万像素的图解开就是两百多 MB，叠几张会被系统杀掉。
    /// 排队时已经被取消的（用户又点了别的）直接跳过
    actor Converter {
        static let shared = Converter()

        func png(from data: Data) -> Data? {
            guard !Task.isCancelled else { return nil }
            return autoreleasepool { ClipImages.png(from: data) }
        }
    }

    nonisolated static func png(from data: Data) -> Data? {
        guard !isPNG(data) else { return data }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              // 按原尺寸重画一遍，顺带把拍照方向摆正：PNG 里的方向标记多数 App 不认
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(width, height)
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// 库里存的原始字节，一字节不差
    nonisolated static func readData(_ id: PersistentIdentifier, in container: ModelContainer) -> Data? {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.imageData
    }

    // MARK: - 内部状态

    private static let thumbnails: NSCache<NSString, Thumbnail> = {
        let cache = NSCache<NSString, Thumbnail>()
        // 按解码后的字节数封顶。iPhone 双列里一张常见的横屏截图约 1.5MB，够留住前后好几屏
        cache.totalCostLimit = 72 * 1024 * 1024
        return cache
    }()
    /// 不用 NSCache：它在进后台时会被整个清空，而这一层正是为那一刻准备的。一枚约 3KB
    private static var glimpses: [String: UIImage] = [:]
    private static let glimpseLimit = 1500
    private static var infos: [String: Info] = [:]
    /// 数据在、但解不出来的，不再反复试
    private static var failedKeys: Set<String> = []

    private final class Job {
        let operation = BlockOperation()
        var task: Task<Thumbnail?, Never>?
        var waiters = 0
    }
    private static var jobs: [String: Job] = [:]

    private static let decodeQueue: OperationQueue = {
        let queue = OperationQueue()
        // 降采样也要先把整张图解开，一张 5K 截图约 59MB：同时解几张，峰值就叠几份
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private static func start(_ request: Request, box: CGSize, jobKey: String) -> Job {
        let job = Job()
        jobs[jobKey] = job
        let seq = remoteChangeSeq
        job.task = Task {
            let output = OutputBox()
            await withCheckedContinuation { continuation in
                job.operation.addExecutionBlock {
                    output.value = autoreleasepool { decode(request, box: box) }
                }
                // 撤掉的作业不会跑上面那段，但收尾照样会来
                job.operation.completionBlock = { continuation.resume() }
                decodeQueue.addOperation(job.operation)
            }
            if jobs[jobKey] === job { jobs[jobKey] = nil }
            guard let decoded = output.value else { return nil }
            return commit(decoded, key: request.key, seq: seq)
        }
        return job
    }

    private static func commit(_ decoded: Decoded, key: String, seq: Int) -> Thumbnail? {
        switch decoded {
        case .missing:
            noteMissing(key, seq: seq)
            return nil
        case .failed(let isReadable):
            found(key)
            failedKeys.insert(key)
            if !isReadable { noteUnreadable(key) }
            return nil
        case .image(let thumbnail, let glimpse, let cost):
            found(key)
            infos[key] = thumbnail.info
            if let glimpse {
                if glimpses.count >= glimpseLimit, let any = glimpses.keys.first { glimpses[any] = nil }
                glimpses[key] = glimpse
            }
            // 同一张图只留一份，留大的：双列与搜索单列来回切时，小框也用得上大图
            if let kept = cached(key), kept.covers(thumbnail.box) { return kept }
            thumbnails.setObject(thumbnail, forKey: key as NSString, cost: cost)
            return thumbnail
        }
    }

    // MARK: - iCloud 上图片后到

    @Observable
    @MainActor
    fileprivate final class Signals {
        static let shared = Signals()
        var retry = 0
        /// 与 `missingKeys` 不同，等到真的读出来才去掉：远端来了变更不等于来的就是这张图
        var missing: Set<String> = []
        var unreadable: Set<String> = []
    }

    private static func noteUnreadable(_ key: String) {
        if !Signals.shared.unreadable.contains(key) { Signals.shared.unreadable.insert(key) }
    }

    private static func found(_ key: String) {
        // 先看一眼再改：一改就惊动所有读过它的视图
        if Signals.shared.missing.contains(key) { Signals.shared.missing.remove(key) }
        if Signals.shared.unreadable.contains(key) { Signals.shared.unreadable.remove(key) }
    }

    private static var missingKeys: Set<String> = []
    private static var remoteChangeSeq = 0
    private static var remoteChangeObserver: NSObjectProtocol?

    /// 数据还没到的先记下，等远端变更来了统一再试。加载途中已经来过变更的不等下一次：
    /// 那条通知来时这一张还没登记，等下去可能就再也没有了
    private static func noteMissing(_ key: String, seq: Int) {
        if !Signals.shared.missing.contains(key) { Signals.shared.missing.insert(key) }
        if seq != remoteChangeSeq {
            Signals.shared.retry &+= 1
        } else {
            missingKeys.insert(key)
        }
    }

    private static func observeRemoteChanges() {
        guard remoteChangeObserver == nil else { return }
        remoteChangeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("NSPersistentStoreRemoteChangeNotification"), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                remoteChangeSeq &+= 1
                guard !missingKeys.isEmpty else { return }
                missingKeys.removeAll()
                Signals.shared.retry &+= 1
            }
        }
    }

    // MARK: - 后台线程上跑的部分

    private enum Decoded: Sendable {
        case image(Thumbnail, glimpse: UIImage?, cost: Int)
        /// 行不在，或 iCloud 的图片还没下载下来：可能晚到，允许再试
        case missing
        /// 没解出来。`isReadable` 是图片头好不好
        case failed(isReadable: Bool)
    }

    /// 只读图片头，不解码
    nonisolated private static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// 解码线程写、主线程在作业收尾之后读，两边不会同时碰
    private final class OutputBox: @unchecked Sendable {
        var value: Decoded?
    }

    nonisolated private static func decode(_ request: Request, box: CGSize) -> Decoded {
        guard let data = readData(request.id, in: request.container), !data.isEmpty else { return .missing }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return .failed(isReadable: false) }
        // 5–8 是转了 90° 的四种方向，摆正之后宽高互换
        let isRotated = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let size = isRotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        let fill = min(1, max(box.width / size.width, box.height / size.height))
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, (max(size.width, size.height) * fill).rounded(.up))
        ] as CFDictionary) else { return .failed(isReadable: true) }
        // 长截图铺满一个小框之后仍有上万像素高，屏幕上只看得到中间一段，就只留那一段
        var isCropped = false
        let limit = CGSize(width: box.width * 3, height: box.height * 3)
        if CGFloat(image.width) > limit.width || CGFloat(image.height) > limit.height,
           let middle = redraw(image, in: CGSize(width: min(CGFloat(image.width), limit.width),
                                                 height: min(CGFloat(image.height), limit.height)), scale: 1) {
            image = middle
            isCropped = true
        }
        let small = 32 / CGFloat(max(image.width, image.height))
        let glimpse = redraw(image, in: CGSize(width: max(1, CGFloat(image.width) * small),
                                               height: max(1, CGFloat(image.height) * small)), scale: small)
        let thumbnail = Thumbnail(key: request.key, image: UIImage(cgImage: image),
                                  info: Info(size: size, format: format(of: data)), box: box, isCropped: isCropped)
        return .image(thumbnail, glimpse: glimpse.map { UIImage(cgImage: $0) }, cost: image.bytesPerRow * image.height)
    }

    /// 按 `scale` 缩放后居中画进一张新位图，超出的裁掉。必须重画：直接 `cropping(to:)` 会一直拖着整张原图
    nonisolated private static func redraw(_ image: CGImage, in size: CGSize, scale: CGFloat) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let drawn = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(x: (CGFloat(context.width) - drawn.width) / 2,
                                       y: (CGFloat(context.height) - drawn.height) / 2,
                                       width: drawn.width, height: drawn.height))
        return context.makeImage()
    }

    /// 只看文件头：采集路径统一转 PNG，但 CloudKit 上还有 Mac 早期版本存的 JPEG / TIFF
    nonisolated private static func format(of data: Data) -> String {
        let prefix = [UInt8](data.prefix(4))
        if prefix.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "PNG" }
        if prefix.starts(with: [0xFF, 0xD8]) { return "JPEG" }
        if prefix.starts(with: [0x47, 0x49, 0x46]) { return "GIF" }
        if prefix.starts(with: [0x49, 0x49]) || prefix.starts(with: [0x4D, 0x4D]) { return "TIFF" }
        return "PNG"
    }
}

extension ClipItem {
    /// 交给别人的 PNG（见 `ClipImages.exportPNG`），用完即放。还没落盘的条目别的 context 看不到，只能从自己身上取
    @MainActor
    var exportedPNG: Data? {
        guard kind == .image else { return nil }
        if let request = ClipImages.Request(self),
           let data = ClipImages.exportPNG(request.id, in: request.container) { return data }
        return imageData.flatMap(ClipImages.png(from:))
    }
}

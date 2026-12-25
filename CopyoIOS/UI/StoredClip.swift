import CopyoCore
import SwiftData
import SwiftUI

/// 详情页与快速预览的外壳：条目还在库里才画内容，不在了就让调用方收起这一页。
///
/// 页面开着的时候，这一条可能被别的设备同步来的删除、清空历史或历史上限删掉。界面手上的对象不会自己
/// 变成 nil，再从它身上读富文本这类存在单独文件里的数据，SwiftData 会直接闪退。
struct StoredClip<Content: View>: View {
    let item: ClipItem
    /// 用户在这一页点了删除、正在返回：返回动画里接着画原来的内容，不闪成空白，也不必再收一次
    var isDeleting = false
    let onGone: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(AppModel.self) private var model
    @Query private var stored: [ClipItem]

    init(item: ClipItem,
         isDeleting: Bool = false,
         onGone: @escaping () -> Void,
         @ViewBuilder content: @escaping () -> Content) {
        self.item = item
        self.isDeleting = isDeleting
        self.onGone = onGone
        self.content = content
        let id = item.persistentModelID
        var descriptor = FetchDescriptor<ClipItem>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        _stored = Query(descriptor)
    }

    var body: some View {
        // 查不到时再用 `clip(with:)` 核对一次，它有整库兜底
        switch Result(catching: { try isDeleting || !stored.isEmpty || model.clip(with: item.persistentModelID) != nil }) {
        case .success(true):
            content()
        case .success(false):
            blank.onAppear {
                onGone()
                model.sayClipIsGone()
            }
        case .failure(let error):
            // 读不出来不等于没有了：先空着，复核完整个界面会重取，或者换成「打不开」那一页
            blank.checksLibrary(after: error)
        }
    }

    private var blank: some View { CopyoTheme.bgGrouped.ignoresSafeArea() }
}

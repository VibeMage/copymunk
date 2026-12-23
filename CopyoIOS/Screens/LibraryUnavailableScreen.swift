import SwiftUI

/// 库打不开时替掉整个应用界面的那一页。
///
/// 替掉整页而不只是历史页：这时底下是一个空的内存库，Pinboard 会显示「还没有」、
/// 新建的板和改动重启就没了，设置里的清空也清不到真正的历史。能点到的每一处都是假的。
struct LibraryUnavailableScreen: View {
    /// 重新开库，成功后根视图会换回正常界面。返回有没有打开
    let reopen: () -> Bool

    @Environment(AppModel.self) private var model
    @State private var confirmsStartOver = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                EmptyState(symbol: "exclamationmark.triangle",
                           title: String(localized: "Can't open your history"),
                           message: String(localized: "New clips won't be saved until this is fixed."),
                           actionTitle: String(localized: "Try Again"),
                           action: retry,
                           secondaryTitle: model.brokenStoreURL == nil ? nil : String(localized: "Back Up and Start Over"),
                           secondaryAction: { confirmsStartOver = true })
                .padding(.vertical, 40)
                // 是**最少**一屏高，不是正好一屏：辅助功能字号下装不下，压成一屏文字会被截断
                .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        // 这一页没有导航栏，不裁的话滚上去的文字会和状态栏的时钟叠在一起
        .clipped()
        .background(CopyoTheme.bgGrouped)
        .alert(String(localized: "Start over with an empty history?"), isPresented: $confirmsStartOver) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Back Up and Start Over")) { startOver() }
        } message: {
            Text(String(localized: "The history that won't open is moved to a backup on this device. Nothing is deleted."))
        }
    }

    private func retry() {
        guard !reopen() else { return }
        warn(String(localized: "Still can't open your history"))
    }

    private func startOver() {
        // 确认框开着的时候可能已经自己恢复了（比如切出去再回来），那就不要再移
        guard !reopen() else { return }
        guard model.setAsideBrokenStore() else {
            warn(String(localized: "Couldn't make the backup. Nothing was changed."))
            return
        }
        if !reopen() { warn(String(localized: "Still can't open your history")) }
    }

    private func warn(_ text: String) {
        model.toast.show(text, symbol: "exclamationmark.triangle.fill", kind: .warning)
    }
}

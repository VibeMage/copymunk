import CopyoCore
import SwiftUI

/// 库打不开时替掉整个应用界面的那一页。
///
/// 替掉整页而不只是历史页：这时底下是一个空的内存库，Pinboard 会显示「还没有」、
/// 新建的板和改动重启就没了，设置里的清空也清不到真正的历史。能点到的每一处都是假的。
struct LibraryUnavailableScreen: View {
    /// 重新开库，成功后根视图会换回正常界面。返回有没有打开。条目多时逐条检查要好几秒，所以是异步的
    let reopen: () async -> Bool
    /// 旧库已经移走，在原处开一份新的
    let openNew: () -> Bool

    @Environment(AppModel.self) private var model
    @State private var confirmsStartOver = false
    @State private var showsLeftInBackup = false
    @State private var isReopening = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                EmptyState(symbol: "exclamationmark.triangle",
                           title: String(localized: "Can't open your history"),
                           message: message,
                           actionTitle: String(localized: "Try Again"),
                           action: { Task { await retry() } },
                           secondaryTitle: model.brokenStoreURL == nil || model.isStorageFull ? nil : String(localized: "Back Up and Start Over"),
                           secondaryAction: { confirmsStartOver = true })
                .padding(.vertical, 40)
                .disabled(isReopening)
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
            Button(String(localized: "Back Up and Start Over")) { Task { await startOver() } }
        } message: {
            Text(String(localized: "The history that won't open is moved to a backup on this device. Nothing is deleted."))
        }
        .alert(String(localized: "Couldn't start over"), isPresented: $showsLeftInBackup) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(String(localized: "Your old history was moved to a backup on this device and couldn't be moved back. It hasn't been deleted."))
        }
    }

    /// 两种原因都要说清楚：修好之前，新复制的东西存不进来
    private var message: String {
        let notSaving = String(localized: "New clips won't be saved until this is fixed.")
        guard model.isStorageFull else { return notSaving }
        return [String(localized: "This device is out of storage. Free up some space, then try again."), notSaving].joinedSentences()
    }

    private func tryReopening() async -> Bool {
        isReopening = true
        defer { isReopening = false }
        return await reopen()
    }

    private func retry() async {
        guard await !tryReopening() else { return }
        warn(String(localized: "Still can't open your history"))
    }

    private func startOver() async {
        // 确认框开着的时候可能已经自己恢复了（比如切出去再回来），那就不要再换。
        // 也可能这时才发现是空间不足：页面会改口，同样不能换
        guard await !tryReopening(), !model.isStorageFull, let url = model.brokenStoreURL else { return }
        do {
            try CopyoStore.startOver(at: url) {
                if !openNew() { throw CocoaError(.fileReadUnknown) }
            }
        } catch CopyoStore.StartOverError.leftInBackup {
            // 旧历史不在原处了，一闪而过的提示不够
            showsLeftInBackup = true
        } catch {
            // 旧历史还在原处。新库建不出来多半是空间不足，让页面跟着改口
            model.isStorageFull = CopyoStore.isStorageFull(at: url)
            warn(String(localized: "Couldn't make the backup. Nothing was changed."))
        }
    }

    private func warn(_ text: String) {
        model.toast.show(text, symbol: "exclamationmark.triangle.fill", kind: .warning, long: true)
    }
}

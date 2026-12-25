import SwiftUI

extension View {
    /// 挂在带 `@Query` 的界面上，把它的 `fetchError` 交进来，见 `AppModel.libraryReadFailed`
    func checksLibrary(after error: Error?) -> some View {
        modifier(LibraryReadCheck(error: error))
    }
}

private struct LibraryReadCheck: ViewModifier {
    let error: Error?
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.onChange(of: error != nil, initial: true) {
            // 不用 `.task`：复核途中换了页面也要做完
            if let error { Task { await model.libraryReadFailed(error) } }
        }
    }
}

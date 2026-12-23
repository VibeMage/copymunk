import AppKit

extension NSAlert {
    /// 会删东西、会退出重启的确认框一律这样按键：Esc 等于「取消 / 以后再说」，回车什么都不做。
    ///
    /// NSAlert 默认把先加进去的那个按钮（这里是动手的那个）绑在回车上，随手一敲就执行了。
    /// 也不能把回车挪给「取消」：一个按钮只有一个快捷键，给了回车，Esc 就没反应了。
    /// - Parameter index: 「取消」是第几个加进去的
    func requireClick(cancelAt index: Int = 1) {
        for (i, button) in buttons.enumerated() {
            button.keyEquivalent = i == index ? "\u{1b}" : ""
        }
    }
}

extension Array where Element == String {
    /// 几句各自翻译好的话接成一段。中文和日文的句号自带空隙，句间再加空格就多了
    func joinedSentences() -> String {
        let language = Bundle.main.preferredLocalizations.first ?? ""
        return joined(separator: ["zh", "ja"].contains { language.hasPrefix($0) } ? "" : " ")
    }
}

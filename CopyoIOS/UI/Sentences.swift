import Foundation

extension [String] {
    /// 几句完整的话接成一段。中文和日文的句号自带空隙，句间再加空格就多了（与 Mac 版同一条规则）
    func joinedSentences() -> String {
        let language = Bundle.main.preferredLocalizations.first ?? ""
        return joined(separator: ["zh", "ja"].contains { language.hasPrefix($0) } ? "" : " ")
    }
}

import Foundation

/// 只放在内存里的设置。测试用真的 `UserDefaults(suiteName:)`，每跑一次都会在 `~/Library/Preferences`
/// 留下一个空文件：`removePersistentDomain` 只清内容，删文件又赶不上系统晚写的那一次
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

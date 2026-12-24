import Foundation

/// 文件夹同步里这台设备见过哪些条目：从别的设备的快照里读到过的，和自己导出过的。
/// 见过的不再导入，所以在本机删掉的不会从别的设备回来。
///
/// 光比时间不够。对方每写一份快照，游标就跟到它的导出时间，比游标早的不看，于是有两种情况出错：
/// - 自己刚导出就删掉的内容，对方带着原来的时间写回来，正好比游标晚，又被导入一遍；
/// - 对方的时钟快了又调回来，之后复制的内容全都比游标早，永远进不来。
///
/// 所以比游标早、又没见过的也要导入。前提是说得准「没见过」：对方以前的快照完整看过，
/// 它也不是因为快照只装得下 500 条而一直没露面的旧内容。
public struct FolderSyncRecord: Equatable {
    /// 见过的条目 → 它的复制时间
    private var known: [String: Double] = [:]
    /// 每台设备：不早于这个时间的都见过。没有值 = 还没完整看过它的快照（刚从旧版升级）
    private var completeSince: [String: Double] = [:]
    /// 记录太多时丢掉了最旧的一批，不早于这个时间的还全
    private var trimmedBefore = 0.0

    /// 一台设备的快照最多装 500 条，各台的内容大多相同，这么多够用
    static let capacity = 3000
    /// 快照最多装这么多条，装满了说明可能还有更旧的没露面
    public static let snapshotLimit = 500
    /// 正在复制的几条要等下一轮才写进快照，占着名额，所以差几条也算装满
    static let nearlyFull = snapshotLimit - 50

    public init() {}

    /// 要不要导入这一条
    /// - Parameter cursor: 上次读到的这台设备的导出时间，没读过是 nil
    public func isNew(identity: String, createdAt: Date, from device: String, cursor: Double?) -> Bool {
        guard known[Self.key(identity, createdAt)] == nil else { return false }
        let time = createdAt.timeIntervalSince1970
        guard let cursor, time < cursor else { return true }
        guard let since = completeSince[device] else { return false }
        return time >= max(since, trimmedBefore)
    }

    public mutating func note(identity: String, createdAt: Date) {
        known[Self.key(identity, createdAt)] = createdAt.timeIntervalSince1970
    }

    /// 看完了一台设备的一份快照。`createdAt` 是里面全部条目的时间
    public mutating func finish(_ device: String, createdAt: [Date]) {
        completeSince[device] = createdAt.count < Self.nearlyFull ? 0 : createdAt.min()?.timeIntervalSince1970 ?? 0
    }

    /// 只留最近的 `capacity` 条。存盘前调用
    public mutating func trim() {
        guard known.count > Self.capacity else { return }
        let dropped = known.values.sorted(by: >)[Self.capacity]
        known = known.filter { $0.value > dropped }
        // 时间只到秒，丢掉的那一秒里可能还有别的
        trimmedBefore = max(trimmedBefore, dropped.rounded(.down) + 1)
    }

    /// 带上时间：重新复制同一内容会更新时间，那算新的一条。快照里的时间只到秒，自己库里的更细，都取整到秒。
    /// 内容指纹只留开头 8 位，有时间一起比已经足够，也不在设置里留下已删内容的完整指纹
    private static func key(_ identity: String, _ createdAt: Date) -> String {
        "\(identity.prefix(10))@\(Int(createdAt.timeIntervalSince1970.rounded(.down)))"
    }

    // MARK: - 存取

    public init(stored: [String: Any]?) {
        known = stored?["known"] as? [String: Double] ?? [:]
        completeSince = stored?["completeSince"] as? [String: Double] ?? [:]
        trimmedBefore = stored?["trimmedBefore"] as? Double ?? 0
    }

    public var stored: [String: Any] {
        ["known": known, "completeSince": completeSince, "trimmedBefore": trimmedBefore]
    }
}

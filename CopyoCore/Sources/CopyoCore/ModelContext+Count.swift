import Foundation
import SwiftData

public extension ModelContext {

    /// 符合条件的有几条。库读不出来时（磁盘一点不剩、文件坏了）`fetchCount` 不一定抛错，有时返回 `Int.max`：
    /// 拿去加减会溢出闪退，拿去显示是一个极大的数，拿去比较又像是有很多条。这里一律当成读不出来。
    func count<Model: PersistentModel>(_ descriptor: FetchDescriptor<Model>) throws -> Int {
        let count = try fetchCount(descriptor)
        guard count < .max else { throw CocoaError(.fileReadUnknown) }
        return count
    }
}

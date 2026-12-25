import Foundation

/// iCloud 同步现在有没有出错，Mac 和 iPhone 共用。
///
/// 系统每做完一次准备、导入、导出就报一次成败。按「库 + 哪一种」各记最近一次失败，同一种成功了才清掉：
/// 导出成功不该抹掉一个还没恢复的导入故障。只记在内存里，重开后由下一次传输重新得出
public struct CloudSyncFaults {
    /// 出了什么问题。排在前面的先说
    public enum Kind: Int, Comparable, Sendable {
        /// 用户的 iCloud 空间满了，腾出来之前什么都传不上去
        case storageFull
        /// 有内容没传成
        case incomplete
        /// 没网、iCloud 忙、账号暂时用不了：过一会儿自己会好
        case temporary

        public static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Fault {
        public let kind: Kind
        /// 系统给的原话
        public let error: Error?
    }

    private var faults: [String: Fault] = [:]

    public init() {}

    public var isEmpty: Bool { faults.isEmpty }

    /// 该说哪一个。空间满时别的失败多半也是它引起的，先说它
    public var worst: Fault? {
        faults.min { ($0.value.kind, $0.key) < ($1.value.kind, $1.key) }?.value
    }

    /// 按键名排第一的那个，不分轻重
    public var first: Fault? { faults.min { $0.key < $1.key }?.value }

    /// 一次准备、导入或导出结束了
    /// - Parameter type: `NSPersistentCloudKitContainer.EventType` 的原始值
    public mutating func finished(store: String, type: Int, succeeded: Bool, error: Error?) {
        if !succeeded, Self.isPutOff(error) { return }
        faults["\(store)|\(type)"] = succeeded ? nil : Fault(kind: Self.kind(of: error), error: error)
    }

    // MARK: - 分辨原因

    /// 系统自己把这一次推迟或者并进了另一次，之后还会做：不算失败，也不算成功。
    /// 里面另外带着 iCloud 或网络的错误的，还是失败
    static func isPutOff(_ error: Error?) -> Bool {
        guard let error = error as NSError?, error.domain == NSCocoaErrorDomain, [134_417, 134_419].contains(error.code) else { return false }
        return !hasTransferError(in: error, depth: 0)
    }

    /// 「空间已满」常常裹在别的错误里面：一次传很多条时，最外层只说「部分失败」，每一条各自的原因在里面；
    /// Core Data 也可能再包一层。所以把里面的全部翻出来看
    public static func kind(of error: Error?) -> Kind {
        guard let error else { return .incomplete }
        let codes = cloudKitCodes(in: error as NSError, depth: 0)
        if codes.contains(quotaExceeded) { return .storageFull }
        // 「部分失败」和「同一批里别的出错了」只是转述，看真正的原因
        let causes = codes.subtracting([partialFailure, batchRequestFailed])
        let isNetwork = (error as NSError).domain == NSURLErrorDomain
        return isNetwork || !causes.isEmpty && causes.isSubset(of: passing) ? .temporary : .incomplete
    }

    // 只用数字不引入 CloudKit：键盘扩展也链接这个包，它的内存很紧
    private static let cloudKitDomain = "CKErrorDomain"
    private static let partialFailure = 2, batchRequestFailed = 22, quotaExceeded = 25
    /// networkUnavailable、networkFailure、serviceUnavailable、requestRateLimited、notAuthenticated、
    /// operationCancelled、zoneBusy、serverResponseLost、accountTemporarilyUnavailable
    private static let passing: Set<Int> = [3, 4, 6, 7, 9, 20, 23, 34, 36]

    private static func hasTransferError(in error: NSError, depth: Int) -> Bool {
        depth < 8 && ([cloudKitDomain, NSURLErrorDomain].contains(error.domain) || inner(of: error).contains { hasTransferError(in: $0, depth: depth + 1) })
    }

    private static func cloudKitCodes(in error: NSError, depth: Int) -> Set<Int> {
        guard depth < 8 else { return [] }
        return inner(of: error).reduce(into: error.domain == cloudKitDomain ? [error.code] : []) {
            $0.formUnion(cloudKitCodes(in: $1, depth: depth + 1))
        }
    }

    private static func inner(of error: NSError) -> [NSError] {
        error.userInfo.values.flatMap { value -> [NSError] in
            switch value {
            case let one as NSError: [one]
            case let many as [NSError]: many
            case let items as [AnyHashable: NSError]: Array(items.values)
            default: []
            }
        }
    }
}

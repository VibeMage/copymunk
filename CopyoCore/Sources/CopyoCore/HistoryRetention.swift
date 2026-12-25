import Foundation

/// 「这台设备该把历史裁到多少条」的唯一规则。主应用、分享扩展、App Intent 都走这里，
/// 各写一份必然会走形——而走形的表现是用户的历史成批消失，找不回来。
///
/// 纯函数，不碰 UserDefaults：怎么读那两个值是调用方的事（见 `CopyoAppGroup.historyLimit(in:)`）。
public enum HistoryRetention {
    /// 0 = 不限，与设置里存的值同一口径
    public static let unlimited = 0
    /// 从没同步过、也没选过上限时用的值
    public static let defaultLimit = 500

    /// - Parameters:
    ///   - chosen: 用户在这台设备上**主动选过**的上限；没选过必须传 nil，不能拿默认值冒充
    ///   - everMirrored: 这份库有没有挂上过 iCloud；nil = 还不知道
    ///
    /// 没选过、又挂上过 iCloud 时不裁：这台设备从没被告知要删东西，而它的删除会同步到别的设备——
    /// Mac 上限调到 1000 的人，手机存一条就把整份历史裁到了 500。关掉同步也一样不裁：
    /// 开关要重开应用才真的停，在那之前删除照样传出去。
    ///
    /// **不知道也不裁。** 升级之后可能是分享扩展先跑、主应用还没启动过，那时标记还没写下。
    /// 多留几条事后随时能清，删掉的找不回来。
    public static func limit(chosen: Int?, everMirrored: Bool?) -> Int {
        if let chosen { return max(unlimited, chosen) }
        return everMirrored == false ? defaultLimit : unlimited
    }

    /// 用户选了一个上限，要不要先问一声。
    ///
    /// 会删到这台设备上的东西一定问。除此之外，这里的删除会传到别的设备时，改小也要问：iCloud 的旧内容
    /// 可能还在下载，这时数出来一条都不用删，等它们进来，下一次保存就按这个上限删，其他设备上的也一起没了。
    /// 下没下载完没有可靠的办法知道，系统只说「这一批传完了」，所以一律当作还没完。
    ///
    /// - Parameters:
    ///   - current: 现在**实际生效**的上限。没选过、又同步过的是「不限」，这时选哪一档都是改小
    ///   - clipsToDelete: 按新上限现在就该删掉几条
    public static func asksBeforeChanging(to limit: Int, from current: Int, clipsToDelete: Int,
                                          deletionsReachOtherDevices: Bool) -> Bool {
        guard limit > unlimited else { return false }
        if clipsToDelete > 0 { return true }
        return deletionsReachOtherDevices && (current <= unlimited || limit < current)
    }

    /// 主应用每次启动、**建库之前**算一次，把「挂没挂上过 iCloud」落定。true 一旦写下就不再变回去。
    ///
    /// - Parameters:
    ///   - recorded: 上次记下的值
    ///   - mountsCloudKit: 这次启动要不要挂 iCloud。看的是「要挂」而不是「挂成了」：没登录、
    ///     没网时容器照样建得出来，云端那份也照样存在
    ///   - hasEntitlement: 这份构建有没有 iCloud 权限
    ///   - storeExists: 库文件在这次启动之前就有了
    ///
    /// 没有记录、库却已经在了 = 从没有这个标记的旧版升级上来。旧版第一次启动时同步默认是开的，
    /// 而且先建库、后出引导，所以有权限的构建一定挂上过一次，哪怕用户在引导里就关掉了同步。
    public static func everMirrored(recorded: Bool?,
                                    mountsCloudKit: Bool,
                                    hasEntitlement: Bool,
                                    storeExists: Bool) -> Bool {
        if recorded == true || mountsCloudKit { return true }
        if let recorded { return recorded }
        return hasEntitlement && storeExists
    }
}

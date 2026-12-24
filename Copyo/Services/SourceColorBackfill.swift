import AppKit
import CopyoCore
import SwiftData

/// 来源色后补。第一次从某个 App 复制时，取图标、采样要一会儿：内容先存下，颜色算出来再补写进那一条。
///
/// 补的时候按内容找，不攥着当时那个对象：它可能已经被删掉、因为又复制了一次而提到最前、或者被固定。
/// 认的是「这个 App 的、还没有颜色的、不早于开始等的那一刻的」，只写颜色这一个字段。
/// 还没补上就退出的，下次启动接着补。
@MainActor
enum SourceColorBackfill {
    /// bundle ID → 从什么时候起的条目在等颜色
    private static let key = "sourceColorPending"
    /// 正在补的，和这次启动里从什么时候开始补的
    private static var running: [String: TimeInterval] = [:]
    /// 这次启动里补过的：⌘Z 找回一条当时还没有颜色的，照这个再补
    private static var finished: [String: (since: Date, hex: String?)] = [:]

    private static var pending: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue, forKey: key) }
    }

    /// 最早一条在等颜色的条目不会早于这一刻，没有在等的就是 nil。
    /// 文件夹同步只发到这之前：别的 Mac 收过一次就不会再看，先发出去的那份永远没有颜色。
    /// 但最多等 `syncPatience`：颜色可能一直补不上（图标读不出来、磁盘一直满），不能让新内容跟着一直发不出去
    static var earliestPending: Date? {
        // 从开始补的那一刻算，不从复制那一刻算：没补完就退出、隔一阵再打开的，也要给它时间
        let oldest = ProcessInfo.processInfo.systemUptime - syncPatience
        return pending.filter { running[$0.key].map { $0 > oldest } ?? false }.values.min().map(Date.init(timeIntervalSinceReferenceDate:))
    }
    private static let syncPatience: TimeInterval = 60

    /// 新条目的颜色。算过的直接给；没算过的先给 nil，算完自己补上。
    /// - Parameters:
    ///   - createdAt: 这一条的复制时间
    ///   - appURL: 正在运行的来源 App 的位置。那一刻它就在前台，位置是确定的，不必查 LaunchServices
    static func color(forBundleID bundleID: String?, copiedAt createdAt: Date, appURL: URL?, history: HistoryStore) -> String? {
        guard let bundleID else { return nil }
        if let known = AppIconProvider.cachedHeaderColor(forBundleID: bundleID) { return known?.srgbHexString }
        if pending[bundleID] == nil { pending[bundleID] = createdAt.timeIntervalSinceReferenceDate }
        run(bundleID, appURL: appURL, history: history)
        return nil
    }

    /// 上次退出时还没补完的
    static func resume(history: HistoryStore) {
        for bundleID in pending.keys { run(bundleID, appURL: nil, history: history) }
    }

    /// 撤销找回来的一条，删掉的时候可能还在等颜色
    static func color(forRestored clip: DeletedClip) -> String? {
        if let color = clip.sourceColorHex { return color }
        guard let bundleID = clip.sourceAppBundleID, let done = finished[bundleID], clip.createdAt >= done.since else { return nil }
        return done.hex
    }

    private static func run(_ bundleID: String, appURL: URL?, history: HistoryStore) {
        guard running[bundleID] == nil else { return }
        running[bundleID] = ProcessInfo.processInfo.systemUptime
        Task {
            let hex = await AppIconProvider.headerColor(forBundleID: bundleID, appURL: appURL)?.srgbHexString
            defer { running[bundleID] = nil }
            guard let since = pending[bundleID].map(Date.init(timeIntervalSinceReferenceDate:)) else { return }
            // 算不出颜色的照旧存空值
            if let hex {
                finished[bundleID] = (since, hex)
                // 没存成（多半是磁盘满了）过一会儿再补；这期间退出的，记录还在，下次启动接着补
                while !history.fillColor(hex, forBundleID: bundleID, since: since) {
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            pending[bundleID] = nil
        }
    }
}

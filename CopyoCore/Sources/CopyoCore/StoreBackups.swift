import Foundation

/// `setAsideStore` 留下的备份：找出来、删掉。备份里是整份旧历史，「删除所有数据」不能漏掉它们。
public extension CopyoStore {

    /// 某份库留下的全部备份文件夹，按名字排序。
    ///
    /// 宁可漏认也不能错认，这些接下来是要删的：名字必须一字不差是 `setAsideStore` 起的那种
    /// （`Copyo Backup 2026-12-23 221010`，撞名时后面再跟序号），日期得是真的，
    /// 里面还得有库文件。用户自己放在旁边的 `Copyo Backup of my notes` 之类一律不算，指向别处的替身也不算。
    static func backups(ofStoreAt url: URL, fileManager: FileManager = .default) throws -> [URL] {
        let directory = url.deletingLastPathComponent()
        let parent = directory.deletingLastPathComponent()
        let prefix = "\(directory.lastPathComponent) Backup "
        return try fileManager.contentsOfDirectory(atPath: parent.path)
            .filter { $0.hasPrefix(prefix) && isBackupStamp(String($0.dropFirst(prefix.count))) }
            .sorted()
            .map { parent.appendingPathComponent($0, isDirectory: true) }
            .filter { backup in
                let type = try? fileManager.attributesOfItem(atPath: backup.path)[.type] as? FileAttributeType
                return type == .typeDirectory
                    && fileManager.fileExists(atPath: backup.appendingPathComponent(url.lastPathComponent).path)
            }
    }

    /// 删掉一个备份里的历史。只删库自己的那几样：备份是整个文件夹移过去的，用户手工放在里面的
    /// `Copyo.store.backup` 之类也跟着过去了，不归我们删。还剩这样的文件就把文件夹留着；库文件没了，
    /// `backups` 也不再认它。访达自己放的 `.DS_Store` 不算。
    ///
    /// 库文件最后删：`backups` 靠它认，中途有一样删不掉的话，剩下的下次还认得出来。
    static func removeBackup(at backup: URL, fileManager: FileManager = .default) throws {
        let present = Set(try fileManager.contentsOfDirectory(atPath: backup.path))
        let ours = fileNames(ofStoreNamed: storeName)
        for name in ours.reversed() where present.contains(name) {
            try fileManager.removeItem(at: backup.appendingPathComponent(name))
        }
        if present.subtracting(ours).subtracting([".DS_Store"]).isEmpty {
            try fileManager.removeItem(at: backup)
        }
    }

    /// `2026-12-23 221010` 或 `2026-12-23 221010 2`
    private static func isBackupStamp(_ text: String) -> Bool {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return false }
        if parts.count == 3 {
            guard let suffix = Int(parts[2]), suffix >= 2, String(suffix) == parts[2] else { return false }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // 这里只确认日期是真的，不关心是哪一刻。用本机时区的话，起名之后换过时区，
        // 那个钟点又正好被当地的夏令时跳过，就会认不出来
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        // 换算回去要一模一样：解析本身很宽松，少写一位、前后带别的字符都可能放过
        let stamp = parts[0] + " " + parts[1]
        return formatter.date(from: stamp).map(formatter.string(from:)) == stamp
    }
}

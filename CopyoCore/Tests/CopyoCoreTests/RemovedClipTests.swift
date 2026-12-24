import Foundation
import SwiftData
import XCTest
@testable import CopyoCore

/// 撤销删除：找回来的必须和删掉的一样，而且不会马上又被历史上限清掉
final class RemovedClipTests: XCTestCase {
    private var directory: URL!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("RemovedClipTests-\(UUID().uuidString)")
        container = try CopyoStore.makeContainer(url: CopyoStore.storeURL(in: directory), cloudKit: false)
        context = ModelContext(container)
        context.autosaveEnabled = false
    }

    override func tearDown() {
        context = nil
        container = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// 库里的每个字段都要一样。字段数从模型里取，以后加了字段而 `RemovedClip` 没跟上，这里会失败
    func testRestoresEveryField() throws {
        let board = Pinboard(name: "Board", sortIndex: 0)
        context.insert(board)
        let image = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let rtf = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let item = ClipItem(kind: .image, plainText: "héllo 👋", rtfData: rtf, imageData: image,
                            filePaths: ["/a/b.txt", "/c"], sourceAppBundleID: "com.example",
                            sourceAppName: "Example", sourceColorHex: "#102030")
        item.createdAt = Date(timeIntervalSince1970: 1_700_000_000.123)
        item.imageHash = "ABC"
        item.charCount = 42
        item.pinboard = board
        context.insert(item)
        try context.save()
        let before = try row("héllo 👋")

        let removed = RemovedClip(item)
        context.delete(item)
        try context.save()
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<ClipItem>()), 0)
        try RemovedClip.restore([removed], into: context)

        let after = try row("héllo 👋")
        XCTAssertEqual(before.count, clipFieldCount)
        XCTAssertEqual(after, before)
    }

    func testReturnsToHistoryWhenItsPinboardIsGone() throws {
        let board = Pinboard(name: "Board", sortIndex: 0)
        context.insert(board)
        let item = add("pinned", at: 1)
        item.pinboard = board
        try context.save()
        let removed = RemovedClip(item)
        context.delete(item)
        try context.save()
        context.delete(board)
        try context.save()

        let restored = try RemovedClip.restore([removed], into: context)
        XCTAssertNil(restored[0].pinboard)
        XCTAssertEqual(restored[0].createdAt, Date(timeIntervalSince1970: 1))
    }

    func testClipThatNeverFullyDownloadedCannotBeRestored() {
        XCTAssertFalse(RemovedClip(ClipItem(kind: .richText, plainText: "a")).isRestorable)
        XCTAssertFalse(RemovedClip(ClipItem(kind: .richText, plainText: "a", rtfData: Data())).isRestorable)
        XCTAssertTrue(RemovedClip(ClipItem(kind: .richText, plainText: "a", rtfData: Data([1]))).isRestorable)
        XCTAssertFalse(RemovedClip(ClipItem(kind: .image)).isRestorable)
        XCTAssertFalse(RemovedClip(ClipItem(kind: .image, imageData: Data())).isRestorable)
        XCTAssertTrue(RemovedClip(ClipItem(kind: .image, imageData: Data([1]))).isRestorable)
        XCTAssertTrue(RemovedClip(ClipItem(kind: .text, plainText: "a")).isRestorable)
    }

    /// 留的总大小有上限，先放掉最早删的；最后删的那条再大也留着
    func testKeepsOnlyTheLatestClipsWithinTheByteLimit() throws {
        let clips = [30, 40, 50].map { RemovedClip(ClipItem(kind: .image, imageData: Data(count: $0))) }
        XCTAssertEqual(RemovedClip.latest(clips, within: 120).count, 3)
        XCTAssertEqual(RemovedClip.latest(clips, within: 119).count, 2)
        XCTAssertEqual(RemovedClip.latest(clips, within: 10).count, 1)
        XCTAssertEqual(RemovedClip.latest([], within: 10).count, 0)
        let restored = try RemovedClip.restore(RemovedClip.latest(clips, within: 119), into: context)
        XCTAssertEqual(restored.map { $0.imageData?.count }, [40, 50])
    }

    /// 历史满着，找回来的那条比谁都旧：接着再存，也要等新增满一轮才轮到它
    func testRestoredClipSurvivesTheHistoryLimit() throws {
        for second in 10..<13 { add("clip \(second)", at: Double(second)) }
        let old = add("old", at: 1)
        try context.save()
        let removed = RemovedClip(old)
        context.delete(old)
        try context.save()
        let item = try RemovedClip.restore([removed], into: context)[0]

        // 标识符要存进 UserDefaults 再读回来，编码一圈之后仍然得认得出
        let id = try JSONDecoder().decode(PersistentIdentifier.self, from: JSONEncoder().encode(item.persistentModelID))
        let restored = [RestoredClip(id: id, date: Date(timeIntervalSince1970: 20))]
        XCTAssertEqual(try ClipSaver.overflowCount(forLimit: 3, restored: restored, in: context), 0)
        XCTAssertEqual(try ClipSaver.enforceHistoryLimit(3, restored: restored, in: context).count, 0)
        // 没有这份记录就会被清掉
        XCTAssertEqual(try ClipSaver.overflowCount(forLimit: 3, in: context), 1)

        for second in 21..<24 { add("clip \(second)", at: Double(second)) }
        try context.save()
        XCTAssertEqual(try ClipSaver.overflowCount(forLimit: 3, restored: restored, in: context), 4)
        try ClipSaver.enforceHistoryLimit(3, restored: restored, in: context)
        XCTAssertEqual(try texts(), ["clip 23", "clip 22", "clip 21"])
    }

    // MARK: - 工具

    /// `ClipItem` 现在有几个字段（含关系）
    private var clipFieldCount: Int {
        let entity = Schema([ClipItem.self, Pinboard.self]).entitiesByName["ClipItem"]
        return (entity?.attributes.count ?? 0) + (entity?.relationships.count ?? 0)
    }

    @discardableResult
    private func add(_ text: String, at seconds: Double) -> ClipItem {
        let item = ClipItem(kind: .text, plainText: text)
        item.createdAt = Date(timeIntervalSince1970: seconds)
        context.insert(item)
        return item
    }

    private func texts() throws -> [String?] {
        try ModelContext(container)
            .fetch(FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))
            .map(\.plainText)
    }

    /// 从另一个 context 读，比的是真正存进库里的
    private func row(_ text: String) throws -> [String: String] {
        let reader = ModelContext(container)
        let item = try XCTUnwrap(reader.fetch(FetchDescriptor<ClipItem>()).first { $0.plainText == text })
        return [
            "createdAt": "\(item.createdAt.timeIntervalSinceReferenceDate)",
            "kindRaw": item.kindRaw,
            "plainText": item.plainText ?? "-",
            "rtfData": item.rtfData.map(ContentHash.sha256) ?? "-",
            "imageData": item.imageData.map(ContentHash.sha256) ?? "-",
            "imageHash": item.imageHash ?? "-",
            "filePaths": item.filePaths.joined(separator: "|"),
            "sourceAppBundleID": item.sourceAppBundleID ?? "-",
            "sourceAppName": item.sourceAppName ?? "-",
            "sourceColorHex": item.sourceColorHex ?? "-",
            "charCount": "\(item.charCount)",
            "pinboard": item.pinboard?.name ?? "-",
        ]
    }
}

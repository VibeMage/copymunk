import SwiftData
import XCTest
@testable import CopyoCore

/// 「删除所有数据」之后重启时的清库：同一次最多清一次，记录清不掉也一样。
final class StoreScrubTests: XCTestCase {

    private var root: URL!
    private var store: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("copyo-\(UUID().uuidString)")
        store = try CopyoStore.storeURL(in: root)
    }

    override func tearDown() {
        chflags(store.path, 0)
        try? FileManager.default.removeItem(at: root)
    }

    private func save(_ texts: String...) throws { try save(texts) }

    private func save(_ texts: [String]) throws {
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            for text in texts { _ = try ClipSaver.save(text: text, source: .local, historyLimit: nil, in: context) }
        }
    }

    private func deleteEverything() throws {
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            try context.fetch(FetchDescriptor<ClipItem>()).forEach(context.delete)
            try context.save()
        }
    }

    private func texts() throws -> [String] {
        try autoreleasepool {
            try ModelContext(CopyoStore.makeContainer(url: store, cloudKit: false)).fetch(FetchDescriptor<ClipItem>()).compactMap(\.plainText).sorted()
        }
    }

    /// 库所在的目录里还捞不捞得到这段文字
    private func leftovers(of text: String) throws -> Bool {
        let folder = store.deletingLastPathComponent()
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])?.compactMap { $0 as? URL } ?? []
        return try files.contains { file in
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return false }
            return try Data(contentsOf: file).range(of: Data(text.utf8)) != nil
        }
    }

    /// 只让这一个文件删不掉、改不了
    private func lock(_ url: URL) throws { XCTAssertEqual(chflags(url.path, UInt32(UF_IMMUTABLE)), 0) }
    private func unlock(_ url: URL) throws { XCTAssertEqual(chflags(url.path, 0), 0) }

    private func rows() throws -> Int {
        try autoreleasepool {
            try ModelContext(CopyoStore.makeContainer(url: store, cloudKit: false)).fetchCount(FetchDescriptor<ClipItem>())
        }
    }

    func testScrubsOnlyOnceEvenIfTheMarkerSurvives() throws {
        try save("old")
        let target = try XCTUnwrap(StoreScrub.mark(forStoreAt: store))
        XCTAssertEqual(StoreScrub.run(at: store, target: target, legacy: false), .done)
        try save("new-1", "new-2")
        // 标记没能清掉，下一次启动又看到它
        XCTAssertEqual(StoreScrub.run(at: store, target: target, legacy: false), .alreadyDone)
        XCTAssertEqual(try rows(), 2)
    }

    func testIdentitySurvivesOrdinaryWrites() throws {
        try save("a")
        let before = StoreScrub.identity(ofStoreAt: store)
        try save("b", String(repeating: "x", count: 400_000))
        XCTAssertEqual(StoreScrub.identity(ofStoreAt: store), before)
    }

    func testNothingToDoWithoutAMarker() throws {
        try save("a")
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: false), .notNeeded)
        XCTAssertEqual(try rows(), 1)
    }

    /// 只有主文件删不掉。刚才的删除还只记在 `-wal` 里，这时把它删了，删掉的内容会全部回来
    func testFailedScrubKeepsTheWriteAheadLog() throws {
        try save("old")
        try autoreleasepool {
            let container = try CopyoStore.makeContainer(url: store, cloudKit: false)
            let context = ModelContext(container)
            try context.fetch(FetchDescriptor<ClipItem>()).forEach(context.delete)
            try context.save()
            // 库还开着，删除只在 -wal 里
            let wal = URL(fileURLWithPath: store.path + "-wal")
            XCTAssertGreaterThan(try Data(contentsOf: wal).count, 0, "没有 -wal，这个测试就没测到东西")
            let mark = try XCTUnwrap(StoreScrub.mark(forStoreAt: store))
            try lock(store)
            XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .failed)
            XCTAssertGreaterThan((try? Data(contentsOf: wal).count) ?? 0, 0)
            try unlock(store)
            XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .done)
            withExtendedLifetime(container) {}
        }
        XCTAssertEqual(try rows(), 0)
    }

    /// 没清成，接着用了一阵：之后存进来的一条都不能少，删掉的那些的残留照样要清掉
    func testClipsSavedAfterAFailedScrubAreKept() throws {
        let secret = "SECRET-" + String(repeating: "q", count: 300)
        try save((0..<200).map { "\(secret)-\($0)" })
        // 图片存在库外面单独的文件里
        let picture = "PICTURE-" + String(repeating: "z", count: 300_000)
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            context.insert(ClipItem(kind: .image, imageData: Data(picture.utf8)))
            try context.save()
        }
        XCTAssertTrue(try leftovers(of: picture))
        try deleteEverything()
        XCTAssertTrue(try leftovers(of: secret), "本来就没有残留，这个测试就没测到东西")
        let mark = try XCTUnwrap(StoreScrub.mark(forStoreAt: store))
        try lock(store)
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .failed)
        try unlock(store)
        try save(["new-1", "new-2"])

        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["new-1", "new-2"])
        XCTAssertFalse(try leftovers(of: secret))
        XCTAssertFalse(try leftovers(of: picture))
        // 记录没清掉也不要紧
        try save(["new-3"])
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["new-1", "new-2", "new-3"])
    }

    /// iCloud 那条路点「完成抹除」时库里本来就有内容：没有变过就照样整个删掉；
    /// 原有的一条又复制了一遍，条数没变，也算之后才存的
    func testStoreWithContentsIsDeletedOnlyIfNothingChanged() throws {
        try save(["a", "b"])
        let mark = try XCTUnwrap(StoreScrub.mark(forStoreAt: store))
        try save(["a"])
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["a", "b"])
        let again = try XCTUnwrap(StoreScrub.mark(forStoreAt: store))
        XCTAssertEqual(StoreScrub.run(at: store, target: again, legacy: false), .done)
        XCTAssertEqual(try texts(), [])
    }

    /// 从别的设备同步来的、时钟往回调之后复制的，时间都比点删除时早，也要留住
    func testNewContentIsRecognizedWithoutTrustingClocks() throws {
        try save(["old"])
        try deleteEverything()
        let mark = try XCTUnwrap(StoreScrub.mark(forStoreAt: store))
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            let item = ClipItem(kind: .text, plainText: "synced")
            item.createdAt = Date(timeIntervalSince1970: 1000)
            context.insert(item)
            try context.save()
        }
        XCTAssertEqual(StoreScrub.run(at: store, target: mark, legacy: false), .cleaned)
        XCTAssertEqual(try texts(), ["synced"])
    }

    /// 旧版留下的是一个开关：有内容就不能删，空的才接着删
    func testLegacyMarkerNeverDeletesClips() throws {
        try save("new history")
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: true), .alreadyDone)
        XCTAssertEqual(try rows(), 1)
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            try context.delete(model: ClipItem.self)
            try context.save()
        }
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: true), .done)
        // 读不出来的不能算空
        try Data(repeating: 0x41, count: 9000).write(to: store)
        XCTAssertEqual(StoreScrub.run(at: store, target: nil, legacy: true), .alreadyDone)
    }
}

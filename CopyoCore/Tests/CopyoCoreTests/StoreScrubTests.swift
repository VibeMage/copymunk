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
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.deletingLastPathComponent().path)
        try? FileManager.default.removeItem(at: root)
    }

    private func save(_ texts: String...) throws {
        try autoreleasepool {
            let context = ModelContext(try CopyoStore.makeContainer(url: store, cloudKit: false))
            for text in texts { _ = try ClipSaver.save(text: text, source: .local, historyLimit: nil, in: context) }
        }
    }

    private func rows() throws -> Int {
        try autoreleasepool {
            try ModelContext(CopyoStore.makeContainer(url: store, cloudKit: false)).fetchCount(FetchDescriptor<ClipItem>())
        }
    }

    func testScrubsOnlyOnceEvenIfTheMarkerSurvives() throws {
        try save("old")
        let target = try XCTUnwrap(StoreScrub.identity(ofStoreAt: store))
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

    /// 删不掉时旧库原样留着，`-wal` 也不能动；能删之后接着删
    func testFailedScrubLeavesEverythingAndRunsAgain() throws {
        try save("old")
        let folder = store.deletingLastPathComponent().path
        let wal = store.path + "-wal"
        FileManager.default.createFile(atPath: wal + ".copy", contents: nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        let target = try XCTUnwrap(StoreScrub.identity(ofStoreAt: store))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        XCTAssertEqual(StoreScrub.run(at: store, target: target, legacy: false), .failed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), files)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        XCTAssertEqual(StoreScrub.run(at: store, target: target, legacy: false), .done)
        XCTAssertEqual(try rows(), 0)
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

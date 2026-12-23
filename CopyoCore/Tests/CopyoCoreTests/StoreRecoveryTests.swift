import CopyoCore
import SwiftData
import XCTest

/// 整组移走、撞名、移走后能重建这几样在 `CopyoCoreTests.testSetAsideStoreMovesEverything`（iPhone 那边写的），这里不重复
final class StoreRecoveryTests: XCTestCase {
    private let fileManager = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fileManager.temporaryDirectory.appendingPathComponent("StoreRecovery-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try fileManager.removeItem(at: root)
    }

    /// 移不动时要抛错，原来的一样都不少
    func testLeavesEverythingInPlaceWhenTheMoveFails() throws {
        let store = try CopyoStore.storeURL(in: root)
        for name in ["Copyo.store", "Copyo.store-wal"] {
            try Data(name.utf8).write(to: store.deletingLastPathComponent().appendingPathComponent(name))
        }
        XCTAssertThrowsError(try CopyoStore.setAsideStore(at: store, fileManager: FailingFileManager()))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path), ["Copyo"])
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: store.deletingLastPathComponent().path).sorted(),
                       ["Copyo.store", "Copyo.store-wal"])
    }

    private final class FailingFileManager: FileManager {
        override func moveItem(at srcURL: URL, to dstURL: URL) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}

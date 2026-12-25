import XCTest
@testable import CopyoCore

/// 选历史上限时问不问。
final class HistoryLimitQuestionTests: XCTestCase {

    private func asks(_ limit: Int, from current: Int, deletes: Int = 0, synced: Bool) -> Bool {
        HistoryRetention.asksBeforeChanging(to: limit, from: current, clipsToDelete: deletes, deletionsReachOtherDevices: synced)
    }

    func testLoweringAlwaysAsksWhileSynced() {
        XCTAssertTrue(asks(100, from: 0, synced: true), "旧内容可能还在下载，现在数出来 0 条不算数")
        XCTAssertTrue(asks(500, from: 1000, synced: true))
        // 没选过、同步过的，实际生效的是不限
        let current = HistoryRetention.limit(chosen: nil, everMirrored: true)
        XCTAssertTrue(asks(1000, from: current, synced: true))
    }

    func testDoesNotAskWhenNothingCanBeLost() {
        XCTAssertFalse(asks(0, from: 100, synced: true))
        XCTAssertFalse(asks(1000, from: 100, synced: true))
        XCTAssertFalse(asks(500, from: 500, synced: true))
        XCTAssertFalse(asks(100, from: 0, synced: false))
    }

    func testAlwaysAsksWhenClipsWouldBeDeletedNow() {
        XCTAssertTrue(asks(100, from: 0, deletes: 1, synced: false))
        XCTAssertTrue(asks(300, from: 100, deletes: 1, synced: false))
    }
}

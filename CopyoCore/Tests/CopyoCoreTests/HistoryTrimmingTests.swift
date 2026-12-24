import CopyoCore
import XCTest

final class HistoryTrimmingTests: XCTestCase {
    private func entry(_ created: TimeInterval, released: TimeInterval? = nil) -> HistoryTrimming.Entry {
        .init(createdAt: Date(timeIntervalSince1970: created), releasedAt: released.map(Date.init(timeIntervalSince1970:)))
    }

    func testOrdinaryEntriesKeepTheNewest() {
        let entries = [entry(5), entry(4), entry(3), entry(2)]
        XCTAssertEqual(HistoryTrimming.overflow(limit: 3, entries: entries), [3])
        XCTAssertEqual(HistoryTrimming.overflow(limit: 4, entries: entries), [])
        XCTAssertEqual(HistoryTrimming.overflow(limit: 0, entries: entries), [])
    }

    /// 刚放出来的既不该被清掉，也不该把别人挤掉——哪怕一次放出来的比上限还多
    func testReleasedEntriesNeitherLeaveNorPushOthersOut() {
        let entries = [entry(99), entry(98), entry(97)] + (0..<5).map { entry(9 - Double($0), released: 100) }
        XCTAssertEqual(HistoryTrimming.overflow(limit: 3, entries: entries), [])
        XCTAssertEqual(HistoryTrimming.overflow(limit: 3, entries: [entry(101)] + entries), [3])
    }

    /// 放出来之后新增满 limit 条才轮到它
    func testReleasedEntryLeavesAfterLimitNewerOnes() {
        let released = entry(1, released: 100)
        XCTAssertEqual(HistoryTrimming.overflow(limit: 3, entries: [entry(102), entry(101), entry(99), entry(98), released]), [3])
        XCTAssertEqual(HistoryTrimming.overflow(limit: 3, entries: [entry(103), entry(102), entry(101), entry(99), released]), [3, 4])
    }

    /// 放出来之后又复制过：就是一条普通的新内容
    func testRecopiedEntryIsOrdinaryAgain() {
        XCTAssertEqual(HistoryTrimming.overflow(limit: 1, entries: [entry(200, released: 100), entry(150)]), [1])
    }
}

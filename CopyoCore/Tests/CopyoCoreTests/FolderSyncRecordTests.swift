import XCTest
@testable import CopyoCore

/// 几台 Mac 用共享文件夹互相读快照。`Mac` 按 SyncService 的步骤走一遍，时间都由测试给。
final class FolderSyncRecordTests: XCTestCase {

    private struct Item: Hashable { var text: String; var time: Double }
    private struct Snapshot { var device: String; var exportedAt: Double; var items: [Item] }

    private struct Mac {
        let name: String
        var items: [Item] = []
        var cursors: [String: Double] = [:]
        var record: FolderSyncRecord? = FolderSyncRecord()

        init(_ name: String, old: Bool = false) {
            self.name = name
            if old { record = nil }
        }

        mutating func copy(_ text: String, at time: Double) {
            items.removeAll { $0.text == text }
            items.append(Item(text: text, time: time))
        }
        mutating func delete(_ text: String) { items.removeAll { $0.text == text } }
        var texts: [String] { items.map(\.text).sorted() }

        mutating func export(at now: Double) -> Snapshot {
            let recent = Array(items.sorted { $0.time > $1.time }.prefix(FolderSyncRecord.snapshotLimit))
            for item in recent { record?.note(identity: "t:" + item.text, createdAt: Date(timeIntervalSince1970: item.time)) }
            return Snapshot(device: name, exportedAt: now.rounded(.down) - 1,
                            items: recent.map { Item(text: $0.text, time: $0.time.rounded(.down)) })
        }

        mutating func read(_ snapshot: Snapshot) {
            let cursor = cursors[snapshot.device]
            for item in snapshot.items {
                let date = Date(timeIntervalSince1970: item.time), identity = "t:" + item.text
                let isNew = record?.isNew(identity: identity, createdAt: date, from: snapshot.device, cursor: cursor)
                    ?? (item.time > cursor ?? -.infinity)
                if isNew, !items.contains(where: { $0.text == item.text }) { items.append(item) }
                record?.note(identity: identity, createdAt: date)
            }
            record?.finish(snapshot.device, createdAt: snapshot.items.map { Date(timeIntervalSince1970: $0.time) })
            record?.trim()
            // 存盘再读回来，和真的一样
            if let saved = record { record = FolderSyncRecord(stored: saved.stored) }
            cursors[snapshot.device] = max(cursor ?? 0, snapshot.exportedAt)
        }
    }

    // MARK: 刚复制就删掉的

    /// `review-pr1.md` 第 3 条的步骤，秒数照抄
    private func deletedRightAfterCopying(old: Bool) -> [String] {
        var a = Mac("A", old: old), b = Mac("B", old: true)
        a.read(b.export(at: 95))
        a.copy("X", at: 100.4)
        let first = a.export(at: 110)
        a.delete("X")                       // 115
        b.read(first)
        _ = b.export(at: 125)               // A 没赶上中间这些
        a.read(b.export(at: 155))
        return a.texts
    }

    func testClipDeletedRightAfterCopyingStaysDeleted() {
        XCTAssertEqual(deletedRightAfterCopying(old: true), ["X"], "旧规则下应该会回来，不然这个测试没测到东西")
        XCTAssertEqual(deletedRightAfterCopying(old: false), [])
    }

    func testDeletedClipDoesNotComeBackThroughAThirdMacLater() {
        var a = Mac("A"), b = Mac("B"), c = Mac("C")
        a.copy("X", at: 100)
        let first = a.export(at: 110)
        b.read(first)
        a.delete("X")
        for t in stride(from: 140.0, to: 400, by: 30) { a.read(b.export(at: t)) }
        c.read(b.export(at: 410))           // 新加入的一台，从 B 拿到 X
        a.read(c.export(at: 420))
        a.read(c.export(at: 450))
        XCTAssertEqual(a.texts, [])
    }

    func testCopyingTheSameTextAgainElsewhereStillArrives() {
        var a = Mac("A"), b = Mac("B")
        a.copy("X", at: 100)
        b.read(a.export(at: 110))
        a.delete("X")
        b.copy("X", at: 200)
        a.read(b.export(at: 210))
        XCTAssertEqual(a.texts, ["X"])
    }

    // MARK: 时钟往回调

    /// B 的时钟快了 600 秒，1000 秒（真实时间）时调准。`gap` 是 A 之后隔多久才又读到 B 的快照
    private func clockMovedBack(old: Bool, gap: Double) -> Mac {
        var a = Mac("A", old: old), b = Mac("B")
        b.copy("fast", at: 1550); b.copy("fast-deleted", at: 1560)
        a.read(b.export(at: 1600))
        a.delete("fast-deleted")
        b.copy("after", at: 1010)
        b.copy("later", at: 1010 + gap)
        a.read(b.export(at: 1020 + gap))
        a.read(b.export(at: 1050 + gap))
        return a
    }

    func testClipsCopiedAfterTheClockWentBackArrive() {
        XCTAssertEqual(clockMovedBack(old: true, gap: 5).texts, ["fast"], "旧规则下应该收不到")
        XCTAssertEqual(clockMovedBack(old: false, gap: 5).texts, ["after", "fast", "later"])
    }

    /// A 睡过了整段偏差：再读到时导出时间已经比游标晚，看不出时钟调过
    func testClipsArriveEvenIfTheReaderWasAwayLongerThanTheSkew() {
        XCTAssertEqual(clockMovedBack(old: true, gap: 3000).texts, ["fast", "later"], "旧规则下应该漏掉一条")
        XCTAssertEqual(clockMovedBack(old: false, gap: 3000).texts, ["after", "fast", "later"])
    }

    func testClockGoingBackDoesNotBringBackClipsDeletedHere() {
        var a = Mac("A"), b = Mac("B")
        for i in 0..<20 { b.copy("old-\(i)", at: 900 + Double(i)) }
        a.read(b.export(at: 1600))
        a.items = []
        b.copy("after", at: 1005)
        a.read(b.export(at: 1010))
        XCTAssertEqual(a.texts, ["after"])
    }

    // MARK: 不该进来的

    /// 刚复制的几条还在等下一轮，这份快照只有 498 条，后面照样还有更旧的
    func testSnapshotShortOfAFewIsStillFull() {
        let start = Date(timeIntervalSince1970: 1000)
        var record = FolderSyncRecord()
        record.finish("B", createdAt: (0..<498).map { start.addingTimeInterval(Double($0)) })
        XCTAssertFalse(record.isNew(identity: "t:old", createdAt: start.addingTimeInterval(-5), from: "B", cursor: 2000))
        XCTAssertTrue(record.isNew(identity: "t:new", createdAt: start.addingTimeInterval(5), from: "B", cursor: 2000))
    }

    /// 快照只装 500 条。B 删掉几条之后，后面更旧的会露出来，不能当成新内容
    func testOlderClipsSurfacingInAFullSnapshotAreNotNew() {
        var a = Mac("A"), b = Mac("B")
        for i in 0..<510 { b.copy("n\(i)", at: 1000 + Double(i)) }
        a.read(b.export(at: 2000))
        XCTAssertEqual(a.items.count, 500)
        for i in 500..<510 { b.delete("n\(i)") }
        a.read(b.export(at: 2030))
        XCTAssertEqual(a.items.count, 500)
        XCTAssertFalse(a.texts.contains("n3"))
        b.copy("new", at: 2040)
        a.read(b.export(at: 2060))
        XCTAssertTrue(a.texts.contains("new"))
    }

    /// 刚从旧版升级：游标有，记录还没有。比游标早的说不准是不是删过，不能导进来
    func testUpgradeDoesNotBringBackDeletedClips() {
        var a = Mac("A", old: true), b = Mac("B")
        b.copy("deleted-before-upgrade", at: 100); b.copy("kept", at: 101)
        a.read(b.export(at: 200))
        a.delete("deleted-before-upgrade")
        a.record = FolderSyncRecord()
        a.read(b.export(at: 230))
        XCTAssertEqual(a.texts, ["kept"])
        // 从此记录是全的，时钟往回调也收得到
        b.copy("after", at: 150)
        a.read(b.export(at: 160))
        XCTAssertEqual(a.texts, ["after", "kept"])
    }

    func testRecordStaysBounded() {
        var a = Mac("A"), b = Mac("B")
        for i in 0..<8000 {
            b.copy("n\(i)", at: 1000 + Double(i))
            if i % 400 == 399 { a.read(b.export(at: 1001 + Double(i))); a.items = [] }
        }
        let known = a.record?.stored["known"] as? [String: Double]
        XCTAssertLessThanOrEqual(known?.count ?? .max, FolderSyncRecord.capacity)
        // 丢掉的那些太旧，仍然不会回来
        var c = Mac("C")
        for i in 0..<100 { c.copy("n\(i)", at: 1000 + Double(i)) }
        a.cursors["C"] = 5000
        a.record?.finish("C", createdAt: [])
        a.read(c.export(at: 9000))
        XCTAssertEqual(a.texts, [])
        let size = try? PropertyListSerialization.data(fromPropertyList: a.record?.stored ?? [:], format: .binary, options: 0).count
        XCTAssertLessThan(size ?? .max, 200_000)
    }
}

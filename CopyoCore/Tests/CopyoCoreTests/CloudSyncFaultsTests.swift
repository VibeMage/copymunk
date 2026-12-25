import XCTest
@testable import CopyoCore

/// iCloud 报上来的各种错误，该说成哪一种。真的 iCloud 造不出来，所以照文档和系统头文件拼。
final class CloudSyncFaultsTests: XCTestCase {

    private func ck(_ code: Int, _ info: [String: Any] = [:]) -> NSError { NSError(domain: "CKErrorDomain", code: code, userInfo: info) }
    private func partial(_ codes: Int...) -> NSError {
        let items = Dictionary(uniqueKeysWithValues: codes.enumerated().map { (AnyHashable("record-\($0)"), ck($1)) })
        return ck(2, ["CKPartialErrors": items])
    }
    private func wrapped(_ error: NSError, key: String = NSUnderlyingErrorKey) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: 134_419, userInfo: [key: error])
    }

    func testStorageFullIsFoundHoweverDeepItIs() {
        for error in [ck(25), partial(25), partial(22, 22, 25), partial(3, 25), wrapped(ck(25)), wrapped(partial(22, 25)), wrapped(wrapped(ck(25))),
                      NSError(domain: NSCocoaErrorDomain, code: 1560, userInfo: ["NSDetailedErrors": [ck(3), ck(25)]]),
                      ck(2, [NSMultipleUnderlyingErrorsKey: [ck(25)]])] {
            XCTAssertEqual(CloudSyncFaults.kind(of: error), .storageFull, "\(error)")
        }
    }

    func testPartOfTheHistoryNotSynced() {
        // 里面的原因有时不给，只剩一句「部分失败」
        for error in [ck(2), partial(12), partial(22), partial(3, 12), ck(27), ck(15), ck(10), wrapped(ck(2)),
                      NSError(domain: NSCocoaErrorDomain, code: 134_060)] {
            XCTAssertEqual(CloudSyncFaults.kind(of: error), .incomplete, "\(error)")
        }
        XCTAssertEqual(CloudSyncFaults.kind(of: nil), .incomplete)
    }

    func testThingsThatPassByThemselves() {
        for error in [ck(3), ck(4), ck(6), ck(7), ck(9), ck(20), ck(23), ck(34), ck(36), partial(3, 22), wrapped(ck(6)),
                      NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)] {
            XCTAssertEqual(CloudSyncFaults.kind(of: error), .temporary, "\(error)")
        }
    }

    /// 系统把一次传输推迟了：不算失败，也不算成功
    func testATransferPutOffChangesNothing() {
        for code in [134_417, 134_419] {
            let putOff = NSError(domain: NSCocoaErrorDomain, code: code, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: 134_060)])
            var faults = CloudSyncFaults()
            faults.finished(store: "S", type: 2, succeeded: false, error: putOff)
            XCTAssertTrue(faults.isEmpty)
            faults.finished(store: "S", type: 2, succeeded: false, error: ck(25))
            faults.finished(store: "S", type: 2, succeeded: false, error: putOff)
            XCTAssertEqual(faults.worst?.kind, .storageFull)
        }
        // 里面带着真正的原因的不跳过
        var faults = CloudSyncFaults()
        faults.finished(store: "S", type: 2, succeeded: false, error: wrapped(partial(25)))
        XCTAssertEqual(faults.worst?.kind, .storageFull)
    }

    func testAFaultGoesAwayWhenTheSameKindOfTransferSucceeds() {
        let (setup, imports, exports) = (0, 1, 2)
        var faults = CloudSyncFaults()
        XCTAssertNil(faults.worst)
        faults.finished(store: "S", type: exports, succeeded: false, error: partial(22, 25))
        faults.finished(store: "S", type: imports, succeeded: false, error: ck(3))
        XCTAssertEqual(faults.worst?.kind, .storageFull)
        // 下载成功不说明传得上去
        faults.finished(store: "S", type: imports, succeeded: true, error: nil)
        faults.finished(store: "S", type: setup, succeeded: true, error: nil)
        XCTAssertEqual(faults.worst?.kind, .storageFull)
        // 换了原因就改口
        faults.finished(store: "S", type: exports, succeeded: false, error: ck(2))
        XCTAssertEqual(faults.worst?.kind, .incomplete)
        faults.finished(store: "S", type: exports, succeeded: true, error: nil)
        XCTAssertNil(faults.worst)
        XCTAssertTrue(faults.isEmpty)
    }
}

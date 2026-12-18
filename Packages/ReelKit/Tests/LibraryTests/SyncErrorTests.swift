import XCTest
import CloudKit
@testable import Sync

/// Which CloudKit errors put "Sync problem" on Home: a cancelled or busy send is "later", not "wrong".
final class SyncErrorTests: XCTestCase {
    private func partial(_ codes: [CKError.Code]) -> CKError {
        let per = Dictionary(uniqueKeysWithValues: codes.enumerated().map { (CKRecord.ID(recordName: "r\($0.offset)") as AnyHashable, CKError($0.element) as Error) })
        return CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: per])
    }

    func testCancelledAndBusyAreRetryable() {
        XCTAssertTrue(SyncEngine.isRetryable(CKError(.operationCancelled)))
        XCTAssertTrue(SyncEngine.isRetryable(CKError(.serviceUnavailable)))
        XCTAssertTrue(SyncEngine.isRetryable(partial([.operationCancelled, .networkFailure])))
    }

    func testRealFailuresAreNot() {
        XCTAssertFalse(SyncEngine.isRetryable(CKError(.quotaExceeded)))
        XCTAssertFalse(SyncEngine.isRetryable(partial([.operationCancelled, .invalidArguments])))
    }
}

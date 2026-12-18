import XCTest
@testable import Playback

/// A grab player's open can block inside libvlc for good; `FrameGrabber.within` must return anyway.
final class GrabTimeLimitTests: XCTestCase {
    func testReturnsTheValueWhenTheWorkFinishesInTime() async {
        let value = await FrameGrabber.within(2) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testReturnsNilWhenTheWorkBlocks() async {
        let began = Date()
        let value = await FrameGrabber.within(0.3) { Thread.sleep(forTimeInterval: 3); return true }
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    }
}

import XCTest

final class DelayTests: XCTestCase {
    func testDelayIsMeasuredAboveTheFastestEvent() {
        var f = DelayFloor()
        XCTAssertEqual(f.delay(raw: 5_080), 0)    // first event is its own floor
        XCTAssertEqual(f.delay(raw: 5_130), 50)
        XCTAssertEqual(f.delay(raw: 5_050), 0)    // a faster event lowers the floor
        XCTAssertEqual(f.delay(raw: 5_300), 250)
        XCTAssertEqual(f.floor, 5_050)
    }

    func testAClockRestartStartsTheFloorAgain() {
        var f = DelayFloor()
        _ = f.delay(raw: 1_000_000)
        XCTAssertEqual(f.delay(raw: 1_000_000 + DelayFloor.resetMs), DelayFloor.resetMs) // at the limit: kept
        XCTAssertEqual(f.delay(raw: 9_000_000), 0)  // glasses rebooted: new floor
        XCTAssertEqual(f.delay(raw: 9_000_040), 40)
        XCTAssertEqual(f.delay(raw: 20), 0)          // and the other way
    }

    func testPhoneClockMovesForward() {
        let a = phoneMonoMs()
        XCTAssertGreaterThan(a, 0)
        XCTAssertGreaterThanOrEqual(phoneMonoMs(), a)
    }
}

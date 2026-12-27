import XCTest

final class HeartbeatTests: XCTestCase {
    func testAGapShowsWhenTheAppWasFrozen() {
        var h = Heartbeat()
        XCTAssertEqual(h.beat(at: 100_000).gapMs, 0)          // first beat: nothing to compare with
        XCTAssertFalse(h.beat(at: 100_000).frozen)
        let onTime = h.beat(at: 100_000 + Heartbeat.everyMs + 40)
        XCTAssertEqual(onTime.gapMs, Heartbeat.everyMs + 40)
        XCTAssertFalse(onTime.frozen)                          // a timer's slip is not a freeze
        let late = h.beat(at: 205_040)                         // a minute behind the game
        XCTAssertEqual(late.gapMs, 100_000)
        XCTAssertTrue(late.frozen)
        XCTAssertEqual(h.last, 205_040)
        XCTAssertTrue(h.beat(at: 205_040 + Heartbeat.frozenMs).frozen)   // at the limit: frozen
    }
}
